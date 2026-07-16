#!/usr/bin/env bash
set -Eeuo pipefail

ENTRYPOINT_SOURCE="${BASH_SOURCE[0]}"
PROJECT_ROOT="$(cd "$(dirname "${ENTRYPOINT_SOURCE}")" && pwd)"
ENTRYPOINT_FILE="${PROJECT_ROOT}/$(basename "${ENTRYPOINT_SOURCE}")"

CONFIG_FILE="${VLLM_DEPLOY_CONFIG:-${PROJECT_ROOT}/config/deploy.conf}"
RUNTIME_FILE="${PROJECT_ROOT}/scripts/deploy-runtime.sh"

if [[ ! -f "${CONFIG_FILE}" ]]; then
  printf 'Config file not found: %s\n' "${CONFIG_FILE}" >&2
  printf 'Create it from the project template or restore config/deploy.conf.\n' >&2
  exit 1
fi

if [[ ! -f "${RUNTIME_FILE}" ]]; then
  printf 'Runtime file not found: %s\n' "${RUNTIME_FILE}" >&2
  exit 1
fi

# shellcheck source=/dev/null
source "${CONFIG_FILE}"

# shellcheck source=/dev/null
source "${RUNTIME_FILE}"

main "$@"
