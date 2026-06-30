#!/usr/bin/env bash
set -u

# Run selected benchmark cases through the existing pytest benchmark tests.
# Each suite case is launched as an independent pytest process so CUDA/PyTorch
# allocator state does not leak from previous cases.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEFAULT_WORKTREE="$(cd "${SCRIPT_DIR}/../20260527" && pwd)"

WORKTREE="${DEFAULT_WORKTREE}"
SUITE=0
OPS="index_copy,index_copy_,nll_loss2d_backward"
OP=""
DTYPE=""
DTYPES="float16,float32,bfloat16"
SHAPE=""
SHAPES=""
LEVEL="core"
MODE="kernel"
WARMUP="1000"
ITER="100"
STOP_ON_FAIL=0
SUMMARY=()
PASS_COUNT=0
FAIL_COUNT=0

usage() {
  cat <<'USAGE'
Usage:
  tools/bench_single_cases.sh --op OP --dtype DTYPE --shape SHAPE [options]
  tools/bench_single_cases.sh --suite [--ops OP1,OP2] [options]

Options:
  --worktree PATH      Benchmark worktree. Default: ../20260527
  --op OP             Operator name, e.g. index_copy or concatenate
  --dtype DTYPE       Dtype for single-case mode, e.g. float32
  --dtypes DTYPES     Comma-separated dtypes for --suite. Default: float16,float32,bfloat16
  --shape SHAPE       Comma-separated shape, e.g. 1073741824 or 1024,65536,4,8
  --shapes SHAPES     Semicolon-separated shapes for --suite, e.g. "64,64;4096,4096"
  --suite             Run default dtype/shape matrix, one pytest process per case
  --ops OPS           Comma-separated ops for --suite
  --level LEVEL       pytest benchmark --level. Default: core
  --mode MODE         pytest benchmark --mode. Default: kernel
  --warmup N          pytest benchmark --warmup. Default: 1000
  --iter N            pytest benchmark --iter. Default: 100
  --stop-on-fail      Stop suite at first failed case
  -h, --help          Show this help

Examples:
  tools/bench_single_cases.sh --op index_copy --dtype float32 --shape 1073741824
  tools/bench_single_cases.sh --suite --ops index_copy,index_copy_,nll_loss2d_backward
  tools/bench_single_cases.sh --suite --ops concatenate,stack,vstack
USAGE
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --worktree) WORKTREE="$2"; shift 2 ;;
    --suite) SUITE=1; shift ;;
    --ops) OPS="$2"; shift 2 ;;
    --op) OP="$2"; shift 2 ;;
    --dtype) DTYPE="$2"; shift 2 ;;
    --dtypes) DTYPES="$2"; shift 2 ;;
    --shape) SHAPE="$2"; shift 2 ;;
    --shapes) SHAPES="$2"; shift 2 ;;
    --level) LEVEL="$2"; shift 2 ;;
    --mode) MODE="$2"; shift 2 ;;
    --warmup) WARMUP="$2"; shift 2 ;;
    --iter) ITER="$2"; shift 2 ;;
    --stop-on-fail) STOP_ON_FAIL=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; usage; exit 1 ;;
  esac
done

case_shapes() {
  if [[ -n "${SHAPES}" ]]; then
    tr ';' '\n' <<< "${SHAPES}"
    return 0
  fi

  case "$1" in
    nll_loss2d_backward)
      printf '%s\n' \
        "64,64,4,8" \
        "256,256,4,8" \
        "1024,1024,4,8" \
        "4096,4096,4,8" \
        "1024,65536,4,8"
      ;;
    *)
      printf '%s\n' \
        "1073741824" \
        "64,64" \
        "4096,4096" \
        "64,512,512" \
        "1024,1024,1024"
      ;;
  esac
}

nodeid_for_op() {
  local op="$1"
  local file_base

  case "$1" in
    index_copy) echo "benchmark/test_index_copy.py::test_index_copy" ;;
    index_copy_) echo "benchmark/test_index_copy.py::test_index_copy_" ;;
    nll_loss2d_backward) echo "benchmark/test_nll_loss2d.py::test_nll_loss2d_backward" ;;
    *)
      file_base="${op}"
      if [[ -f "${WORKTREE}/benchmark/test_${file_base}.py" ]]; then
        echo "benchmark/test_${file_base}.py::test_${op}"
        return 0
      fi

      if [[ "${op}" == *_ ]]; then
        file_base="${op%_}"
        if [[ -f "${WORKTREE}/benchmark/test_${file_base}.py" ]]; then
          echo "benchmark/test_${file_base}.py::test_${op}"
          return 0
        fi
      fi

      if [[ "${op}" == *_backward ]]; then
        file_base="${op%_backward}"
        if [[ -f "${WORKTREE}/benchmark/test_${file_base}.py" ]]; then
          echo "benchmark/test_${file_base}.py::test_${op}"
          return 0
        fi
      fi

      if [[ "${op}" == *_forward ]]; then
        file_base="${op%_forward}"
        if [[ -f "${WORKTREE}/benchmark/test_${file_base}.py" ]]; then
          echo "benchmark/test_${file_base}.py::test_${op}"
          return 0
        fi
      fi

      echo "Cannot infer benchmark nodeid for op: ${op}" >&2
      echo "Expected one of: benchmark/test_${op}.py::test_${op}, stripped trailing _, stripped _forward/_backward" >&2
      return 1
      ;;
  esac
}

record_result() {
  local op="$1"
  local dtype="$2"
  local shape="$3"
  local rc="$4"
  local status

  if [[ "${rc}" -eq 0 ]]; then
    status="PASS"
    PASS_COUNT=$((PASS_COUNT + 1))
  else
    status="FAIL(${rc})"
    FAIL_COUNT=$((FAIL_COUNT + 1))
  fi

  SUMMARY+=("${status}|${op}|${dtype}|[${shape}]")
}

print_summary() {
  local total
  total=$((PASS_COUNT + FAIL_COUNT))

  echo
  echo "===== case summary ====="
  echo "total=${total} pass=${PASS_COUNT} fail=${FAIL_COUNT}"
  printf '%-10s %-22s %-10s %s\n' "status" "op" "dtype" "shape"
  printf '%-10s %-22s %-10s %s\n' "------" "--" "-----" "-----"

  local entry status op dtype shape
  for entry in "${SUMMARY[@]}"; do
    IFS='|' read -r status op dtype shape <<< "${entry}"
    printf '%-10s %-22s %-10s %s\n' "${status}" "${op}" "${dtype}" "${shape}"
  done
}

run_case() {
  local op="$1"
  local dtype="$2"
  local shape="$3"
  local nodeid tmpdir shape_file rc

  nodeid="$(nodeid_for_op "$op")" || return 1
  tmpdir="$(mktemp -d)"
  shape_file="${tmpdir}/shape.yaml"
  cat > "${shape_file}" <<EOF
${op}:
  shapes:
    - [${shape}]
EOF

  echo "===== op=${op} dtype=${dtype} shape=[${shape}] ====="
  (
    cd "${WORKTREE}" || exit 1
    # Avoid vendor-specific benchmark shape-file overrides so --shape_file can
    # drive the existing test with exactly the requested single case.
    GEMS_VENDOR=nvidia python3 -m pytest "${nodeid}" -s --tb=short \
      --level "${LEVEL}" --mode "${MODE}" --warmup "${WARMUP}" --iter "${ITER}" \
      --dtypes "${dtype}" --shape_file "${shape_file}"
  )
  rc=$?
  rm -rf "${tmpdir}"
  echo "exit_code=${rc}"
  return "${rc}"
}

if [[ "${SUITE}" -eq 0 ]]; then
  if [[ -z "${OP}" || -z "${DTYPE}" || -z "${SHAPE}" ]]; then
    echo "--op, --dtype and --shape are required unless --suite is used" >&2
    usage
    exit 1
  fi
  run_case "${OP}" "${DTYPE}" "${SHAPE}"
  rc=$?
  record_result "${OP}" "${DTYPE}" "${SHAPE}" "${rc}"
  print_summary
  exit "${rc}"
fi

suite_rc=0
IFS=',' read -r -a op_list <<< "${OPS}"
IFS=',' read -r -a dtype_list <<< "${DTYPES}"
for op_item in "${op_list[@]}"; do
  for dtype_item in "${dtype_list[@]}"; do
    while IFS= read -r shape_item; do
      run_case "${op_item}" "${dtype_item}" "${shape_item}"
      rc=$?
      record_result "${op_item}" "${dtype_item}" "${shape_item}" "${rc}"
      if [[ "${rc}" -ne 0 ]]; then
        suite_rc="${rc}"
        if [[ "${STOP_ON_FAIL}" -eq 1 ]]; then
          print_summary
          exit "${suite_rc}"
        fi
      fi
    done < <(case_shapes "${op_item}")
  done
done

print_summary
exit "${suite_rc}"
