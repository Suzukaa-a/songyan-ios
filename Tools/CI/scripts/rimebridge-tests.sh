#!/usr/bin/env bash
# Runs the RimeBridge Swift package tests inside an arm64 iOS simulator through xcodebuild.
# RimeBridge links the committed ios-arm64-simulator slice of Vendored/RimeKit.xcframework and
# has no macOS slice, so it runs on an iOS simulator rather than via macOS swift test.
#
# Env: SIM_NAME (default Songyan-RimeBridgeTests), SIM_DEVICE_TYPE (default iPhone-17-Pro),
#      SIM_RUNTIME (default newest iOS), DEVELOPER_DIR, CONFIGURATION (default Debug).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"
# shellcheck source=lib/xcode.sh
source "${SCRIPT_DIR}/lib/xcode.sh"
# shellcheck source=lib/simulator.sh
source "${SCRIPT_DIR}/lib/simulator.sh"

SIM_NAME="${SIM_NAME:-Songyan-RimeBridgeTests}"
CONFIGURATION="${CONFIGURATION:-Debug}"
case "${CONFIGURATION}" in Debug|Release) ;; *) echo "CONFIGURATION must be Debug|Release" >&2; exit 64 ;; esac
DERIVED="${CI_OUTPUT_ROOT}/rimebridge-tests"
mkdir -p "${DERIVED}"
DERIVED="$(cd "${DERIVED}" && pwd)"
LOG="${DERIVED}/xcodebuild.log"

require_xcode >/dev/null
UDID="$(ensure_booted_simulator "${SIM_NAME}" "rimebridge-tests")"

echo "[rimebridge-tests] simulator ${SIM_NAME} ${UDID}"
(
  cd "${CI_ROOT}/Packages/RimeBridge"
  "${DEVELOPER_DIR}/usr/bin/xcodebuild" \
    -scheme RimeBridge -configuration "${CONFIGURATION}" \
    -destination "platform=iOS Simulator,id=${UDID}" \
    -derivedDataPath "${DERIVED}" \
    -jobs "${XCODE_BUILD_JOBS:-4}" \
    CODE_SIGN_IDENTITY=- CODE_SIGNING_ALLOWED=YES CODE_SIGNING_REQUIRED=NO \
    DEVELOPMENT_TEAM='' ARCHS=arm64 ONLY_ACTIVE_ARCH=YES \
    -testLanguage zh-Hans -testRegion CN \
    test
) >"${LOG}" 2>&1 || {
  tail -40 "${LOG}" >&2
  echo "[rimebridge-tests] failed; full log: ${LOG}" >&2
  exit 1
}
grep -E "Test Case .* (passed|failed)|Executed [0-9]+ test" "${LOG}" | tail -20 || true
echo "[rimebridge-tests] log: ${LOG}"
