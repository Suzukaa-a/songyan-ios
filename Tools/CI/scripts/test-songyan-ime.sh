#!/usr/bin/env bash
# Compiles and runs the standalone C++20 songyan_ime host test suite in a
# temporary directory. Requires only a C++20 compiler (no librime or Xcode).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

CXX="${CXX:-c++}"
SRC_DIR="${CI_ROOT}/Tools/BuildRimeIOS/src/songyan_ime"
TEST_SRC="${CI_ROOT}/Tools/BuildRimeIOS/tests/test_songyan_ime.cc"

TMP_DIR="$(mktemp -d)"
cleanup() {
  rm -rf "${TMP_DIR}"
}
trap cleanup EXIT

echo "[test-songyan-ime] compiling with ${CXX} -std=c++20 -O2"
"${CXX}" -std=c++20 -O2 -I"${SRC_DIR}" "${TEST_SRC}" "${SRC_DIR}"/*.cc -o "${TMP_DIR}/test_songyan_ime"

echo "[test-songyan-ime] running test_songyan_ime"
(
  cd "${TMP_DIR}"
  ./test_songyan_ime
)
