#!/usr/bin/env bash
# Fetch the official Songyan Pinyin scheme archive for CI / local iOS bundling.
# Never commits scheme files into git: caches under .local/bundled-schemes/ (gitignored).
#
# Usage: Tools/CI/scripts/fetch-songyan-pinyin.sh [--refresh]
# Env:
#   SONGYAN_PINYIN_ZIP   Optional local zip path to use instead of downloading.
#   SONGYAN_PINYIN_URL   Override download URL (default: latest GitHub Release asset).
# Output:
#   Prints the verified path to songyan-pinyin.zip on stdout; diagnostics go to stderr.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

REFRESH=0
for arg in "$@"; do
  case "${arg}" in
    --refresh) REFRESH=1 ;;
    *) echo "usage: fetch-songyan-pinyin.sh [--refresh]" >&2; exit 64 ;;
  esac
done

DEFAULT_URL="https://github.com/Suzukaa-a/songyan-pinyin/releases/latest/download/songyan-pinyin.zip"
URL="${SONGYAN_PINYIN_URL:-${DEFAULT_URL}}"
CACHE_DIR="${CI_ROOT}/.local/bundled-schemes"
DEST="${CACHE_DIR}/songyan-pinyin.zip"

verify_zip() {
  local zip_path="$1"
  [[ -s "${zip_path}" ]] || { echo "[fetch-songyan-pinyin] empty archive: ${zip_path}" >&2; return 1; }
  python3 - "${zip_path}" <<'PY'
import sys, zipfile
path = sys.argv[1]
try:
    with zipfile.ZipFile(path, "r") as zf:
        names = zf.namelist()
except zipfile.BadZipFile as exc:
    sys.stderr.write(f"[fetch-songyan-pinyin] invalid zip {path}: {exc}\n")
    sys.exit(1)
required = (
    "songyan_pinyin.schema.yaml",
    "default.yaml",
    "dicts/songyan_hotwords.dict.yaml",
    "dicts/songyan_en_hotwords.dict.yaml",
)
for req in required:
    if not any(n == req or n.endswith("/" + req) for n in names):
        sys.stderr.write(f"[fetch-songyan-pinyin] archive missing {req}: {path}\n")
        sys.exit(1)
PY
}

if [[ -n "${SONGYAN_PINYIN_ZIP:-}" ]]; then
  verify_zip "${SONGYAN_PINYIN_ZIP}"
  printf '%s\n' "${SONGYAN_PINYIN_ZIP}"
  exit 0
fi

mkdir -p "${CACHE_DIR}"

if (( ! REFRESH )) && [[ -f "${DEST}" ]] && verify_zip "${DEST}" 2>/dev/null; then
  echo "[fetch-songyan-pinyin] using cached ${DEST}" >&2
  printf '%s\n' "${DEST}"
  exit 0
fi

TMP="${DEST}.tmp.$$"
trap 'rm -f "${TMP}"' EXIT
echo "[fetch-songyan-pinyin] downloading ${URL}" >&2
curl --fail --location --silent --show-error --retry 3 --retry-delay 2 \
  --connect-timeout 20 --max-time 300 \
  --output "${TMP}" "${URL}"
verify_zip "${TMP}"
mv -f "${TMP}" "${DEST}"
trap - EXIT
echo "[fetch-songyan-pinyin] ready: ${DEST}" >&2
printf '%s\n' "${DEST}"
