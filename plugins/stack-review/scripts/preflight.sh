#!/usr/bin/env bash
# Check what /stack-review:review-stack can run on this machine, one PASS/FAIL line per check.
#
# Exits 0 when at least one of the two reviews can run, 1 when neither can.
#
# Usage: preflight.sh [--pr <number|url>] [--skip-codex-call]
#   --pr               also dry-run REST stack discovery from that pull request
#   --skip-codex-call  do not spend a Codex request on the authentication check

set -uo pipefail

pr=""
codex_call=1
while [ $# -gt 0 ]; do
  case "$1" in
    --pr) pr="${2:-}"; shift 2 ;;
    --skip-codex-call) codex_call=0; shift ;;
    -h|--help) sed -n '2,8p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "preflight.sh: unknown argument '$1'" >&2; exit 2 ;;
  esac
done

here=$(cd "$(dirname "$0")" && pwd)
stack_ok=1
codex_ok=1

report() { printf '%-4s  %-28s %s\n' "$1" "$2" "${3:-}"; }
first_line() { head -n 1 | cut -c1-120; }

for bin in git jq gh; do
  if command -v "$bin" >/dev/null 2>&1; then report PASS "$bin"; else report FAIL "$bin" "not installed"; stack_ok=0; fi
done

if git rev-parse --show-toplevel >/dev/null 2>&1; then report PASS "git repository"
else report FAIL "git repository" "not inside one"; stack_ok=0; codex_ok=0; fi

if out=$(gh api "repos/{owner}/{repo}" --jq .full_name 2>&1); then report PASS "GitHub REST (gh api)" "$out"
else report FAIL "GitHub REST (gh api)" "$(echo "$out" | first_line)"; stack_ok=0; fi

if gh stack view --json >/dev/null 2>&1; then report PASS "gh stack view" "local stack found"
else report INFO "gh stack view" "unavailable; the stack is found over REST instead"; fi

if [ -n "$pr" ]; then
  tmp=$(mktemp -d)
  if out=$("$here/stack-layers.sh" --source rest --from-pr "$pr" --out "$tmp" 2>&1); then
    report PASS "REST stack discovery" "$(echo "$out" | first_line)"
  else
    report FAIL "REST stack discovery" "$(echo "$out" | first_line)"; stack_ok=0
  fi
  rm -rf "$tmp"
fi

if out=$(codex --version 2>&1); then report PASS "codex CLI" "$out"
else report FAIL "codex CLI" "not installed (npm install -g @openai/codex)"; codex_ok=0; fi

if [ "$codex_ok" -eq 1 ] && [ "$codex_call" -eq 1 ]; then
  if out=$(env -u OPENAI_API_KEY codex exec --skip-git-repo-check "Reply with the single word OK" 2>&1 </dev/null); then
    report PASS "codex auth, no key in env"
  elif out2=$(OPENAI_API_KEY=${OPENAI_API_KEY:-placeholder-key-injected-by-proxy} \
      codex exec --skip-git-repo-check "Reply with the single word OK" 2>&1 </dev/null); then
    report PASS "codex auth, key in env" "fails without OPENAI_API_KEY set; set one in the environment"
  else
    report FAIL "codex auth" "$(echo "$out2" | grep -iE 'error|unauthor|401|403' | first_line)"; codex_ok=0
  fi
fi

echo
[ "$stack_ok" -eq 1 ] && echo "stack-review: can run" || echo "stack-review: CANNOT run"
[ "$codex_ok" -eq 1 ] && echo "codex review: can run" || echo "codex review: CANNOT run"
[ "$stack_ok" -eq 1 ] || [ "$codex_ok" -eq 1 ]
