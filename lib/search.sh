#!/usr/bin/env bash
# search.sh — ripgrep-powered search with frontmatter filters.
#
# Search is deliberately simple: rg does the heavy lifting over markdown
# bodies, and we post-filter on frontmatter keys. Agents can always
# `rg` the vault directly — this is a shortcut, not a replacement.

# shellcheck shell=bash

# mem_search <query>
#   Env filters (all optional, intersect):
#     MEM_TAG           — restrict to entries tagged <tag>
#     MEM_STATUS        — active|deprecated|expired (default: all except expired)
#     MEM_SCOPE         — shared|private|this-agent|all (default: all)
#     MEM_MIN_CONF      — minimum confidence (float 0..1)
#     MEM_LIMIT         — max hits to print (default: 20)
#
#   Output: one line per hit: "<relpath>  <title>  [tags]  conf=<n>"
mem_search() {
  mem_require_vault
  local query="$1"
  local v; v="$(mem_vault)"
  local limit="${MEM_LIMIT:-20}"
  local roots=()

  case "${MEM_SCOPE:-all}" in
    shared)     roots=("$v/shared") ;;
    private)    roots=("$v/agents") ;;
    this-agent) roots=("$(mem_agent_dir)") ;;
    all|*)      roots=("$v/shared" "$v/agents") ;;
  esac

  # Get candidate files via ripgrep. `-l` lists filenames only.
  #
  # FTS5: if .memory/index.db exists and index_enabled=1, run
  #   SELECT path FROM entries WHERE entries MATCH ? [AND filters...]
  # here and populate `files` from that. Fall through to rg if the query
  # returns zero rows or the DB is locked. See EXTENSION POINT at the top
  # of lib/vault.sh for the full roadmap.
  local files=()
  if [ -z "$query" ]; then
    # No query: list everything in scope.
    while IFS= read -r f; do files+=("$f"); done < <(
      find "${roots[@]}" -type f -name '*.md' 2>/dev/null
    )
  else
    # First pass: rg/grep finds files matching anywhere (fast, includes frontmatter hits).
    local candidates=()
    if mem_has_rg; then
      while IFS= read -r f; do candidates+=("$f"); done < <(
        rg -l --no-messages -S -- "$query" "${roots[@]}" 2>/dev/null
      )
    else
      while IFS= read -r f; do candidates+=("$f"); done < <(
        grep -rli --include='*.md' -- "$query" "${roots[@]}" 2>/dev/null
      )
    fi
    # Second pass: keep only files whose *body* matches. Without this,
    # queries like `auth` hit every entry because `author:` is in every
    # frontmatter block.
    local c
    for c in "${candidates[@]:-}"; do
      [ -n "$c" ] || continue
      awk -v q="$query" '
        BEGIN { delim = 0; in_body = 0; ql = tolower(q) }
        /^---[[:space:]]*$/ { delim++; if (delim == 2) in_body = 1; next }
        delim == 0 { in_body = 1 }
        in_body && index(tolower($0), ql) { found = 1; exit }
        END { exit !found }
      ' "$c" 2>/dev/null && files+=("$c")
    done
  fi

  local hits=0 f
  for f in "${files[@]}"; do
    [ -f "$f" ] || continue

    # Frontmatter filters.
    if [ -n "${MEM_TAG:-}" ]; then
      mem_fm_has_tag "$f" "$MEM_TAG" || continue
    fi

    local status; status="$(mem_fm_get "$f" status)"
    if [ -n "${MEM_STATUS:-}" ]; then
      [ "$status" = "$MEM_STATUS" ] || continue
    else
      # Default: hide expired from the top-line search but keep deprecated.
      [ "$status" != "expired" ] || continue
    fi

    if [ -n "${MEM_MIN_CONF:-}" ]; then
      local c; c="$(mem_fm_get "$f" confidence)"
      [ -n "$c" ] || c=0
      awk -v a="$c" -v b="$MEM_MIN_CONF" 'BEGIN{ exit !(a+0 >= b+0) }' || continue
    fi

    local title; title="$(mem_fm_get "$f" title)"
    local tags;  tags="$(mem_fm_get "$f" tags)"
    local conf;  conf="$(mem_fm_get "$f" confidence)"
    [ -n "$title" ] || title="(untitled)"
    [ -n "$tags" ]  || tags="[]"
    [ -n "$conf" ]  || conf="-"

    printf '%s\t%s\t%s\tconf=%s\tstatus=%s\n' \
      "${f#$v/}" "$title" "$tags" "$conf" "${status:--}"

    hits=$((hits+1))
    [ "$hits" -ge "$limit" ] && break
  done

  [ "$hits" -gt 0 ] || return 1
  return 0
}

# mem_list — list all entries in scope (no query).
mem_list() { MEM_LIMIT="${MEM_LIMIT:-200}" mem_search ""; }

# mem_recall <ref>
#   Cat an entry by id or path.
mem_recall() {
  local path; path="$(mem_resolve "$1")" || mem_die "not found: $1"
  cat "$path"
}

# mem_read <scope>
#   One-shot agent briefing. Concatenates the canonical top-level docs
#   plus recent active LESSONS so an agent can boot with:
#     memory read shared
#   ...and immediately know what this project is. Designed to fit in a
#   single context window — caps at MEM_READ_LESSONS (default 8) recent
#   shared lessons plus MEM_READ_PRIVATE (default 5) private notes.
mem_read() {
  mem_require_vault
  local scope="${1:-shared}"
  local v; v="$(mem_vault)"
  local lessons="${MEM_READ_LESSONS:-8}"
  local private="${MEM_READ_PRIVATE:-5}"

  _emit_file() {
    local f="$1" label="$2"
    [ -f "$f" ] || return 0
    printf '\n===== %s :: %s =====\n\n' "$label" "${f#$v/}"
    cat "$f"
  }

  if [ "$scope" = "shared" ] || [ "$scope" = "all" ]; then
    _emit_file "$v/shared/ARCHITECTURE.md" shared
    _emit_file "$v/shared/DECISIONS.md" shared

    # Top-N shared LESSONS by mtime, excluding deprecated/expired.
    local f status
    local -a hits=()
    while IFS= read -r f; do
      status="$(mem_fm_get "$f" status)"
      case "$status" in deprecated|expired) continue ;; esac
      hits+=("$f")
      [ "${#hits[@]}" -ge "$lessons" ] && break
    done < <(find "$v/shared" -type f -name '*.md' \
      ! -name ARCHITECTURE.md ! -name DECISIONS.md \
      -printf '%T@\t%p\n' 2>/dev/null | sort -rn | cut -f2-)
    local h
    for h in "${hits[@]:-}"; do [ -n "$h" ] && _emit_file "$h" lesson; done
  fi

  if [ "$scope" = "this-agent" ] || [ "$scope" = "all" ]; then
    local adir; adir="$(mem_agent_dir)"
    local f n=0
    while IFS= read -r f; do
      _emit_file "$f" private
      n=$((n+1))
      [ "$n" -ge "$private" ] && break
    done < <(find "$adir" -type f -name '*.md' \
      -printf '%T@\t%p\n' 2>/dev/null | sort -rn | cut -f2-)
  fi
}

# mem_recent
#   List entries touched within a sliding window. Driven by file mtime,
#   which is updated by every atomic rename — so an entry that was just
#   re-verified surfaces here even if its timestamp is old.
#   Env: MEM_HOURS (default 24), MEM_SCOPE (shared|private|this-agent|all).
mem_recent() {
  mem_require_vault
  local v; v="$(mem_vault)"
  local hours="${MEM_HOURS:-24}"
  local roots=()
  case "${MEM_SCOPE:-all}" in
    shared)     roots=("$v/shared") ;;
    private)    roots=("$v/agents") ;;
    this-agent) roots=("$(mem_agent_dir)") ;;
    all|*)      roots=("$v/shared" "$v/agents") ;;
  esac

  local minutes=$((hours * 60))
  local hits=0 f title tags conf status mtime age_h
  while IFS= read -r f; do
    title="$(mem_fm_get "$f" title)"
    tags="$(mem_fm_get "$f" tags)"
    conf="$(mem_fm_get "$f" confidence)"
    status="$(mem_fm_get "$f" status)"
    mtime="$(stat -c '%Y' "$f" 2>/dev/null || echo 0)"
    age_h=$(( ( $(date -u +%s) - mtime ) / 3600 ))
    printf '%s\t%s\t%s\t%dh ago\tconf=%s\tstatus=%s\n' \
      "${f#$v/}" "${title:-(untitled)}" "${tags:-[]}" \
      "$age_h" "${conf:--}" "${status:--}"
    hits=$((hits+1))
  done < <(find "${roots[@]}" -type f -name '*.md' -mmin "-$minutes" \
    -printf '%T@\t%p\n' 2>/dev/null | sort -rn | cut -f2-)

  [ "$hits" -gt 0 ] || return 1
}

# mem_doctor — check that every dependency and environment bit is healthy.
#
# Prints a table of checks. Returns 0 if only warnings or all-OK, 1 if any
# required check fails. Safe to run before `memory init` — the vault
# section degrades gracefully when the vault doesn't exist yet.
#
# Convention matches `brew doctor` / `flutter doctor`: OK / WARN / FAIL.
mem_doctor() {
  local _doc_fail=0 _doc_warn=0
  local _ok=$'\033[32mOK  \033[0m' _wa=$'\033[33mWARN\033[0m' _fa=$'\033[31mFAIL\033[0m'

  _doc_row() {
    local status="$1" name="$2" detail="${3:-}"
    local badge
    case "$status" in
      OK)   badge="$_ok" ;;
      WARN) badge="$_wa"; _doc_warn=$((_doc_warn+1)) ;;
      FAIL) badge="$_fa"; _doc_fail=$((_doc_fail+1)) ;;
    esac
    printf '  %s  %-18s %s\n' "$badge" "$name" "$detail"
  }

  _doc_require() {
    local bin="$1"
    if command -v "$bin" >/dev/null 2>&1; then
      _doc_row OK "$bin" "$(command -v "$bin")"
    else
      _doc_row FAIL "$bin" "not found on PATH (required)"
    fi
  }

  printf 'required\n'
  # bash 4+ — we use arrays and ${var:offset:length}.
  if [ "${BASH_VERSINFO[0]:-0}" -ge 4 ]; then
    _doc_row OK "bash >=4" "$BASH_VERSION"
  else
    _doc_row FAIL "bash >=4" "found $BASH_VERSION; macOS ships 3.2 — brew install bash"
  fi
  local b
  for b in awk mv find stat date sort tr cut paste cksum head grep; do
    _doc_require "$b"
  done

  printf '\noptional\n'
  if command -v flock >/dev/null 2>&1; then
    _doc_row OK flock "multi-writer safety on shared entries"
  else
    _doc_row WARN flock "install util-linux; writes to distinct entries still safe"
  fi
  if command -v rg >/dev/null 2>&1; then
    _doc_row OK rg "fast search"
  else
    _doc_row WARN rg "falling back to grep; install ripgrep for speed"
  fi
  if command -v uuidgen >/dev/null 2>&1; then
    _doc_row OK uuidgen ""
  elif [ -r /proc/sys/kernel/random/uuid ]; then
    _doc_row WARN uuidgen "using /proc/.../uuid fallback (fine on Linux)"
  else
    _doc_row FAIL uuidgen "no uuidgen AND no /proc/sys/kernel/random/uuid"
  fi

  printf '\nenvironment\n'
  if [ -n "${MEMORY_VAULT:-}" ]; then
    _doc_row OK MEMORY_VAULT "$MEMORY_VAULT"
  else
    _doc_row WARN MEMORY_VAULT "unset; defaulting to $HOME/.memory-vault"
  fi
  if [ -n "${MEMORY_AGENT_ID:-}" ]; then
    _doc_row OK MEMORY_AGENT_ID "$MEMORY_AGENT_ID"
  else
    _doc_row WARN MEMORY_AGENT_ID "unset; sandbox harnesses should set this explicitly"
  fi

  printf '\nvault\n'
  local v; v="$(mem_vault)"
  if [ ! -d "$v" ]; then
    _doc_row WARN "vault exists" "$v does not exist — run 'memory init'"
  else
    _doc_row OK "vault exists" "$v"
    if [ -d "$v/.memory" ]; then
      _doc_row OK "initialized" ""
    else
      _doc_row WARN "initialized" "missing .memory/ — run 'memory init'"
    fi
    if [ -w "$v" ]; then
      _doc_row OK "writable" ""
    else
      _doc_row FAIL "writable" "$v is not writable by this user"
    fi
    # Atomic write smoke test — confirms tmp+mv on this filesystem.
    local tf="$v/.memory/.doctor.$$"
    mkdir -p "$v/.memory" 2>/dev/null || true
    if echo ok > "${tf}.tmp" 2>/dev/null && mv "${tf}.tmp" "$tf" 2>/dev/null; then
      _doc_row OK "atomic write" "tmp+mv works"
      rm -f "$tf"
    else
      _doc_row FAIL "atomic write" "cannot tmp+mv in .memory/ — check mount/permissions"
    fi
    # flock smoke test — hits the actual locking code path. Catches NFS
    # exports without NLM, which is the classic cause of silent corruption.
    if command -v flock >/dev/null 2>&1; then
      local lf="$v/.memory/locks/.doctor.$$"
      mkdir -p "$(dirname "$lf")" 2>/dev/null || true
      if ( : > "$lf"; exec 9>"$lf"; flock -w 2 -x 9 ) 2>/dev/null; then
        _doc_row OK "flock acquires" ""
        rm -f "$lf"
      else
        _doc_row FAIL "flock acquires" "locking unavailable — NFS without NLM? check lockd/rpcbind"
      fi
    fi
  fi

  printf '\n'
  if [ "$_doc_fail" -gt 0 ]; then
    mem_log_err "doctor: $_doc_fail fail, $_doc_warn warn"
    return 1
  elif [ "$_doc_warn" -gt 0 ]; then
    mem_log_warn "doctor: $_doc_warn warn"
    return 0
  else
    mem_log_ok "doctor: all checks passed"
    return 0
  fi
}

# mem_status — human-readable vault stats.
#
# Intentionally information-dense. Agents call this to decide whether a
# dream pass is due (many low-confidence entries), and humans call it to
# answer "what's actually in here?" at a glance.
mem_status() {
  mem_require_vault
  local v; v="$(mem_vault)"

  # Walk everything once, tally in awk — avoids re-reading each file.
  local tallies; tallies="$(find "$v/shared" "$v/agents" \
    -type f -name '*.md' -printf '%p\n' 2>/dev/null | while IFS= read -r f; do
      local status conf author low=0
      status="$(mem_fm_get "$f" status)"
      conf="$(mem_fm_get "$f" confidence)"
      author="$(mem_fm_get "$f" author)"
      [ -n "$conf" ] && awk -v c="$conf" 'BEGIN{exit !(c+0 < 0.5)}' && low=1
      printf '%s\t%s\t%s\t%d\n' \
        "${f#$v/}" "${status:-active}" "${conf:-0}" "$low"
    done)"

  local n_shared n_private n_total n_deprecated n_expired n_low
  n_shared=$(printf '%s\n' "$tallies"   | awk -F'\t' 'NF && $1 ~ /^shared\// {n++} END{print n+0}')
  n_private=$(printf '%s\n' "$tallies"  | awk -F'\t' 'NF && $1 ~ /^agents\// {n++} END{print n+0}')
  n_total=$((n_shared + n_private))
  n_deprecated=$(printf '%s\n' "$tallies" | awk -F'\t' '$2=="deprecated"{n++} END{print n+0}')
  n_expired=$(printf '%s\n' "$tallies"    | awk -F'\t' '$2=="expired"{n++}    END{print n+0}')
  n_low=$(printf '%s\n' "$tallies"        | awk -F'\t' '$4=="1" && $2=="active"{n++} END{print n+0}')

  local avg_conf
  avg_conf=$(printf '%s\n' "$tallies" | awk -F'\t' '
    $2=="active" && $3+0>0 { s+=$3; n++ }
    END { if (n>0) printf "%.2f", s/n; else printf "-" }')

  printf 'vault         %s\n' "$v"
  printf 'agent-id      %s\n' "$(mem_agent_id)"
  printf 'entries       %d  (shared=%d, private=%d)\n' "$n_total" "$n_shared" "$n_private"
  printf 'active avg    conf=%s\n' "$avg_conf"
  printf 'drift         deprecated=%d  expired=%d  low-conf(<0.5)=%d\n' \
    "$n_deprecated" "$n_expired" "$n_low"
  printf 'flock         %s\n' "$(mem_has_flock && echo yes || echo no)"
  printf 'ripgrep       %s\n' "$(mem_has_rg && echo yes || echo no)"

  # Per-agent breakdown (only if there is more than one agent).
  local agents_count
  agents_count=$(find "$v/agents" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l | tr -d ' ')
  if [ "$agents_count" -gt 0 ]; then
    printf '\nper-agent:\n'
    local adir aid n
    while IFS= read -r adir; do
      aid="$(basename "$adir")"
      n=$(find "$adir" -type f -name '*.md' 2>/dev/null | wc -l | tr -d ' ')
      printf '  %-40s %d\n' "$aid" "$n"
    done < <(find "$v/agents" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | sort)
  fi
}
