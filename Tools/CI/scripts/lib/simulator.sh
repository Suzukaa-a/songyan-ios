#!/usr/bin/env bash
# Shared iOS Simulator discovery, creation, and boot helper for XCTest CI scripts.
# Env: SIM_DEVICE_TYPE (default iPhone-17-Pro), SIM_RUNTIME (default newest iOS).
set -euo pipefail

# Ensures an available simulator named $1 exists and is booted, then prints its UDID.
# Optional $2 sets the log prefix (default: simulator).
ensure_booted_simulator() {
  local sim_name="$1"
  local prefix="${2:-simulator}"
  local device_type="${SIM_DEVICE_TYPE:-iPhone-17-Pro}"
  local simctl=(xcrun simctl)
  local udid=""

  udid="$("${simctl[@]}" list devices available | awk -v n="${sim_name}" '
    {
      line = $0
      sub(/^ +/, "", line)
      if (index(line, n " (") == 1 && match($0, /[0-9A-F-]{36}/)) {
        print substr($0, RSTART, RLENGTH)
        exit
      }
    }')"

  if [[ -z "${udid}" ]]; then
    # Some iOS runtimes in a fresh Xcode cannot pair with the preferred device type, so try the
    # requested runtime first and then every available one, newest first.
    local runtime_candidates=()
    local runtime
    [[ -z "${SIM_RUNTIME:-}" ]] || runtime_candidates+=("${SIM_RUNTIME}")
    while IFS= read -r runtime; do
      [[ -n "${runtime}" ]] && runtime_candidates+=("${runtime}")
    done < <("${simctl[@]}" list runtimes available | awk '/^iOS / {print $NF}' | sort -r)

    for runtime in ${runtime_candidates[@]+"${runtime_candidates[@]}"}; do
      if udid="$("${simctl[@]}" create "${sim_name}" \
        "com.apple.CoreSimulator.SimDeviceType.${device_type}" "${runtime}" 2>/dev/null)"; then
        echo "[${prefix}] created simulator ${sim_name} (${runtime})" >&2
        break
      fi
      udid=""
    done
    [[ -n "${udid}" ]] || {
      echo "[${prefix}] cannot create a simulator for ${device_type}" >&2
      return 1
    }
  fi

  local devices state
  devices="$("${simctl[@]}" list devices)"
  state="$(grep -m1 "${udid}" <<<"${devices}" | sed -E 's/.*\(([A-Za-z]+)\)[[:space:]]*$/\1/')"
  [[ "${state}" == Booted || "${state}" == Booting ]] || "${simctl[@]}" boot "${udid}" >/dev/null
  "${simctl[@]}" bootstatus "${udid}" -b >/dev/null
  printf '%s\n' "${udid}"
}
