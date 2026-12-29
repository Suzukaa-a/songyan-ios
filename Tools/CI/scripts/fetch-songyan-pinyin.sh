#!/usr/bin/env bash
# Fetch the official Songyan Pinyin scheme archive for CI / local iOS bundling.
# Never commits scheme files into git: caches under .local/bundled-schemes/ (gitignored).
#
# Usage: Tools/CI/scripts/fetch-songyan-pinyin.sh [--refresh]
#   The release tag, URL and SHA-256 digest are pinned in Tools/CI/songyan-pinyin.env.
#   The cached archive is reused only while it passes zip validation and matches the pinned SHA-256.
#   Missing, malformed or mismatched checksums fail closed with a non-zero exit code.
# Env:
#   SONGYAN_PINYIN_ZIP       Optional local zip path to use instead of downloading.
#   SONGYAN_PINYIN_URL       Override download URL (default: pinned URL from manifest).
#   SONGYAN_PINYIN_SHA256    Override expected 64-hex SHA-256 digest (default: manifest).
#   SONGYAN_PINYIN_MANIFEST  Override manifest path (default: Tools/CI/songyan-pinyin.env).
#   SONGYAN_PINYIN_CACHE_DIR Override cache directory (default: .local/bundled-schemes).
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

URL_OVERRIDE="${SONGYAN_PINYIN_URL:-}"
HAS_SHA_OVERRIDE=0
SHA_OVERRIDE=""
if [[ "${SONGYAN_PINYIN_SHA256+x}" == "x" ]]; then
  HAS_SHA_OVERRIDE=1
  SHA_OVERRIDE="${SONGYAN_PINYIN_SHA256}"
fi

MANIFEST="${SONGYAN_PINYIN_MANIFEST:-${SCRIPT_DIR}/../songyan-pinyin.env}"
if [[ ! -f "${MANIFEST}" ]]; then
  echo "[fetch-songyan-pinyin] missing manifest: ${MANIFEST}" >&2
  exit 1
fi
# shellcheck source=../songyan-pinyin.env
source "${MANIFEST}"

URL="${URL_OVERRIDE:-${SONGYAN_PINYIN_URL:-}}"
if (( HAS_SHA_OVERRIDE )); then
  EXPECTED_SHA="${SHA_OVERRIDE}"
else
  EXPECTED_SHA="${SONGYAN_PINYIN_SHA256:-}"
fi

if [[ -z "${URL}" ]]; then
  echo "[fetch-songyan-pinyin] missing download URL in ${MANIFEST}" >&2
  exit 1
fi
if [[ ! "${EXPECTED_SHA}" =~ ^[0-9a-f]{64}$ ]]; then
  echo "[fetch-songyan-pinyin] invalid or missing expected SHA-256 digest: '${EXPECTED_SHA}'" >&2
  exit 1
fi

CACHE_DIR="${SONGYAN_PINYIN_CACHE_DIR:-${CI_ROOT}/.local/bundled-schemes}"
DEST="${CACHE_DIR}/songyan-pinyin.zip"
mkdir -p "${CACHE_DIR}"

sha256_of() { shasum -a 256 "$1" | awk '{print $1}'; }

if (( ! REFRESH )) && [[ -f "${DEST}" ]]; then
  if verify_zip "${DEST}" 2>/dev/null && [[ "$(sha256_of "${DEST}")" == "${EXPECTED_SHA}" ]]; then
    echo "[fetch-songyan-pinyin] cached ${DEST} matches pinned ${SONGYAN_PINYIN_VERSION:-archive}" >&2
    printf '%s\n' "${DEST}"
    exit 0
  fi
  echo "[fetch-songyan-pinyin] cached archive does not match pinned checksum; re-downloading" >&2
fi

TMP="${DEST}.tmp.$$"
trap 'rm -f "${TMP}"' EXIT
echo "[fetch-songyan-pinyin] downloading ${URL}" >&2
curl --fail --location --silent --show-error --retry 3 --retry-delay 2 \
  --connect-timeout 20 --max-time 300 \
  --output "${TMP}" "${URL}"
verify_zip "${TMP}"
ACTUAL_SHA="$(sha256_of "${TMP}")"
if [[ "${ACTUAL_SHA}" != "${EXPECTED_SHA}" ]]; then
  echo "[fetch-songyan-pinyin] checksum mismatch for ${URL}: expected ${EXPECTED_SHA}, got ${ACTUAL_SHA}" >&2
  exit 1
fi
mv -f "${TMP}" "${DEST}"
trap - EXIT
echo "[fetch-songyan-pinyin] ready: ${DEST}" >&2
printf '%s\n' "${DEST}"
