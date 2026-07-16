#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
CONFIG_FILE="${VLLM_DEPLOY_CONFIG:-${PROJECT_ROOT}/config/deploy.conf}"
RUNTIME_FILE="${PROJECT_ROOT}/scripts/deploy-runtime.sh"

TEST_ROOT="${PROJECT_ROOT}/runtime/log-cleanup-test"
TEST_LOG_ROOT="${TEST_ROOT}/logs"
TEST_STATE_ROOT="${TEST_ROOT}/state"

fail() {
  printf '[FAIL] %s\n' "$1" >&2
  exit 1
}

pass() {
  printf '[PASS] %s\n' "$1"
}

info() {
  printf '[INFO] %s\n' "$1"
}

normalize_dir() {
  mkdir -p "$1"
  (cd "$1" && pwd -P)
}

assert_safe_test_root() {
  local project_runtime
  local test_root

  project_runtime="$(normalize_dir "${PROJECT_ROOT}/runtime")"
  test_root="$(normalize_dir "${TEST_ROOT}")"

  case "${test_root}" in
    "${project_runtime}/log-cleanup-test") ;;
    *) fail "Unsafe test directory: ${test_root}" ;;
  esac
}

reset_fixture() {
  assert_safe_test_root
  rm -rf "${TEST_ROOT}"
  mkdir -p "${TEST_LOG_ROOT}" "${TEST_STATE_ROOT}"
}

write_active_logs() {
  printf 'backend active log\n' > "${APP_LOG}"
  printf 'supervisor active log\n' > "${SUPERVISOR_LOG}"
}

write_archive_fixtures() {
  OLD_ARCHIVE="${TEST_LOG_ROOT}/vllm.log.20000101_000000.gz"
  FRESH_ARCHIVE="${TEST_LOG_ROOT}/supervisor.log.20990101_000000.gz"

  printf 'old archive should be deleted\n' > "${OLD_ARCHIVE}"
  printf 'fresh archive should remain\n' > "${FRESH_ARCHIVE}"

  touch -d '3 days ago' "${OLD_ARCHIVE}"
  touch "${FRESH_ARCHIVE}"
}

assert_file_empty() {
  local file="$1"

  [[ -f "${file}" ]] || fail "Expected file to exist: ${file}"
  [[ ! -s "${file}" ]] || fail "Expected file to be empty after cleanup: ${file}"
}

assert_file_exists() {
  local file="$1"
  [[ -f "${file}" ]] || fail "Expected file to exist: ${file}"
}

assert_file_not_exists() {
  local file="$1"
  [[ ! -e "${file}" ]] || fail "Expected file to be deleted: ${file}"
}

archive_count() {
  find "${TEST_LOG_ROOT}" \
    -maxdepth 1 \
    -type f \
    \( -name '*.log.*' -o -name '*.log.*.gz' \) \
    | wc -l \
    | tr -d ' '
}

run_archive_enabled_case() {
  info "Case 1: archive enabled, active logs should be gzipped and old archives deleted."

  reset_fixture
  ARCHIVE_LOGS_BEFORE_CLEAR="true"
  LOG_RETENTION_DAYS="1"

  write_active_logs
  write_archive_fixtures
  cleanup_logs

  assert_file_empty "${APP_LOG}"
  assert_file_empty "${SUPERVISOR_LOG}"
  assert_file_not_exists "${OLD_ARCHIVE}"
  assert_file_exists "${FRESH_ARCHIVE}"

  local count
  count="$(archive_count)"
  (( count >= 3 )) || fail "Expected at least 3 archive files, got ${count}"

  pass "Archive-enabled cleanup works. Archive files now: ${count}"
}

run_archive_disabled_case() {
  info "Case 2: archive disabled, active logs should be truncated without new archives."

  reset_fixture
  ARCHIVE_LOGS_BEFORE_CLEAR="false"
  LOG_RETENTION_DAYS="1"

  write_active_logs
  write_archive_fixtures
  cleanup_logs

  assert_file_empty "${APP_LOG}"
  assert_file_empty "${SUPERVISOR_LOG}"
  assert_file_not_exists "${OLD_ARCHIVE}"
  assert_file_exists "${FRESH_ARCHIVE}"

  local count
  count="$(archive_count)"
  [[ "${count}" == "1" ]] || fail "Expected only the fresh pre-existing archive to remain, got ${count}"

  pass "Archive-disabled cleanup works. Archive files now: ${count}"
}

if [[ ! -f "${CONFIG_FILE}" ]]; then
  fail "Config file not found: ${CONFIG_FILE}"
fi

if [[ ! -f "${RUNTIME_FILE}" ]]; then
  fail "Runtime file not found: ${RUNTIME_FILE}"
fi

# shellcheck source=/dev/null
source "${CONFIG_FILE}"

# Override runtime paths before sourcing deploy-runtime.sh so its derived log
# variables point at the isolated test fixture instead of real deployment logs.
LOG_ROOT="${TEST_LOG_ROOT}"
STATE_ROOT="${TEST_STATE_ROOT}"
LOG_TAIL_LINES="20"

# shellcheck source=/dev/null
source "${RUNTIME_FILE}"

validate_runtime_paths
validate_log_config

run_archive_enabled_case
run_archive_disabled_case

info "Test fixture left for inspection: ${TEST_ROOT}"
pass "Log cleanup smoke test completed."
