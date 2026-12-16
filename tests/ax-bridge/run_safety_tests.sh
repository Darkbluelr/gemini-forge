#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
SRC_DIR="${REPO_ROOT}/packages/ax-bridge/src"
CONFIG_PATH="${REPO_ROOT}/packages/ax-bridge/config.example.json"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --src)
      SRC_DIR="$2"
      shift 2
      ;;
    --config)
      CONFIG_PATH="$2"
      shift 2
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 2
      ;;
  esac
done

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/ax_safety_redteam.XXXXXX")"
trap 'rm -rf "${TMP_DIR}"' EXIT

cp "${SCRIPT_DIR}/safety_guard_redteam.swift" "${TMP_DIR}/main.swift"

SRCS=()
for f in "${SRC_DIR}"/*.swift; do
  [[ "$(basename "$f")" == "main.swift" ]] && continue
  SRCS+=("$f")
done

echo "[1/2] Compiling SafetyGuard red-team test harness against ${SRC_DIR}"
swiftc \
  -framework AppKit \
  -framework ApplicationServices \
  -framework CoreAudio \
  -framework Security \
  "${SRCS[@]}" \
  "${TMP_DIR}/main.swift" \
  -o "${TMP_DIR}/safety_guard_redteam_bin"

echo "[2/2] Running exhaustive red-team security suite (config: ${CONFIG_PATH})"
"${TMP_DIR}/safety_guard_redteam_bin" "${CONFIG_PATH}"

cp "${SCRIPT_DIR}/input_guard_tests.swift" "${TMP_DIR}/main.swift"
echo "[3/3] Compiling and running foreground input-guard test suite against ${SRC_DIR}"
swiftc \
  -framework AppKit \
  -framework ApplicationServices \
  -framework CoreAudio \
  -framework Security \
  "${SRCS[@]}" \
  "${TMP_DIR}/main.swift" \
  -o "${TMP_DIR}/input_guard_tests_bin"
"${TMP_DIR}/input_guard_tests_bin"
