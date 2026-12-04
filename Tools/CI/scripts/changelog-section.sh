#!/usr/bin/env bash
# Prints one section of CHANGELOG.md: the release notes of a version, or the incremental
# unreleased changes since a previous tag (--since <git-ref>).
#
# Usage: Tools/CI/scripts/changelog-section.sh [--since <git-ref>] <X.Y.Z | 未发布> [CHANGELOG.md]
#
# A section starts at "## <name>" (anything after a space, such as a date, is ignored) and ends at the
# next "## " heading. When --since is given, bullets already present in <git-ref>'s matching section
# are omitted along with any subheading left empty, so pre-releases carry only changes since the
# previous pre-release while formal releases carry the full section since the previous release.
# Exits 1 when the resulting notes are missing or empty.
set -euo pipefail

since=""
if [[ "${1:-}" == "--since" ]]; then
  since=${2:?usage: Tools/CI/scripts/changelog-section.sh [--since <git-ref>] <X.Y.Z | 未发布> [CHANGELOG.md]}
  shift 2
fi
name=${1:?usage: Tools/CI/scripts/changelog-section.sh [--since <git-ref>] <X.Y.Z | 未发布> [CHANGELOG.md]}
file=${2:-$(dirname "$0")/../../../CHANGELOG.md}

python3 - "${name}" "${file}" "${since}" <<'PY'
import os
import subprocess
import sys

name, file_path, since = sys.argv[1:4]


def extract_section(text: str, section: str) -> str:
    lines = text.splitlines()
    out = []
    on = False
    for line in lines:
        if line.startswith("## "):
            if on:
                break
            head = line[3:]
            on = (head == section) or head.startswith(section + " ")
            continue
        if on:
            out.append(line)
    while out and not out[0].strip():
        out.pop(0)
    while out and not out[-1].strip():
        out.pop()
    return "\n".join(out)


def parse_groups(section_text: str):
    """Returns list of (heading_or_none, list_of_entry_strings)."""
    groups = []
    cur_heading = None
    cur_entries = []
    cur_entry = []

    def flush_entry():
        nonlocal cur_entry
        while cur_entry and not cur_entry[-1].strip():
            cur_entry.pop()
        if cur_entry:
            cur_entries.append("\n".join(cur_entry))
            cur_entry = []

    def flush_group():
        nonlocal cur_entries
        flush_entry()
        if cur_heading is not None or cur_entries:
            groups.append((cur_heading, cur_entries))
            cur_entries = []

    for line in section_text.splitlines():
        if line.startswith("### "):
            flush_group()
            cur_heading = line
            continue
        if not line.strip():
            flush_entry()
            continue
        if line.startswith("- ") or line.startswith("* "):
            flush_entry()
            cur_entry = [line.rstrip()]
        elif cur_entry:
            cur_entry.append(line.rstrip())
        else:
            cur_entry = [line.rstrip()]
    flush_group()
    return groups


def normalize(entry: str) -> str:
    return "\n".join(line.rstrip() for line in entry.strip().splitlines())


with open(file_path, "r", encoding="utf-8") as f:
    curr_body = extract_section(f.read(), name)

if not curr_body.strip():
    print(f'no notes under "## {name}" in {file_path}', file=sys.stderr)
    sys.exit(1)

if not since:
    print(curr_body)
    sys.exit(0)

repo_dir = os.path.dirname(os.path.abspath(file_path))
rel_path = os.path.basename(file_path)
top = subprocess.run(
    ["git", "-C", repo_dir, "rev-parse", "--show-toplevel"],
    capture_output=True,
    text=True,
)
if top.returncode == 0:
    repo_root = top.stdout.strip()
    rel_path = os.path.relpath(os.path.abspath(file_path), repo_root)
else:
    repo_root = repo_dir

prev = subprocess.run(
    ["git", "-C", repo_root, "show", f"{since}:{rel_path}"],
    capture_output=True,
    text=True,
)
prev_body = extract_section(prev.stdout, name) if prev.returncode == 0 else ""
prev_entries = {
    normalize(entry)
    for _, entries in parse_groups(prev_body)
    for entry in entries
}

out_blocks = []
for heading, entries in parse_groups(curr_body):
    kept = [e for e in entries if normalize(e) not in prev_entries]
    if not kept:
        continue
    if heading is not None:
        out_blocks.append(heading + "\n\n" + "\n".join(kept))
    else:
        out_blocks.append("\n".join(kept))

result = "\n\n".join(out_blocks).strip()
if not result:
    print(f'no new notes under "## {name}" in {file_path} since {since}', file=sys.stderr)
    sys.exit(1)

print(result)
PY
