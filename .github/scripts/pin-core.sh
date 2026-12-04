#!/usr/bin/env bash
# Re-pin the WoowTech OpenDesign core image everywhere the add-on names it.
#
#   .github/scripts/pin-core.sh <tag YYYYMMDD.HHMM> <sha256:digest>
#
# The core must already be published as ghcr.io/woowtech/open-design-core:<tag> with that digest
# (.github/scripts/import-core.sh). Rewrites the current pin (read from the Dockerfile) in:
# Dockerfile (BUILD_FROM), build.yaml (tag only: Supervisor's local builder rejects digests),
# .github/workflows/build.yml (CORE_IMAGE), tests/validate.py, tests/core-base.test.mjs and the
# tag in README.md, README_zh-TW.md and DOCS.md, then checks that no file still names the old pin.
#
# Before rewriting anything it checks the new core's /etc/apk/world (when docker can pull the
# core): every constraint must be a `~` range, because an exact `=` version stops resolving once
# Alpine rebuilds that package and breaks the add-on's `apk add`. Any `=` refuses the re-pin. If
# docker is missing or the pull fails, the re-pin still happens and a warning says the world was
# NOT checked; run the printed command yourself before merging.
#
# Then review the core contract ARGs in the Dockerfile (CLI versions) separately, and run
# tests/run.sh and the container smoke.
set -Eeuo pipefail
cd "$(dirname "$0")/../.."

tag=${1:-}
digest=${2:-}
[[ "$tag" =~ ^[0-9]{8}\.[0-9]{4}$ ]] || { echo "tag must be YYYYMMDD.HHMM, got '$tag'" >&2; exit 64; }
[[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] || { echo "digest must be sha256:<64 hex>, got '$digest'" >&2; exit 64; }

repo=ghcr.io/woowtech/open-design-core
current=$(sed -n "s#^ARG BUILD_FROM=${repo}:\([0-9.]*\)@\(sha256:[0-9a-f]*\)\$#\1 \2#p" Dockerfile)
read -r old_tag old_digest <<<"$current"
[[ -n "${old_tag:-}" && -n "${old_digest:-}" ]] || { echo "no current core pin in Dockerfile" >&2; exit 65; }

new_ref="${repo}:${tag}@${digest}"
world_cmd="docker run --rm --entrypoint cat ${new_ref} /etc/apk/world"
world_checked=
if command -v docker >/dev/null 2>&1 && docker pull -q "$new_ref" >/dev/null 2>&1; then
  world=$(docker run --rm --entrypoint cat "$new_ref" /etc/apk/world) || { echo "cannot read /etc/apk/world from $new_ref" >&2; exit 1; }
  if exact=$(grep -F '=' <<<"$world"); then
    printf '%s\n' "$new_ref: /etc/apk/world pins exact versions; only ~ ranges are allowed:" "$exact" >&2
    exit 1
  fi
  world_checked=1
fi

# The docs name the core by tag only (README.md, README_zh-TW.md, DOCS.md): only a full
# ${repo}:<tag> reference is the current pin; past cores are named by bare tag and stay as they are.
files=(Dockerfile build.yaml .github/workflows/build.yml tests/validate.py tests/core-base.test.mjs README.md README_zh-TW.md DOCS.md)
for file in "${files[@]}"; do
  grep -qF "${repo}:${old_tag}" "$file" || { echo "$file does not name the current pin" >&2; exit 65; }
done
for file in "${files[@]}"; do
  sed -i -e "s#${repo}:${old_tag}@${old_digest}#${repo}:${tag}@${digest}#g" \
    -e "s#${repo}:${old_tag}\\b#${repo}:${tag}#g" "$file"
done
stale=()
[[ "$old_digest" == "$digest" ]] || stale+=(-e "$old_digest")
[[ "$old_tag" == "$tag" ]] || stale+=(-e "${repo}:${old_tag}")
if (( ${#stale[@]} )) && grep -nF "${stale[@]}" "${files[@]}"; then
  echo "old pin still present" >&2
  exit 1
fi
for file in "${files[@]}"; do
  grep -qF "${repo}:${tag}" "$file" || { echo "$file does not name the new pin" >&2; exit 1; }
done
echo "core pinned to ${repo}:${tag}@${digest} (was ${old_tag})"
if [[ -n "$world_checked" ]]; then
  echo "/etc/apk/world: no exact (=) version constraints"
else
  echo "WARNING: could not pull ${new_ref}; /etc/apk/world NOT checked. Before merging, run: ${world_cmd}" >&2
  echo "  and confirm no line contains '='." >&2
fi
