# shellcheck shell=bash

APP_LOG="${LOG_ROOT-}/vllm.log"
SUPERVISOR_LOG="${LOG_ROOT-}/supervisor.log"

SUPERVISOR_PID_FILE="${STATE_ROOT-}/supervisor.pid"

event_log() {
  printf '[%s] %-8s %s\n' "$(date '+%F %T')" "$1" "$2"
}

fatal() {
  printf '[%s] %-8s %s\n' "$(date '+%F %T')" "ERROR" "$1" >&2
  exit 1
}

warn() {
  event_log "WARN" "$1" >&2
}

require_command() {
  command -v "$1" >/dev/null 2>&1 || fatal "Required command not found: $1"
}

require_value() {
  local name="$1"
  local value="${!name-}"
  [[ -n "${value}" ]] || fatal "${name} cannot be empty."
}

validate_bool() {
  local name="$1"
  local value="${!name-}"

  case "${value}" in
    true|false) ;;
    *) fatal "${name} must be true or false; current value: ${value:-<empty>}" ;;
  esac
}

validate_integer_ge() {
  local name="$1"
  local minimum="$2"
  local value="${!name-}"

  [[ "${value}" =~ ^[0-9]+$ ]] || fatal "${name} must be an integer; current value: ${value:-<empty>}"
  (( value >= minimum )) || fatal "${name} must be >= ${minimum}; current value: ${value}"
}

validate_port() {
  local name="$1"
  local value="${!name-}"

  validate_integer_ge "${name}" 1
  (( value <= 65535 )) || fatal "${name} must be <= 65535; current value: ${value}"
}

validate_array() {
  local name="$1"
  local declaration

  declaration="$(declare -p "${name}" 2>/dev/null)" || fatal "${name} must be declared as a bash array."
  [[ "${declaration}" == declare\ -a* ]] || fatal "${name} must be declared as a bash array."
}

validate_container_names() {
  require_value BACKEND_CONTAINER
}

validate_runtime_paths() {
  require_value LOG_ROOT
  require_value STATE_ROOT
  [[ "${LOG_ROOT}" != "/" ]] || fatal "LOG_ROOT cannot be /."
  [[ "${STATE_ROOT}" != "/" ]] || fatal "STATE_ROOT cannot be /."
}

validate_common_config() {
  validate_container_names
  validate_runtime_paths
  require_value HEALTH_PATH

  validate_port BACKEND_PORT
}

validate_log_config() {
  validate_bool ARCHIVE_LOGS_BEFORE_CLEAR
  validate_integer_ge LOG_TAIL_LINES 1
  validate_integer_ge LOG_CLEANUP_INTERVAL_HOURS 1
  validate_integer_ge LOG_RETENTION_DAYS 1

  require_command find
  if [[ "${ARCHIVE_LOGS_BEFORE_CLEAR}" == "true" ]]; then
    require_command gzip
  fi
}

validate_recovery_config() {
  validate_integer_ge HEALTH_CHECK_INTERVAL_SECONDS 1
  validate_integer_ge HEALTH_FAILURE_THRESHOLD 1
  validate_integer_ge STARTUP_TIMEOUT_SECONDS 1
  validate_integer_ge STARTUP_POLL_INTERVAL_SECONDS 1
  validate_integer_ge RESTART_COOLDOWN_SECONDS 0
  validate_bool RECOVERY_RECREATE_ON_RESTART_FAILURE
}

gpu_count() {
  local physical_gpu_list="$1"
  local old_ifs="${IFS}"
  local -a devices=()
  local count=0
  local device

  IFS=','
  read -r -a devices <<< "${physical_gpu_list}"
  IFS="${old_ifs}"

  for device in "${devices[@]}"; do
    [[ -n "${device}" ]] && count=$((count + 1))
  done

  printf '%s' "${count}"
}

validate_start_config() {
  require_command bash
  require_command docker
  require_command curl

  validate_common_config
  validate_log_config
  validate_recovery_config

  require_value VLLM_IMAGE
  require_value HOST_MODEL_PATH
  require_value CONTAINER_MODEL_PATH
  require_value SERVED_MODEL_NAME
  require_value GPU_LIST
  validate_integer_ge TENSOR_PARALLEL_SIZE 1
  validate_bool REQUIRE_TP_MATCH_GPU_COUNT
  validate_bool ENABLE_WORKSPACE_MOUNT
  validate_bool ENABLE_HYHAL_MOUNT

  validate_array EXTRA_MOUNTS
  validate_array EXTRA_ENV_VARS
  validate_array REQUIRED_DEVICE_PATHS
  validate_array DOCKER_EXTRA_ARGS
  validate_array VLLM_COMMAND
  validate_array VLLM_ARGS

  [[ -d "${HOST_MODEL_PATH}" ]] || fatal "HOST_MODEL_PATH does not exist: ${HOST_MODEL_PATH}"

  local visible_gpu_count
  visible_gpu_count="$(gpu_count "${GPU_LIST}")"
  (( visible_gpu_count > 0 )) || fatal "GPU_LIST must contain at least one device."

  if [[ "${REQUIRE_TP_MATCH_GPU_COUNT}" == "true" && "${TENSOR_PARALLEL_SIZE}" != "${visible_gpu_count}" ]]; then
    fatal "TENSOR_PARALLEL_SIZE (${TENSOR_PARALLEL_SIZE}) must match GPU_LIST device count (${visible_gpu_count})."
  fi

  if [[ "${ENABLE_WORKSPACE_MOUNT}" == "true" ]]; then
    require_value HOST_WORKSPACE_PATH
    require_value CONTAINER_WORKSPACE_PATH
    [[ -d "${HOST_WORKSPACE_PATH}" ]] || fatal "HOST_WORKSPACE_PATH does not exist: ${HOST_WORKSPACE_PATH}"
  fi

  if [[ "${ENABLE_HYHAL_MOUNT}" == "true" ]]; then
    require_value HOST_HYHAL_PATH
    require_value CONTAINER_HYHAL_PATH
    [[ -d "${HOST_HYHAL_PATH}" ]] || fatal "HOST_HYHAL_PATH does not exist: ${HOST_HYHAL_PATH}"
  fi

  local device_path
  for device_path in "${REQUIRED_DEVICE_PATHS[@]}"; do
    [[ -z "${device_path}" || -e "${device_path}" ]] || fatal "Required device not found: ${device_path}"
  done
}

prepare_paths() {
  mkdir -p "${LOG_ROOT}" "${STATE_ROOT}"
  touch \
    "${APP_LOG}" \
    "${SUPERVISOR_LOG}"
}

container_exists() {
  docker inspect "$1" >/dev/null 2>&1
}

container_running() {
  [[ "$(docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null || true)" == "true" ]]
}

health_ok() {
  local port="$1"

  curl -fsS \
    --connect-timeout 3 \
    --max-time 10 \
    "http://127.0.0.1:${port}${HEALTH_PATH}" \
    >/dev/null 2>&1
}

port_listening() {
  local port="$1"
  local line

  if command -v ss >/dev/null 2>&1; then
    while IFS= read -r line; do
      [[ "${line}" == *":${port} "* || "${line}" == *":${port}" ]] && return 0
    done < <(ss -H -ltn 2>/dev/null || true)
  elif command -v netstat >/dev/null 2>&1; then
    while IFS= read -r line; do
      [[ "${line}" == *":${port} "* || "${line}" == *":${port}" ]] && return 0
    done < <(netstat -ltn 2>/dev/null || true)
  fi

  return 1
}

ensure_port_available() {
  local port="$1"
  local label="$2"

  if port_listening "${port}"; then
    fatal "Port ${port} for ${label} is already listening. Stop the old deployment or change the port."
  fi
}

join_shell_args() {
  local result=""
  local value

  for value in "$@"; do
    printf -v result '%s %q' "${result}" "${value}"
  done

  printf '%s' "${result# }"
}

build_common_mount_args() {
  COMMON_MOUNT_ARGS=(
    "-v" "${HOST_MODEL_PATH}:${CONTAINER_MODEL_PATH}:ro"
    "-v" "${LOG_ROOT}:/var/log/vllm"
  )

  if [[ "${ENABLE_WORKSPACE_MOUNT}" == "true" ]]; then
    COMMON_MOUNT_ARGS+=(
      "-v" "${HOST_WORKSPACE_PATH}:${CONTAINER_WORKSPACE_PATH}"
    )
  fi

  if [[ "${ENABLE_HYHAL_MOUNT}" == "true" ]]; then
    COMMON_MOUNT_ARGS+=(
      "-v" "${HOST_HYHAL_PATH}:${CONTAINER_HYHAL_PATH}:ro"
    )
  fi

  local mount
  for mount in "${EXTRA_MOUNTS[@]}"; do
    [[ -n "${mount}" ]] && COMMON_MOUNT_ARGS+=("-v" "${mount}")
  done
}

build_logical_gpu_list() {
  local physical_gpu_list="$1"
  local old_ifs="${IFS}"
  local -a devices=()
  local -a logical=()
  local index

  IFS=','
  read -r -a devices <<< "${physical_gpu_list}"
  IFS="${old_ifs}"

  for index in "${!devices[@]}"; do
    [[ -n "${devices[$index]}" ]] && logical+=("${#logical[@]}")
  done

  local joined=""
  local value
  for value in "${logical[@]}"; do
    joined+="${joined:+,}${value}"
  done

  printf '%s' "${joined}"
}

build_backend_env_args() {
  local logical_gpu_list

  logical_gpu_list="$(build_logical_gpu_list "${GPU_LIST}")"

  BACKEND_ENV_ARGS=(
    "-e" "ROCR_VISIBLE_DEVICES=${GPU_LIST}"
    "-e" "HIP_VISIBLE_DEVICES=${logical_gpu_list}"
    "-e" "CUDA_VISIBLE_DEVICES=${logical_gpu_list}"
    "-e" "NVIDIA_VISIBLE_DEVICES=${GPU_LIST}"
  )

  local variable
  for variable in "${EXTRA_ENV_VARS[@]}"; do
    [[ -n "${variable}" ]] && BACKEND_ENV_ARGS+=("-e" "${variable}")
  done
}

build_vllm_command() {
  local command=(
    "${VLLM_COMMAND[@]}"
    "${CONTAINER_MODEL_PATH}"
    "--host" "0.0.0.0"
    "--port" "${BACKEND_PORT}"
    "--served-model-name" "${SERVED_MODEL_NAME}"
    "--tensor-parallel-size" "${TENSOR_PARALLEL_SIZE}"
    "${VLLM_ARGS[@]}"
  )

  join_shell_args "${command[@]}"
}

wait_backend_ready() {
  local deadline=$((SECONDS + STARTUP_TIMEOUT_SECONDS))

  while (( SECONDS < deadline )); do
    if health_ok "${BACKEND_PORT}"; then
      return 0
    fi

    if ! container_running "${BACKEND_CONTAINER}"; then
      return 1
    fi

    sleep "${STARTUP_POLL_INTERVAL_SECONDS}"
  done

  return 1
}

create_backend() {
  local log_name
  log_name="$(basename "${APP_LOG}")"

  prepare_paths
  docker rm -f "${BACKEND_CONTAINER}" >/dev/null 2>&1 || true
  ensure_port_available "${BACKEND_PORT}" "${BACKEND_CONTAINER}"

  local command
  command="$(build_vllm_command)"
  build_common_mount_args
  build_backend_env_args

  event_log "START" "Creating ${BACKEND_CONTAINER}; GPUs=${GPU_LIST}; TP=${TENSOR_PARALLEL_SIZE}; port=${BACKEND_PORT}."

  if ! docker run -d \
    --name "${BACKEND_CONTAINER}" \
    --restart "${DOCKER_RESTART_POLICY}" \
    --network host \
    --log-driver json-file \
    --log-opt "max-size=${DOCKER_LOG_MAX_SIZE}" \
    --log-opt "max-file=${DOCKER_LOG_MAX_FILES}" \
    "${BACKEND_ENV_ARGS[@]}" \
    "${COMMON_MOUNT_ARGS[@]}" \
    "${DOCKER_EXTRA_ARGS[@]}" \
    --entrypoint /bin/bash \
    "${VLLM_IMAGE}" \
    -lc "exec ${command} >> /var/log/vllm/${log_name} 2>&1" \
    >/dev/null; then
    event_log "ERROR" "Docker failed to create ${BACKEND_CONTAINER}."
    return 1
  fi

  if wait_backend_ready; then
    event_log "READY" "${BACKEND_CONTAINER} is healthy at http://127.0.0.1:${BACKEND_PORT}."
    return 0
  fi

  event_log "WARN" "${BACKEND_CONTAINER} did not become healthy within ${STARTUP_TIMEOUT_SECONDS} seconds."
  return 1
}

recover_backend() {
  event_log "RECOVER" "Restarting unhealthy backend ${BACKEND_CONTAINER}."

  if container_exists "${BACKEND_CONTAINER}"; then
    if ! docker restart "${BACKEND_CONTAINER}" >/dev/null 2>&1; then
      event_log "WARN" "docker restart failed for ${BACKEND_CONTAINER}; recreate will be attempted if enabled."
    fi
  else
    event_log "RECOVER" "${BACKEND_CONTAINER} does not exist; creating it."
    create_backend
    return $?
  fi

  sleep "${RESTART_COOLDOWN_SECONDS}"

  if wait_backend_ready; then
    event_log "RECOVER" "${BACKEND_CONTAINER} recovered after container restart."
    return 0
  fi

  if [[ "${RECOVERY_RECREATE_ON_RESTART_FAILURE}" != "true" ]]; then
    event_log "RECOVER" "${BACKEND_CONTAINER} is still unhealthy; recreate is disabled."
    return 1
  fi

  event_log "RECOVER" "Restart was insufficient; recreating ${BACKEND_CONTAINER}."
  docker rm -f "${BACKEND_CONTAINER}" >/dev/null 2>&1 || true
  create_backend
}

rotate_one_log() {
  local file="$1"
  local stamp="$2"

  [[ -f "${file}" && -s "${file}" ]] || return 0

  if [[ "${ARCHIVE_LOGS_BEFORE_CLEAR}" == "true" ]]; then
    cp -f "${file}" "${file}.${stamp}"
    gzip -f "${file}.${stamp}"
  fi

  : > "${file}"
}

cleanup_logs() {
  prepare_paths

  local stamp
  stamp="$(date '+%Y%m%d_%H%M%S')"

  local file
  for file in \
    "${APP_LOG}" \
    "${SUPERVISOR_LOG}"; do
    rotate_one_log "${file}" "${stamp}"
  done

  local retention_minutes=$((LOG_RETENTION_DAYS * 1440))
  find "${LOG_ROOT}" \
    -maxdepth 1 \
    -type f \
    \( -name '*.log.*' -o -name '*.log.*.gz' \) \
    -mmin "+${retention_minutes}" \
    -delete

  event_log "LOG" "Log rotation completed; retention=${LOG_RETENTION_DAYS} days."
}

supervisor_loop() {
  prepare_paths

  local backend_failures=0
  local cleanup_interval_seconds=$((LOG_CLEANUP_INTERVAL_HOURS * 3600))
  local last_cleanup
  last_cleanup="$(date +%s)"

  event_log "MONITOR" "Supervisor started; interval=${HEALTH_CHECK_INTERVAL_SECONDS}s; threshold=${HEALTH_FAILURE_THRESHOLD}."

  while true; do
    if health_ok "${BACKEND_PORT}"; then
      if (( backend_failures > 0 )); then
        event_log "HEALTH" "${BACKEND_CONTAINER} health restored before restart threshold."
      fi
      backend_failures=0
    else
      backend_failures=$((backend_failures + 1))

      if (( backend_failures == 1 )); then
        event_log "HEALTH" "${BACKEND_CONTAINER} health check failed."
      fi

      if (( backend_failures >= HEALTH_FAILURE_THRESHOLD )); then
        event_log "HEALTH" "${BACKEND_CONTAINER} failure threshold reached (${backend_failures}/${HEALTH_FAILURE_THRESHOLD})."
        if ! recover_backend; then
          event_log "ERROR" "${BACKEND_CONTAINER} recovery failed; next monitor cycle will retry."
        fi
        backend_failures=0
      fi
    fi

    local now
    now="$(date +%s)"
    if (( now - last_cleanup >= cleanup_interval_seconds )); then
      cleanup_logs
      last_cleanup="${now}"
    fi

    sleep "${HEALTH_CHECK_INTERVAL_SECONDS}"
  done
}

supervisor_pid() {
  [[ -s "${SUPERVISOR_PID_FILE}" ]] || return 1

  local pid
  pid="$(<"${SUPERVISOR_PID_FILE}")"
  [[ "${pid}" =~ ^[0-9]+$ ]] || return 1

  printf '%s' "${pid}"
}

supervisor_running() {
  local pid
  pid="$(supervisor_pid)" || return 1
  kill -0 "${pid}" >/dev/null 2>&1
}

start_supervisor() {
  prepare_paths

  if supervisor_running; then
    event_log "MONITOR" "Supervisor is already running."
    return 0
  fi

  nohup bash "${ENTRYPOINT_FILE}" monitor >> "${SUPERVISOR_LOG}" 2>&1 &
  echo "$!" > "${SUPERVISOR_PID_FILE}"
  event_log "MONITOR" "Supervisor started with PID $(cat "${SUPERVISOR_PID_FILE}")."
}

stop_supervisor() {
  local pid=""
  if pid="$(supervisor_pid)"; then
    if kill -0 "${pid}" >/dev/null 2>&1; then
      kill "${pid}" >/dev/null 2>&1 || true

      local attempt
      for attempt in 1 2 3 4 5; do
        kill -0 "${pid}" >/dev/null 2>&1 || break
        sleep 1
      done
    fi
  fi

  rm -f "${SUPERVISOR_PID_FILE}"
}

start_deployment() {
  local failed=0

  if ! create_backend; then
    failed=1
  fi

  return "${failed}"
}

stop_deployment() {
  stop_supervisor

  docker rm -f "${BACKEND_CONTAINER}" >/dev/null 2>&1 || true

  event_log "STOP" "Deployment stopped."
}

show_status() {
  docker ps -a \
    --filter "name=^/${BACKEND_CONTAINER}$" \
    --format 'table {{.Names}}\t{{.Status}}\t{{.Image}}'

  printf 'Backend health: '
  health_ok "${BACKEND_PORT}" && printf 'OK\n' || printf 'FAILED\n'

  printf 'Supervisor: '
  if supervisor_running; then
    printf 'RUNNING (PID %s)\n' "$(cat "${SUPERVISOR_PID_FILE}")"
  else
    printf 'STOPPED\n'
  fi

  printf 'Service: http://127.0.0.1:%s\n' "${BACKEND_PORT}"
  printf 'Model: %s\n' "${SERVED_MODEL_NAME}"
  printf 'GPU_LIST: %s\n' "${GPU_LIST}"
  printf 'TENSOR_PARALLEL_SIZE: %s\n' "${TENSOR_PARALLEL_SIZE}"
}

follow_logs() {
  prepare_paths

  local files=(
    "${APP_LOG}"
    "${SUPERVISOR_LOG}"
  )

  tail -n "${LOG_TAIL_LINES}" -F "${files[@]}"
}

smoke_check() {
  require_command curl
  validate_common_config

  event_log "CHECK" "Checking backend health at http://127.0.0.1:${BACKEND_PORT}${HEALTH_PATH}."
  health_ok "${BACKEND_PORT}" || fatal "Backend health check failed."

  event_log "CHECK" "Checking OpenAI-compatible model list at http://127.0.0.1:${BACKEND_PORT}/v1/models."
  curl -fsS \
    --connect-timeout 3 \
    --max-time 30 \
    "http://127.0.0.1:${BACKEND_PORT}/v1/models"
  printf '\n'
}

usage() {
  cat <<EOF
Usage:
  ./deploy.sh start       Validate config, create containers, and start supervisor
  ./deploy.sh stop        Stop supervisor and remove deployment containers
  ./deploy.sh restart     Stop and start again
  ./deploy.sh status      Show containers, health, and supervisor status
  ./deploy.sh logs        Follow vLLM and supervisor logs
  ./deploy.sh cleanup     Rotate active logs and delete expired archives
  ./deploy.sh smoke       Check /health and /v1/models through vLLM
  ./deploy.sh validate    Validate config without starting containers
  ./deploy.sh monitor     Internal supervisor process

Config:
  ${CONFIG_FILE}
EOF
}

main() {
  case "${1:-}" in
    start)
      validate_start_config
      local start_rc=0
      if ! start_deployment; then
        start_rc=1
        warn "One or more services did not become healthy during start. Supervisor will keep trying to recover them."
      fi
      start_supervisor
      return "${start_rc}"
      ;;
    stop)
      require_command docker
      validate_container_names
      validate_runtime_paths
      stop_deployment
      ;;
    restart)
      validate_start_config
      stop_deployment
      local restart_rc=0
      if ! start_deployment; then
        restart_rc=1
        warn "One or more services did not become healthy during restart. Supervisor will keep trying to recover them."
      fi
      start_supervisor
      return "${restart_rc}"
      ;;
    status)
      require_command docker
      require_command curl
      validate_common_config
      show_status
      ;;
    logs)
      require_command tail
      validate_runtime_paths
      validate_integer_ge LOG_TAIL_LINES 1
      follow_logs
      ;;
    cleanup)
      validate_runtime_paths
      validate_log_config
      cleanup_logs
      ;;
    smoke)
      smoke_check
      ;;
    validate)
      validate_start_config
      event_log "OK" "Configuration is valid."
      ;;
    monitor)
      validate_start_config
      supervisor_loop
      ;;
    -h|--help|help)
      usage
      ;;
    *)
      usage
      return 1
      ;;
  esac
}
