#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HOOK="$ROOT/plugins/core/hooks/delivery-coord-gate.sh"
TMPDIR_TEST=$(mktemp -d)
trap 'rm -rf "$TMPDIR_TEST"' EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

run_hook() {
  local expected="$1"
  local label="$2"
  local agterm="$3"
  local ttl="$4"
  local payload="$5"
  local stderr_file="$TMPDIR_TEST/stderr.txt"
  local rc=0
  if [ "$agterm" = "on" ]; then
    TMPDIR="$TMPDIR_TEST" AGTERM_ENABLED=1 AGTERM_SOCKET="" DEVKIT_DELIVERY_GATE_TTL="$ttl" \
      sh "$HOOK" <<< "$payload" >/dev/null 2>"$stderr_file" || rc=$?
  else
    TMPDIR="$TMPDIR_TEST" env -u AGTERM_ENABLED -u AGTERM_SOCKET DEVKIT_DELIVERY_GATE_TTL="$ttl" \
      sh "$HOOK" <<< "$payload" >/dev/null 2>"$stderr_file" || rc=$?
  fi
  if [ "$rc" -ne "$expected" ]; then
    fail "$label: expected exit $expected, got $rc (stderr: $(cat "$stderr_file"))"
  fi
}

make_payload() {
  local sid="$1"
  local tool="$2"
  local key="$3"
  local cmd="$4"
  jq -n --arg sid "$sid" --arg tool "$tool" --arg key "$key" --arg cmd "$cmd" \
    '{session_id: $sid, tool_name: $tool, tool_input: {($key): $cmd}}'
}

# 1. Fail-open outside agterm.
run_hook 0 "outside agterm allows git push" off 300 \
  "$(make_payload s1 Bash command 'git push origin master')"
run_hook 0 "outside agterm allows gh workflow run" off 300 \
  "$(make_payload s1 Bash command 'gh workflow run deploy-prod.yml')"

# 2. Inside agterm without discovery: deny delivery actions across tool shapes.
run_hook 2 "blocks bare git push" on 300 \
  "$(make_payload s2 Bash command 'git push origin HEAD:master')"
run_hook 2 "blocks git -C push" on 300 \
  "$(make_payload s2 run_command CommandLine 'git -C /repo push origin master')"
run_hook 2 "blocks gh workflow run" on 300 \
  "$(make_payload s2 run_terminal_command command 'gh workflow run deploy-prod.yml --ref master')"
run_hook 2 "blocks gh run rerun" on 300 \
  "$(make_payload s2 exec_command cmd 'gh run rerun 48068127728 --failed')"
run_hook 2 "blocks nested bash -c git push" on 300 \
  "$(make_payload s2 Bash command 'bash -c "git push origin master"')"
run_hook 2 "blocks chained peers.py && git push in same call" on 300 \
  "$(make_payload s2 Bash command 'python3 /x/peers.py --repo /repo && git push origin master')"

# 3. Non-delivery commands, dry-runs, local paths, and quoted mentions are allowed.
run_hook 0 "allows git status" on 300 \
  "$(make_payload s3 Bash command 'git status -sb')"
run_hook 0 "allows git push --dry-run" on 300 \
  "$(make_payload s3 Bash command 'git push --dry-run origin master')"
run_hook 0 "allows git push to local path" on 300 \
  "$(make_payload s3 Bash command 'git push /tmp/bare.git HEAD')"
run_hook 0 "allows git push to file url" on 300 \
  "$(make_payload s3 Bash command 'git push file:///tmp/bare.git HEAD')"
run_hook 0 "allows quoted git push in commit msg" on 300 \
  "$(make_payload s3 Bash command 'git commit -m "fix git push gate"')"
run_hook 0 "allows heredoc mentioning gh workflow run" on 300 \
  "$(make_payload s3 Bash command $'cat <<EOF\ngh workflow run deploy-prod.yml\nEOF')"

# 4. Followup commands alone cannot bypass initial peers.py --repo discovery.
run_hook 0 "agtermctl session text allowed" on 300 \
  "$(make_payload s4 Bash command 'agtermctl session text --window W --target S --pane-id P --lines 40')"
run_hook 2 "agtermctl session text alone does not unlock push" on 300 \
  "$(make_payload s4 Bash command 'git push origin master')"

# 5. peers.py --repo unlocks delivery actions within TTL.
run_hook 0 "peers.py discovery succeeds" on 300 \
  "$(make_payload s5 Bash command 'python3 /path/plugins/core/skills/git/scripts/peers.py --repo /repo')"
run_hook 0 "git push allowed after discovery" on 300 \
  "$(make_payload s5 Bash command 'git push origin HEAD:master')"
run_hook 0 "gh workflow run allowed after discovery" on 300 \
  "$(make_payload s5 Bash command 'gh workflow run deploy-prod.yml')"
run_hook 0 "gh run rerun allowed after discovery" on 300 \
  "$(make_payload s5 Bash command 'gh run rerun 48068127728 --failed')"

# 6. Stale marker (older than TTL) blocks again until fresh discovery.
printf '1000\n' > "$TMPDIR_TEST/devkit-delivery-peers-s5"
run_hook 2 "stale marker blocks push after build wait" on 300 \
  "$(make_payload s5 Bash command 'git push origin master')"
run_hook 0 "followup does not resurrect expired marker" on 300 \
  "$(make_payload s5 Bash command 'python3 /x/peer-chat.py --coordination --to grok')"
run_hook 2 "still blocked until fresh peers.py" on 300 \
  "$(make_payload s5 Bash command 'gh run rerun 48068127728 --failed')"

# 7. Fresh marker is refreshed by peer-chat.py --coordination.
run_hook 0 "fresh discovery" on 300 \
  "$(make_payload s6 Bash command 'python3 /x/peers.py --repo=/repo')"
now_minus_200=$(( $(date +%s) - 200 ))
printf '%s\n' "$now_minus_200" > "$TMPDIR_TEST/devkit-delivery-peers-s6"
run_hook 0 "peer-chat --coordination refreshes fresh marker" on 300 \
  "$(make_payload s6 Bash command 'python3 /x/peer-chat.py --coordination --to grok')"
run_hook 0 "push allowed under tighter TTL after refresh" on 30 \
  "$(make_payload s6 Bash command 'git push origin master')"

echo "delivery-coord-gate: all checks passed"
