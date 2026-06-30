#!/usr/bin/env bash

SCRIPT_PATH=${BASH_SOURCE[0]:-$0}
SCRIPT_DIR=$(cd "$(dirname "${SCRIPT_PATH}")" && pwd)
DOTENV_FILE=${DOTENV_FILE:-${SCRIPT_DIR}/.env}

dotenv_has_key() {
  local dotenv_file=$1
  local key=$2
  local line

  [ -f "${dotenv_file}" ] || return 1

  while IFS= read -r line || [ -n "${line}" ]; do
    line="${line#"${line%%[![:space:]]*}"}"
    if [[ "${line}" =~ ^(export[[:space:]]+)?${key}[[:space:]]*= ]]; then
      return 0
    fi
  done < "${dotenv_file}"

  return 1
}

quote_env_value() {
  local value=$1

  value=${value//\\/\\\\}
  value=${value//\"/\\\"}
  value=${value//\$/\\\$}
  value=${value//\`/\\\`}
  printf '"%s"' "${value}"
}

append_dotenv_default() {
  local dotenv_file=$1
  local key=$2
  local value=$3

  if dotenv_has_key "${dotenv_file}" "${key}"; then
    return 0
  fi

  if [ -s "${dotenv_file}" ] && [ "$(tail -c 1 "${dotenv_file}")" != "" ]; then
    printf '\n' >> "${dotenv_file}"
  fi

  {
    printf 'export %s=' "${key}"
    quote_env_value "${value}"
    printf '\n'
  } >> "${dotenv_file}"
}

ensure_dotenv_defaults() {
  local dotenv_file=$1

  local dotenv_dir
  dotenv_dir=$(dirname "${dotenv_file}")
  mkdir -p "${dotenv_dir}" || exit 1
  dotenv_dir=$(cd "${dotenv_dir}" && pwd)

  if [ ! -f "${dotenv_file}" ]; then
    cat > "${dotenv_file}" <<'EOF'
# Created by run_test.sh.
# Values here are defaults; exported environment variables take precedence.
EOF
    echo "INFO: Created default dotenv file: ${dotenv_file}" >&2
  fi

  append_dotenv_default "${dotenv_file}" "TEST_DATE" "${TEST_DATE:-$(date +%Y%m%d)}"
  append_dotenv_default "${dotenv_file}" "OPS_LIST" "${OPS_LIST:-ops.txt}"
  append_dotenv_default "${dotenv_file}" "COMMIT_ID" "${COMMIT_ID:-master}"
  append_dotenv_default "${dotenv_file}" "GPUS" "${GPUS:-0,1}"
  append_dotenv_default "${dotenv_file}" "FLAGGEMS_REPO" "${FLAGGEMS_REPO:-${HOME}/FlagGems}"
  append_dotenv_default "${dotenv_file}" "FLAGGEMS_URL" "${FLAGGEMS_URL:-https://github.com/flagos-ai/FlagGems.git}"
}

load_dotenv() {
  local dotenv_file=$1

  [ -f "${dotenv_file}" ] || return 0

  local had_allexport=0
  if [[ $- == *a* ]]; then
    had_allexport=1
  fi

  local preserved_names=()
  local preserved_decls=()
  local line key

  while IFS= read -r line || [ -n "${line}" ]; do
    line="${line#"${line%%[![:space:]]*}"}"
    if [[ -z "${line}" || "${line}" == \#* ]]; then
      continue
    fi

    if [[ "${line}" =~ ^(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*= ]]; then
      key="${BASH_REMATCH[2]}"
      if [ "${!key+x}" ]; then
        preserved_names+=("${key}")
        preserved_decls+=("$(declare -p "${key}")")
      fi
    fi
  done < "${dotenv_file}"

  set -a
  # shellcheck disable=SC1090
  . "${dotenv_file}"
  local load_status=$?
  if [ "${had_allexport}" -eq 0 ]; then
    set +a
  fi

  if [ "${load_status}" -ne 0 ]; then
    echo "ERROR: failed to load ${dotenv_file}" >&2
    exit 1
  fi

  local index
  for index in "${!preserved_names[@]}"; do
    eval "${preserved_decls[${index}]}"
    export "${preserved_names[${index}]}"
  done
}

require_env_vars() {
  local var_name

  for var_name in "$@"; do
    if [ -z "${!var_name+x}" ] || [ -z "${!var_name}" ]; then
      echo "ERROR: ${var_name} must be set in ${DOTENV_FILE} or the environment" >&2
      exit 1
    fi
  done
}

ensure_dotenv_defaults "${DOTENV_FILE}"
load_dotenv "${DOTENV_FILE}"
require_env_vars TEST_DATE OPS_LIST COMMIT_ID GPUS FLAGGEMS_REPO FLAGGEMS_URL

WORKTREE_ROOT=$(pwd)
RESULT_TIMESTAMP=$(date +%Y%m%d_%H%M%S)
RESULT_DIR="${WORKTREE_ROOT}/results/${TEST_DATE}/${RESULT_TIMESTAMP}"
TEST_SOURCE_DIR="${WORKTREE_ROOT}/${TEST_DATE}"

require_command() {
  local command_name=$1

  if ! command -v "${command_name}" >/dev/null 2>&1; then
    echo "ERROR: ${command_name} is required but was not found in PATH" >&2
    exit 1
  fi
}

ensure_flaggems_repo() {
  require_command git

  local repo_parent
  repo_parent=$(dirname "${FLAGGEMS_REPO}")
  mkdir -p "${repo_parent}" || exit 1

  if [ -d "${FLAGGEMS_REPO}/.git" ]; then
    echo "INFO: Using existing FlagGems repository: ${FLAGGEMS_REPO}" >&2
  else
    if [ -e "${FLAGGEMS_REPO}" ]; then
      echo "ERROR: ${FLAGGEMS_REPO} exists but is not a git repository" >&2
      exit 1
    fi

    echo "INFO: Cloning ${FLAGGEMS_URL} to ${FLAGGEMS_REPO}" >&2
    git clone "${FLAGGEMS_URL}" "${FLAGGEMS_REPO}" || exit 1
  fi

  echo "INFO: Fetching latest refs for ${FLAGGEMS_REPO}" >&2
  git -C "${FLAGGEMS_REPO}" fetch --prune --tags origin || exit 1
}

resolve_commitish() {
  local commitish=$1

  if git -C "${FLAGGEMS_REPO}" rev-parse --verify --quiet "${commitish}^{commit}" >/dev/null; then
    printf "%s" "${commitish}"
    return 0
  fi

  if git -C "${FLAGGEMS_REPO}" rev-parse --verify --quiet "origin/${commitish}^{commit}" >/dev/null; then
    printf "%s" "origin/${commitish}"
    return 0
  fi

  echo "ERROR: Cannot resolve COMMIT_ID=${commitish} in ${FLAGGEMS_REPO}" >&2
  exit 1
}

ensure_test_worktree() {
  mkdir -p "${WORKTREE_ROOT}" || exit 1
  ensure_flaggems_repo

  if [ -d "${TEST_SOURCE_DIR}" ]; then
    echo "INFO: Using existing test worktree: ${TEST_SOURCE_DIR}" >&2
    return 0
  fi

  if [ -e "${TEST_SOURCE_DIR}" ]; then
    echo "ERROR: ${TEST_SOURCE_DIR} exists but is not a directory" >&2
    exit 1
  fi

  local worktree_ref
  worktree_ref=$(resolve_commitish "${COMMIT_ID}")
  echo "INFO: Creating worktree ${TEST_SOURCE_DIR} from ${FLAGGEMS_REPO} at ${worktree_ref}" >&2
  git -C "${FLAGGEMS_REPO}" worktree add --detach "${TEST_SOURCE_DIR}" "${worktree_ref}" || exit 1
}

make_absolute_path() {
  local path=$1
  if [[ "${path}" = /* ]]; then
    printf "%s" "${path}"
  else
    printf "%s/%s" "${WORKTREE_ROOT}" "${path}"
  fi
}

print_average_speedup_table() {
  local summary_json=$1

  python3 - "${summary_json}" <<'PY'
import json
import math
import sys
from pathlib import Path


def numeric_speedup(value):
    if isinstance(value, (int, float)) and math.isfinite(value):
        return float(value)
    return None


summary_path = Path(sys.argv[1])
if not summary_path.is_file():
    print(f"WARN: {summary_path} does not exist; skip average speedup table.", file=sys.stderr)
    raise SystemExit(0)

with summary_path.open(encoding="utf-8") as fp:
    summary = json.load(fp)

rows = []
for op_name, op_result in (summary.get("result") or {}).items():
    perf_data = ((op_result or {}).get("performance") or {}).get("data") or {}
    speedups = []
    for dtype_result in perf_data.values():
        if not isinstance(dtype_result, dict):
            continue
        speedup = numeric_speedup(dtype_result.get("speedup"))
        if speedup is not None:
            speedups.append(speedup)

    if speedups:
        rows.append((op_name, f"{sum(speedups) / len(speedups):.3f}", str(len(speedups))))

if not rows:
    print(f"No performance speedup data found in {summary_path}.")
    raise SystemExit(0)

headers = ("Operator", "Avg Speedup", "DTypes")
widths = [
    max(len(headers[index]), *(len(row[index]) for row in rows))
    for index in range(len(headers))
]


def border():
    return "+" + "+".join("-" * (width + 2) for width in widths) + "+"


def format_row(values):
    cells = []
    for index, value in enumerate(values):
        if index == 1:
            cells.append(f" {value:>{widths[index]}} ")
        else:
            cells.append(f" {value:<{widths[index]}} ")
    return "|" + "|".join(cells) + "|"


print()
print("Average speedup by operator:")
print(border())
print(format_row(headers))
print(border())
for row in rows:
    print(format_row(row))
print(border())
PY
}

show_usage() {
  cat <<EOF
Usage:
  TEST_DATE=20260527 [COMMIT_ID=<commit>] [GPUS=0,1] [OPS_LIST=ops.txt] ./run_test.sh
  ./run_test.sh --init-only

Description:
  Bootstrap and run FlagGems tests from a worktree directory. On a clean
  environment, this script uses the current directory as the worktree root,
  creates a default .env, clones FLAGGEMS_REPO from GitHub, and creates
  ./\${TEST_DATE}
  with git worktree when it does not exist.

  The local tools directory is not generated by this script. Copy any custom
  tools into the worktree root manually when needed.

  COMMIT_ID specifies the detached worktree HEAD; default is master.

Environment variables:
  DOTENV_FILE    Optional. .env file loaded at startup.
                 Default: .env next to run_test.sh.

Generated .env defaults:
  TEST_DATE      Current date when the value is first generated.
  OPS_LIST       ops.txt
  COMMIT_ID      master
  GPUS           0,1
  FLAGGEMS_REPO  \${HOME}/FlagGems
  FLAGGEMS_URL   https://github.com/flagos-ai/FlagGems.git
Options:
  --init-only    Create/update the repository and requested worktree, then exit.
EOF
}

INIT_ONLY=0
case "${1:-}" in
  -h|--help)
    show_usage
    exit 0
    ;;
  --init-only)
    INIT_ONLY=1
    ;;
  "")
    ;;
  *)
    echo "ERROR: unknown argument: $1" >&2
    echo "Run './run_test.sh --help' for usage." >&2
    exit 1
    ;;
esac

ensure_test_worktree

if [ "${INIT_ONLY}" -eq 1 ]; then
  echo "INFO: Bootstrap finished. WORKTREE_ROOT=${WORKTREE_ROOT}" >&2
  exit 0
fi

OPS_LIST_PATH=$(make_absolute_path "${OPS_LIST}")

if [ ! -f "${OPS_LIST_PATH}" ]; then
  echo "ERROR: ${OPS_LIST_PATH} must exist as an operator list file" >&2
  exit 1
fi

if [ ! -f "${TEST_SOURCE_DIR}/tools/run_tests.py" ]; then
  echo "ERROR: ${TEST_SOURCE_DIR}/tools/run_tests.py does not exist" >&2
  echo "Copy the required tools directory into the worktree, or use a FlagGems commit that contains it." >&2
  exit 1
fi

require_command python3
mkdir -p "${RESULT_DIR}" || exit 1

env -C "${TEST_SOURCE_DIR}" PYTHONPATH="${TEST_SOURCE_DIR}/src${PYTHONPATH:+:${PYTHONPATH}}" python3 tools/run_tests.py \
--gpus "${GPUS}"  \
--output "${RESULT_DIR}/" \
--op-list "${OPS_LIST_PATH}"  \
--dump-output
test_status=$?

print_average_speedup_table "${RESULT_DIR}/summary.json" || true

exit "${test_status}"