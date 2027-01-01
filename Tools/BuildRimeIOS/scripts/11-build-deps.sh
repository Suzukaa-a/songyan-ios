#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# 11-build-deps.sh — build the four pinned third-party deps plus the only
# compiled boost library (boost_regex) for BOTH iOS slices:
#   arm64 iOS Simulator -> prefix/sim-arm64
#   arm64 iOS device    -> prefix/device-arm64
#
# Sources are reused read-only from .local/engine/src/librime/deps/* (pinned
# commits verified by 10-verify-sources.sh). Everything is installed into the
# per-slice prefixes under .local/ios-engine/.
#
# Safety: no deletions. If a library already exists in the target prefix the
# dep is skipped. To rebuild, point IOS_ROOT at a fresh directory.
# ---------------------------------------------------------------------------
set -euo pipefail
# shellcheck disable=SC1091
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/00-common.sh"

verify_pins

# Rewrite the checkout root in __FILE__ strings and debug info so the shipped
# archives carry no absolute build-machine paths.
PATH_MAP_FLAG="-ffile-prefix-map=${PROJECT_ROOT}=."

cmake_ios_dep() { # $1 name  $2 prefix  $3 sdk  $4 slice-label ... extra cmake args
  local name="$1" prefix="$2" sdk="$3" label="$4"; shift 4
  local lib=""
  case "${name}" in
    leveldb) lib="lib/libleveldb.a" ;;
    marisa-trie) lib="lib/libmarisa.a" ;;
    opencc) lib="lib/libopencc.a" ;;
    yaml-cpp) lib="lib/libyaml-cpp.a" ;;
    *) die "unknown dep ${name}" ;;
  esac
  if [[ -f "${prefix}/${lib}" ]]; then
    say "skip ${name} (${prefix}/${lib} present)"
    return
  fi
  local src="${DEP_SRC_ROOT}/${name}"
  local bdir
  bdir="$(new_isolated_dir "${BUILD_DIR_ROOT}/${label}/${name}")"
  local log
  log="$(logfile "deps-${name}" "${label}")"
  say "configure ${name} [${label}] -> ${prefix}"
  if [[ "${name}" == "opencc" ]]; then
    # Link the pinned marisa-trie installed above, not OpenCC's bundled copy.
    # OpenCC compiles its install directories in, and no prefix map rewrites them.
    # Only the static library is taken from the build tree, so "/" stands in for
    # them; librime always passes OpenCC an absolute config path.
    set -- "$@" -DUSE_SYSTEM_MARISA:BOOL=ON \
      -DCMAKE_PREFIX_PATH:PATH="${prefix}" \
      -DLIBMARISA:FILEPATH="${prefix}/lib/libmarisa.a" \
      -DBUILD_OPENCC_JIEBA_PLUGIN:BOOL=OFF \
      -DCMAKE_INSTALL_PREFIX:PATH=/ \
      -DCMAKE_CXX_FLAGS:STRING="-I${prefix}/include ${PATH_MAP_FLAG}"
  else
    set -- "$@" -DCMAKE_CXX_FLAGS:STRING="${PATH_MAP_FLAG}"
  fi
  set -- "$@" -DCMAKE_C_FLAGS:STRING="${PATH_MAP_FLAG}"
  local common
  read -ra common <<<"$(ios_cmake_common "${prefix}" "${sdk}")"
  "${CMAKE}" -S "${src}" -B "${bdir}" \
    "${common[@]}" "$@" >"${log}" 2>&1 \
    || { tail -40 "${log}" >&2; die "configure ${name} [${label}] failed (log ${log})"; }
  local target=install
  # Installing OpenCC also builds its dictionaries, which runs its own tools:
  # iOS binaries here. The app ships its dictionaries, so only the library is built.
  [[ "${name}" == "opencc" ]] && target=libopencc
  "${CMAKE}" --build "${bdir}" --target "${target}" -j "${NPROC}" >>"${log}" 2>&1 \
    || { tail -60 "${log}" >&2; die "build ${name} [${label}] failed (log ${log})"; }
  if [[ "${name}" == "opencc" ]]; then
    mkdir -p "${prefix}/include/opencc"
    cp "${bdir}/src/libopencc.a" "${prefix}/lib/"
    cp "${src}"/src/*.hpp "${src}/src/opencc.h" "${prefix}/include/opencc/"
  fi
  [[ -f "${prefix}/${lib}" ]] || die "${name} [${label}] produced no ${lib}"
  say "ok ${name} [${label}]"
}

build_boost_regex_for() { # $1 prefix  $2 sdk  $3 target  $4 label
  local prefix="$1" sdk="$2" target="$3" label="$4"
  local out="${prefix}/lib/libboost_regex.a"
  [[ -f "${out}" ]] && { say "skip boost_regex (${out} present)"; return; }
  local log bdir
  log="$(logfile "boost-regex" "${label}")"
  bdir="$(new_isolated_dir "${BUILD_DIR_ROOT}/${label}/boost")"
  say "build boost_regex [${label}] (headers from ${BOOST_SRC})"
  "${CXX}" -std=c++17 -O2 -c "${PATH_MAP_FLAG}" \
    -I"${BOOST_SRC}" \
    -target "${target}" -isysroot "${sdk}" \
    "${BOOST_SRC}/libs/regex/src/posix_api.cpp" \
    -o "${bdir}/posix_api.o" >"${log}" 2>&1 \
    || { tail -40 "${log}" >&2; die "boost posix_api [${label}] failed"; }
  "${CXX}" -std=c++17 -O2 -c "${PATH_MAP_FLAG}" \
    -I"${BOOST_SRC}" \
    -target "${target}" -isysroot "${sdk}" \
    "${BOOST_SRC}/libs/regex/src/wide_posix_api.cpp" \
    -o "${bdir}/wide_posix_api.o" >>"${log}" 2>&1 \
    || { tail -40 "${log}" >&2; die "boost wide_posix_api [${label}] failed"; }
  "${AR}" crs "${out}" "${bdir}/posix_api.o" "${bdir}/wide_posix_api.o"
  "${RANLIB}" "${out}"
  say "ok boost_regex [${label}] -> ${out}"
}

# --- simulator slice ---------------------------------------------------------
say "building deps for iOS Simulator (arm64)"
for dep in "${RIME_DEPS[@]}"; do
  case "${dep}" in
    leveldb) cmake_ios_dep "${dep}" "${PREFIX_SIM}" "${SIM_SDK}" sim \
            -DLEVELDB_BUILD_BENCHMARKS:BOOL=OFF -DLEVELDB_BUILD_TESTS:BOOL=OFF ;;
    marisa-trie) cmake_ios_dep "${dep}" "${PREFIX_SIM}" "${SIM_SDK}" sim \
            -DCMAKE_POSITION_INDEPENDENT_CODE:BOOL=ON -DBUILD_TESTING:BOOL=OFF -DENABLE_TOOLS:BOOL=OFF ;;
    opencc) cmake_ios_dep "${dep}" "${PREFIX_SIM}" "${SIM_SDK}" sim \
            -DBUILD_SHARED_LIBS:BOOL=OFF -DCMAKE_MACOSX_BUNDLE:BOOL=OFF ;;
    yaml-cpp) cmake_ios_dep "${dep}" "${PREFIX_SIM}" "${SIM_SDK}" sim \
            -DYAML_CPP_BUILD_CONTRIB:BOOL=OFF -DYAML_CPP_BUILD_TESTS:BOOL=OFF -DYAML_CPP_BUILD_TOOLS:BOOL=OFF ;;
  esac
done
build_boost_regex_for "${PREFIX_SIM}" "${SIM_SDK}" "${SIM_TARGET}" sim

# --- device slice ------------------------------------------------------------
say "building deps for iOS device (arm64)"
for dep in "${RIME_DEPS[@]}"; do
  case "${dep}" in
    leveldb) cmake_ios_dep "${dep}" "${PREFIX_DEV}" "${DEV_SDK}" dev \
            -DLEVELDB_BUILD_BENCHMARKS:BOOL=OFF -DLEVELDB_BUILD_TESTS:BOOL=OFF ;;
    marisa-trie) cmake_ios_dep "${dep}" "${PREFIX_DEV}" "${DEV_SDK}" dev \
            -DCMAKE_POSITION_INDEPENDENT_CODE:BOOL=ON -DBUILD_TESTING:BOOL=OFF -DENABLE_TOOLS:BOOL=OFF ;;
    opencc) cmake_ios_dep "${dep}" "${PREFIX_DEV}" "${DEV_SDK}" dev \
            -DBUILD_SHARED_LIBS:BOOL=OFF -DCMAKE_MACOSX_BUNDLE:BOOL=OFF ;;
    yaml-cpp) cmake_ios_dep "${dep}" "${PREFIX_DEV}" "${DEV_SDK}" dev \
            -DYAML_CPP_BUILD_CONTRIB:BOOL=OFF -DYAML_CPP_BUILD_TESTS:BOOL=OFF -DYAML_CPP_BUILD_TOOLS:BOOL=OFF ;;
  esac
done
build_boost_regex_for "${PREFIX_DEV}" "${DEV_SDK}" "${DEV_TARGET}" dev

# --- verification ------------------------------------------------------------
for prefix in "${PREFIX_SIM}" "${PREFIX_DEV}"; do
  for lib in libleveldb.a libmarisa.a libopencc.a libyaml-cpp.a libboost_regex.a; do
    [[ -f "${prefix}/lib/${lib}" ]] || die "missing ${prefix}/lib/${lib}"
  done
  verify_marisa_prefix "${prefix}"
done
for hdr in leveldb/db.h marisa.h opencc/opencc.h yaml-cpp/yaml.h; do
  for prefix in "${PREFIX_SIM}" "${PREFIX_DEV}"; do
    [[ -f "${prefix}/include/${hdr}" ]] || die "missing header ${prefix}/include/${hdr}"
  done
done
say "iOS deps complete (sim + device)"
