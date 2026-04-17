#!/usr/bin/env bash
# tests/test.sh — plain-bash test suite. No bats, no deps.
#
# Sets up an isolated vault under .tmp-vault, exercises each subcommand,
# and includes a concurrency stress test that fires parallel writers.

set -euo pipefail

HERE="$( cd -P "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
ROOT="$( cd -P "$HERE/.." && pwd )"
CLI="$ROOT/memory"

export MEMORY_VAULT="$ROOT/.tmp-vault"
export MEMORY_AGENT_ID="test-agent-alpha"

# Colors
RED=$'\033[31m'; GREEN=$'\033[32m'; RESET=$'\033[0m'

pass=0; fail=0; current=""
assert() {
  local msg="$1"; shift
  current="$msg"
  if "$@"; then
    printf '  %sok%s   %s\n' "$GREEN" "$RESET" "$msg"
    pass=$((pass+1))
  else
    printf '  %sFAIL%s %s\n' "$RED" "$RESET" "$msg"
    fail=$((fail+1))
  fi
}

section() { printf '\n== %s ==\n' "$1"; }

cleanup() { rm -rf "$MEMORY_VAULT"; }
trap cleanup EXIT
cleanup

section "init"
assert "init creates vault layout" bash -c '
  "$0" init >/dev/null
  [ -d "$MEMORY_VAULT/shared/LESSONS" ] \
    && [ -d "$MEMORY_VAULT/agents" ] \
    && [ -d "$MEMORY_VAULT/.memory/locks" ]
' "$CLI"

assert "init is idempotent" bash -c '"$0" init >/dev/null && "$0" init >/dev/null' "$CLI"

section "write"
assert "write creates a private entry" bash -c '
  path="$("$0" write "Trying to repro bug 42" --tags debug,scratch)"
  [ -n "$path" ] && [ -f "$MEMORY_VAULT/$path" ]
' "$CLI"

assert "write creates a shared decision" bash -c '
  path="$("$0" write "Chose PostgreSQL for JSONB support" \
    --tags decision,db --scope shared --confidence 0.9 --ttl 180)"
  [ -n "$path" ] && [ -f "$MEMORY_VAULT/$path" ]
  grep -q "^confidence: 0.9" "$MEMORY_VAULT/$path"
  grep -q "^scope: shared" "$MEMORY_VAULT/$path"
  # YAML-strict: timestamps are double-quoted strings.
  grep -qE "^timestamp: \"[0-9]{4}-[0-9]{2}-[0-9]{2}T" "$MEMORY_VAULT/$path"
' "$CLI"

assert "write --path honors explicit location" bash -c '
  path="$("$0" write "Auth uses JWT 1h" --scope shared --path shared/LESSONS/auth.md)"
  [ "$path" = "shared/LESSONS/auth.md" ]
  [ -f "$MEMORY_VAULT/$path" ]
' "$CLI"

assert "write - reads from stdin" bash -c '
  path="$(echo "Piped content body" | "$0" write - --tags piped)"
  grep -q "Piped content body" "$MEMORY_VAULT/$path"
' "$CLI"

section "recall / search / list"
assert "recall by path" bash -c '
  "$0" recall shared/LESSONS/auth.md | grep -q "Auth uses JWT"
' "$CLI"

assert "search hits body" bash -c '"$0" search postgres | grep -qi postgres' "$CLI"

assert "search --tag filters" bash -c '
  out=$("$0" search "" --tag decision)
  echo "$out" | grep -q postgres
  ! echo "$out" | grep -q "bug 42"
' "$CLI"

assert "search ignores frontmatter field names" bash -c '
  # `auth` is a substring of `author:` which appears in every frontmatter.
  # Search must only match the body, not spurious field-name hits.
  out=$("$0" search auth)
  # No body contains "auth" in the postgres or bug-42 entries.
  ! echo "$out" | grep -q postgres
  ! echo "$out" | grep -q "bug 42"
' "$CLI"

assert "search --min-conf filters" bash -c '
  out=$("$0" search "" --min-conf 0.85)
  echo "$out" | grep -q postgres
' "$CLI"

assert "list returns entries" bash -c '"$0" list | wc -l | awk "{exit !(\$1>=3)}"' "$CLI"

section "update / deprecate"
assert "update changes frontmatter" bash -c '
  "$0" update shared/LESSONS/auth.md confidence 0.95 >/dev/null
  grep -q "^confidence: 0.95" "$MEMORY_VAULT/shared/LESSONS/auth.md"
' "$CLI"

assert "update by id resolves" bash -c '
  id=$(awk "/^id: /{print \$2; exit}" "$MEMORY_VAULT/shared/LESSONS/auth.md")
  "$0" update "$id" status reviewed >/dev/null
  grep -q "^status: reviewed" "$MEMORY_VAULT/shared/LESSONS/auth.md"
' "$CLI"

assert "deprecate marks entry" bash -c '
  # Write replacement, then deprecate original with link.
  new_path=$("$0" write "Auth uses JWT 4h + refresh token" \
    --tags auth,decision --scope shared --confidence 0.95)
  "$0" deprecate shared/LESSONS/auth.md "$new_path" >/dev/null
  grep -q "^status: deprecated" "$MEMORY_VAULT/shared/LESSONS/auth.md"
  grep -q "^superseded_by: " "$MEMORY_VAULT/shared/LESSONS/auth.md"
' "$CLI"

section "read / recent"
assert "read shared includes ARCHITECTURE and DECISIONS" bash -c '
  out=$("$0" read shared)
  echo "$out" | grep -q "ARCHITECTURE.md"
  echo "$out" | grep -q "DECISIONS.md"
' "$CLI"

assert "recent returns recently-written entries" bash -c '
  "$0" recent --hours 1 | grep -q "Auth uses JWT"
' "$CLI"

assert "recent --scope this-agent scopes correctly" bash -c '
  out=$("$0" recent --hours 1 --scope this-agent)
  # Our agent is test-agent-alpha; any result must be under its directory.
  ! echo "$out" | grep -vE "^agents/test-agent-alpha/" | grep -q .
' "$CLI"

section "dream"
assert "dream scan emits table" bash -c '"$0" dream scan | wc -l | awk "{exit !(\$1>=3)}"' "$CLI"
assert "dream apply dry-run runs" bash -c '"$0" dream apply >/dev/null' "$CLI"
assert "dream prompt emits text" bash -c '"$0" dream prompt | grep -q "Dreaming task"' "$CLI"

section "status"
assert "status reports entries" bash -c '"$0" status | grep -q "^entries"' "$CLI"

section "doctor"
assert "doctor reports required deps" bash -c '
  out=$("$0" doctor 2>&1)
  echo "$out" | grep -q "required"
  echo "$out" | grep -q "bash >=4"
  echo "$out" | grep -q "atomic write"
' "$CLI"
assert "doctor exits 0 on a healthy vault" bash -c '"$0" doctor >/dev/null 2>&1' "$CLI"

section "concurrency"
# Fire N parallel writers against the vault. With flock + atomic rename,
# every write must land as a valid file with a readable frontmatter id.
assert "concurrent writes all commit cleanly" bash -c '
  N=12
  pids=()
  # Each concurrent writer gets its own agent-id so each writes to its own
  # agents/<id>/notes/ tree. We then assert exactly N new entries landed.
  marker="concurrent-$RANDOM"
  for i in $(seq 1 $N); do
    ( MEMORY_AGENT_ID="agent-$marker-$i" "$0" write "$marker entry $i body" \
        --tags concurrent >/dev/null ) &
    pids+=($!)
  done
  for p in "${pids[@]}"; do wait "$p"; done
  count=$(find "$MEMORY_VAULT/agents" -type f -name "*.md" -path "*agent-$marker-*" | wc -l)
  [ "$count" -eq "$N" ]
  # Each file must have a frontmatter id line.
  bad=0
  while IFS= read -r f; do
    head -n 12 "$f" | grep -q "^id: " || bad=$((bad+1))
  done < <(find "$MEMORY_VAULT/agents" -type f -name "*.md" -path "*agent-$marker-*")
  [ "$bad" -eq 0 ]
' "$CLI"

# Per-entry serialization: N writers updating the SAME file must not
# interleave. End state: the file exists, has well-formed frontmatter,
# and its `confidence` equals ONE of the values we wrote (not corrupted).
assert "concurrent updates serialize per-entry" bash -c '
  target=shared/LESSONS/contention.md
  "$0" write "contention test body" --scope shared --path "$target" \
    --tags stress --confidence 0.5 >/dev/null
  for i in $(seq 1 20); do
    ( "$0" update "$target" confidence "0.$((RANDOM % 9 + 1))" >/dev/null ) &
  done
  wait
  # Well-formed frontmatter: exactly two --- lines at the top.
  fm_delims=$(awk "/^---/{c++} END{print c}" "$MEMORY_VAULT/$target")
  [ "$fm_delims" -eq 2 ]
  grep -qE "^confidence: 0\.[1-9]" "$MEMORY_VAULT/$target"
' "$CLI"

section "results"
printf '%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
