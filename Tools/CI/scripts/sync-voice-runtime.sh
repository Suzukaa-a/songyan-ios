#!/usr/bin/env bash
# Sync the speech decoder and optional punctuation editor used by VoiceKit.
# Usage: Tools/CI/scripts/sync-voice-runtime.sh [--check] /path/to/songyan-lm /path/to/songyan-asr
set -euo pipefail

check=false
if [[ ${1:-} == --check ]]; then
    check=true
    shift
fi

speech=${1:?missing songyan-lm path}/runtime
editor=${2:?missing songyan-asr path}/runtime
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
    "$speech"/include/{songyan_dictation,songyan_inference,songyan_speech}.h \
    "$speech"/src/{ctc_prefix,english_numerals,mobile_conformer,mobile_features,quantized,speech_internal,speech_routing,speech_utf8}.h \
    "$speech"/src/{mobile_aed,mobile_audio,mobile_dictation,mobile_transcription,sylm_engine}.cc
sync_sources "$dest/editor" "$editor/include/songyan_asr.h" "$editor/src/syasr_engine.cc"
