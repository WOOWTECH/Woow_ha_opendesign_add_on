#!/usr/bin/env bash
# shellcheck disable=SC2016 # Literal $ in single quotes is intended (JSON fixtures, launcher text).
#
# Out-of-the-box agent (0.2.20): rootfs/usr/local/libexec/ha-opendesign-agent-defaults.py is
# the PaaS open-design chart's files/agent-defaults.py, byte for byte (woow-paas-charts
# charts/open-design 0.5.10 = Woow_k3s_opendesign chart/files). Its behaviour cases are the
# chart's tests/test-agent-defaults.sh (the part that runs the script; the Helm render part
# does not apply here), with the add-on's layout: data /data/opendesign, home
# /data/opendesign/home, defaultAgent auto, model openrouter/openai/gpt-5-mini.
#   - fresh instance with only an OpenRouter key -> default agent opencode, onboarding done,
#     OpenCode's default model pinned in opencode.jsonc
#   - Anthropic key or a `claude login` -> claude; no key at all -> nothing changed
#   - an unusable "amr" / unsigned "claude" is replaced; the user's own pick is kept
#   - OpenRouter key cleared -> claude again; opencode.jsonc ownership rules
#   - broken JSON left alone, exit 0; key values never printed or stored
#
# Usage: bash tests/agent-defaults.test.sh   (python3 only)
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT/rootfs/usr/local/libexec/ha-opendesign-agent-defaults.py"
LAUNCHER="$ROOT/rootfs/usr/local/bin/ha-opendesign"
# sha256 of the PaaS chart's files/agent-defaults.py this copy must equal. Changing the
# script means changing it in the chart first, then copying it here with the new hash.
PAAS_SHA256=8f7c04812e32f0d7aad11828809703832e3414fa4b33a6cfd5212062835667a0
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
rc=0
ok() { echo "  ok   $1"; }
bad() { echo "  FAIL $1"; rc=1; }
t() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: got '$2', expected '$3'"; fi; }

command -v python3 >/dev/null || { echo "SKIP (agent-defaults): python3 required"; exit 0; }

MODEL=openrouter/openai/gpt-5-mini
KEY_OR="sk-or-v1-NEVER-PRINT-THIS-0123456789"
KEY_AN="sk-ant-NEVER-PRINT-THIS-0123456789"

echo "== the vendored script and the launcher's call"
t "script is the PaaS chart's agent-defaults.py" "$(sha256sum "$SCRIPT" | cut -d' ' -f1)" "$PAAS_SHA256"
t "state file name the launcher gates on" "$(grep -c '"\.woow-agent-defaults\.json"' "$SCRIPT")" 1
t "launcher gates on that state file" "$(grep -c -- '-e "\$DATA_DIR/\.woow-agent-defaults\.json"' "$LAUNCHER")" 1
for setting in 'OD_DATA_PATH="$DATA_DIR"' 'OD_HOME_PATH="$DATA_DIR/home"' 'OD_DEFAULT_AGENT=auto' "OD_OPENCODE_MODEL=$MODEL"; do
  t "launcher passes $setting" "$(grep -c -F -- "$setting" "$LAUNCHER")" 1
done

new_case() { D="$TMP/$1"; mkdir -p "$D/data" "$D/home"; }
run() { # run [VAR=value ...] — inside the current case
  env -i PATH="$PATH" OD_DATA_PATH="$D/data" OD_HOME_PATH="$D/home" OD_DEFAULT_AGENT=auto \
    OD_OPENCODE_MODEL="$MODEL" "$@" python3 -I "$SCRIPT" > "$D/out.log" 2>&1
  echo $?
}
agent() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("agentId"))' "$D/data/app-config.json" 2>/dev/null || echo "<none>"; }
onboard() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("onboardingCompleted"))' "$D/data/app-config.json"; }
ocmodel() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("model", "<none>"))' "$D/home/.config/opencode/opencode.jsonc" 2>/dev/null || echo "<nofile>"; }
setagent() { python3 -c 'import json,sys; p=sys.argv[1]; d=json.load(open(p)); d["agentId"]=sys.argv[2]; json.dump(d, open(p, "w"))' "$D/data/app-config.json" "$1"; }

echo "== fresh install, only an OpenRouter key"
new_case fresh-or
t "exit 0" "$(run OPENROUTER_API_KEY="$KEY_OR")" 0
t "default agent opencode" "$(agent)" opencode
t "onboarding marked done (no upstream cloud sign-up page)" "$(onboard)" True
t "OpenCode default model pinned" "$(ocmodel)" "$MODEL"
t "state file written (the launcher keeps running the script from now on)" "$(test -f "$D/data/.woow-agent-defaults.json" && echo yes)" yes
if grep -rq "NEVER-PRINT" "$D/out.log" "$D/data" "$D/home"; then bad "a key value leaked into output or files"; else ok "key values never printed or stored"; fi
cp "$D/home/.config/opencode/opencode.jsonc" "$TMP/managed.jsonc"
run OPENROUTER_API_KEY="$KEY_OR" >/dev/null
t "second start: nothing to do" "$(wc -l < "$D/out.log" | tr -d ' ')" 0
t "second start: file unchanged" "$(cmp -s "$TMP/managed.jsonc" "$D/home/.config/opencode/opencode.jsonc" && echo same)" same

echo "== the default follows the keys, the user's pick is kept"
run OPENROUTER_API_KEY="$KEY_OR" ANTHROPIC_API_KEY="$KEY_AN" >/dev/null
t "Anthropic key added later -> claude" "$(agent)" claude
setagent opencode
run OPENROUTER_API_KEY="$KEY_OR" ANTHROPIC_API_KEY="$KEY_AN" >/dev/null
t "user switched back to opencode -> kept" "$(agent)" opencode
setagent codex
run OPENROUTER_API_KEY="$KEY_OR" >/dev/null
t "user's other agent kept" "$(agent)" codex
setagent amr
run OPENROUTER_API_KEY="$KEY_OR" >/dev/null
t "amr (OpenDesign Cloud, not installed) replaced" "$(agent)" opencode

echo "== OpenRouter key cleared again -> upstream default back"
new_case clear-or
run OPENROUTER_API_KEY="$KEY_OR" >/dev/null
t "only an OpenRouter key -> opencode" "$(agent)" opencode
t "exit 0 with the key gone" "$(run)" 0
t "key cleared -> claude is back" "$(agent)" claude
t "key cleared -> managed model dropped" "$(ocmodel)" "<none>"
new_case clear-or-user
run OPENROUTER_API_KEY="$KEY_OR" >/dev/null
setagent codex
run >/dev/null
t "user's own pick survives the key removal" "$(agent)" codex

echo "== existing install: unsigned claude replaced, other data kept"
new_case upgrade
printf '%s' '{"agentId":"claude","designSystemId":"default","installationId":"abc"}' > "$D/data/app-config.json"
mkdir -p "$D/home/.config/opencode"
printf '%s\n' '{' '  "$schema": "https://opencode.ai/config.json"' '}' > "$D/home/.config/opencode/opencode.jsonc"
run OPENROUTER_API_KEY="$KEY_OR" >/dev/null
t "claude without key / login -> opencode" "$(agent)" opencode
t "other app-config keys kept" "$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d["installationId"], d["designSystemId"], d.get("onboardingCompleted"))' "$D/data/app-config.json")" "abc default None"
t "OpenCode's trivial opencode.jsonc taken over" "$(ocmodel)" "$MODEL"

echo "== claude when it can run, nothing without keys"
new_case login
mkdir -p "$D/home/.claude"; echo '{}' > "$D/home/.claude/.credentials.json"
run OPENROUTER_API_KEY="$KEY_OR" >/dev/null
t "claude login in the add-on home -> claude" "$(agent)" claude
new_case anthropic
run ANTHROPIC_API_KEY="$KEY_AN" >/dev/null
t "only an Anthropic key -> claude" "$(agent)" claude
t "no OpenRouter key -> no openrouter model pinned" "$(ocmodel)" "<none>"
new_case nokeys
run >/dev/null
t "no key, no login -> app-config untouched" "$(agent)" "<none>"

echo "== opencode.jsonc ownership"
new_case user-oc
mkdir -p "$D/home/.config/opencode"
printf '%s\n' '{' '  // my model' '  "$schema": "https://opencode.ai/config.json",' '  "model": "openrouter/x/y",' '}' > "$D/home/.config/opencode/opencode.jsonc"
cp "$D/home/.config/opencode/opencode.jsonc" "$TMP/user.jsonc"
run OPENROUTER_API_KEY="$KEY_OR" >/dev/null
t "user-edited opencode.jsonc untouched" "$(cmp -s "$TMP/user.jsonc" "$D/home/.config/opencode/opencode.jsonc" && echo same)" same
new_case other-file
mkdir -p "$D/home/.config/opencode"; echo '{"model":"openrouter/a/b"}' > "$D/home/.config/opencode/opencode.json"
run OPENROUTER_API_KEY="$KEY_OR" >/dev/null
t "model in opencode.json wins (managed file has none)" "$(ocmodel)" "<none>"

echo "== broken input"
new_case broken
echo '{not json' > "$D/data/app-config.json"
t "invalid app-config.json -> exit 0" "$(run OPENROUTER_API_KEY="$KEY_OR")" 0
t "invalid app-config.json left alone" "$(cat "$D/data/app-config.json")" '{not json'
new_case readonly
chmod 0555 "$D/data"
t "unwritable data dir -> still exit 0" "$(run OPENROUTER_API_KEY="$KEY_OR")" 0
chmod 0755 "$D/data"

if [ "$rc" -eq 0 ]; then echo "PASS (agent-defaults)"; else echo "FAIL (agent-defaults)"; fi
exit "$rc"
