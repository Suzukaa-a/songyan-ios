#!/usr/bin/env bash
# Sync the speech decoder and optional punctuation editor used by VoiceKit.
# Usage: Tools/CI/scripts/sync-voice-runtime.sh [--check] /path/to/songyan-asr
set -euo pipefail

check=false
if [[ ${1:-} == --check ]]; then
    check=true
    shift
fi

source=${1:?missing songyan-asr path}/runtime
dest=$(cd "$(dirname "$0")/../../.." && pwd)/Packages/VoiceKit/Sources/CSongyanVoice

sync_sources() {
    local out=$1 file
    shift
    if [[ $check == false ]]; then mkdir -p "$out"; fi
    for file in "$@"; do
        if [[ $check == true ]]; then
            cmp "$file" "$out/${file##*/}"
        elif ! cmp -s "$file" "$out/${file##*/}"; then
            cp "$file" "$out/"
        fi
    done
    local copies=("$out"/*)
    if (( ${#copies[@]} != $# )); then
        echo "Unexpected runtime sources in $out" >&2
        return 1
    fi
}

sync_sources "$dest/speech" \
    "$source"/include/{songyan_dictation,songyan_inference,songyan_speech}.h \
    "$source"/src/{ctc_prefix,english_numerals,mobile_conformer,mobile_features,quantized,speech_internal,speech_routing,speech_utf8}.h \
    "$source"/src/{mobile_aed,mobile_audio,mobile_dictation,mobile_transcription,sylm_engine}.cc
sync_sources "$dest/editor" "$source/include/songyan_asr.h" "$source/src/syasr_engine.cc"
