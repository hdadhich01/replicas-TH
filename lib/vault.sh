#!/usr/bin/env bash
# vault.sh — vault lifecycle and durable writes.
#
# Concurrency model:
#   - Each entry is its own markdown file. Writes go to `<file>.tmp.<pid>`
#     and are renamed into place with mv(1). rename(2) is atomic on POSIX,
#     so readers never see a half-written file.
#   - A coarse vault-wide advisory lock (flock on .memory/locks/vault) is
#     taken for writes that touch metadata or shared indices.
#   - Per-path locks (flock on .memory/locks/<hash>) guard edits to a
#     single existing entry. This is the read-modify-write path used by
#     `update`, `deprecate`, and dreaming.
#   - Agents in different VMs mounting the same vault (NFS/EFS, Docker
#     bind mount) coordinate through these locks. If flock is missing
#     (e.g. macOS without util-linux) writes still succeed via atomic
#     rename — only concurrent mutations of the SAME entry race.
#
# ---------------------------------------------------------------------------
# EXTENSION POINT: optional SQLite FTS5 index (deferred from v1)
# ---------------------------------------------------------------------------
# Why deferred: rg over the vault is fast enough below ~50k entries, and a
# second source-of-truth carries its own drift cost. We keep markdown as
# canonical; the index would be a derived cache, rebuildable from scratch.
#
# If we ever add it, the hooks go here:
#
#   1. mem_vault_init:
#        - create .memory/index.db with `PRAGMA journal_mode=WAL;`
#          and a single FTS5 virtual table:
#            CREATE VIRTUAL TABLE entries USING fts5(
#              path UNINDEXED, id UNINDEXED, title, body,
#              tags UNINDEXED, status UNINDEXED, confidence UNINDEXED,
#              timestamp UNINDEXED, last_verified UNINDEXED
#            );
#        - add an `index_enabled=1` key to .memory/config so installs can
#          opt in without changing code.
#
#   2. mem_write (after the atomic mv, still inside the per-entry lock):
#        - INSERT OR REPLACE a row keyed on id. WAL mode means readers
#          never block writers; other agents' searches stay responsive.
#
#   3. mem_update / mem_deprecate (inside the per-entry lock):
#        - UPDATE the frontmatter columns on the matching id.
#
#   4. mem_search (in lib/search.sh):
#        - if .memory/index.db exists and index_enabled=1, run
#            SELECT path FROM entries WHERE entries MATCH ? AND <filters>
#          and fall through to rg if the query returns zero rows or the
#          DB is locked.
#
#   5. New subcommand `memory reindex`:
#        - walks the vault, rebuilds the index from markdown. Mandatory
#          recovery path; makes the index safely throwaway.
#
# Invariants to preserve:
#   - Markdown files remain the single source of truth. A fresh clone with
#     no index must still work.
#   - Every index mutation lives inside the same per-entry flock the
#     markdown write already holds — no new locking primitives.
#   - `memory dream` can detect index/markdown divergence and rebuild.
# ---------------------------------------------------------------------------

# shellcheck shell=bash

# mem_vault_init — create the canonical layout inside $(mem_vault).
mem_vault_init() {
  local v; v="$(mem_vault)"
  mkdir -p \
    "$v/shared/LESSONS" \
    "$v/agents" \
    "$v/.memory/locks"

  # Seed the two canonical top-level docs if absent. These are the first
  # files an agent reads: "what is this project" and "what has been decided".
  if [ ! -f "$v/shared/ARCHITECTURE.md" ]; then
    {
      mem_fm_emit \
        title="Architecture Overview" \
        timestamp="\"$(mem_now)\"" \
        status=active \
        scope=shared \
        tags="[architecture]"
      printf '\n# Architecture\n\nHigh-level map of this project. Edit freely.\n'
    } > "$v/shared/ARCHITECTURE.md"
  fi

  if [ ! -f "$v/shared/DECISIONS.md" ]; then
    {
      mem_fm_emit \
        title="Decisions Log" \
        timestamp="\"$(mem_now)\"" \
        status=active \
        scope=shared \
        tags="[decision]"
      printf '\n# Decisions\n\nAppend-only log of decisions and why they were made.\n'
    } > "$v/shared/DECISIONS.md"
  fi

  # Vault config — version + creation metadata.
  if [ ! -f "$v/.memory/config" ]; then
    cat > "$v/.memory/config" <<EOF
# memory vault config (v1)
version=1
created_at=$(mem_now)
created_by=$(mem_agent_id)
EOF
  fi

  # FTS5: if enabled, create .memory/index.db (WAL + FTS5 virtual table)
  # here. See the EXTENSION POINT header at the top of this file.

  mem_log_ok "vault ready at $v"
}

# mem_with_lock <lockname> <cmd...>
#   Run <cmd...> holding an exclusive flock on .memory/locks/<lockname>.
#   If flock is not installed, the command runs unlocked (best-effort).
#
#   Bounded by $MEM_LOCK_TIMEOUT seconds (default 30) so a stuck VM can
#   never deadlock the rest of the swarm. On timeout we exit non-zero so
#   the caller can retry or report — silent deadlock is the worst failure
#   mode for long-lived agents.
mem_with_lock() {
  local name="$1"; shift
  local lock; lock="$(mem_lock_dir)/$name"
  local timeout="${MEM_LOCK_TIMEOUT:-30}"
  mkdir -p "$(dirname "$lock")"
  : > "$lock" 2>/dev/null || true
  if mem_has_flock; then
    (
      exec 9>"$lock"
      if ! flock -w "$timeout" -x 9; then
        mem_log_err "flock: timed out after ${timeout}s waiting for $name"
        exit 75  # EX_TEMPFAIL
      fi
      "$@"
    )
  else
    "$@"
  fi
}

# mem_path_lockname <path> — stable, filename-safe lock name for a given path.
mem_path_lockname() {
  local p="$1"
  # cksum is everywhere; avoids needing md5/sha tools.
  printf 'entry-%s\n' "$(printf '%s' "$p" | cksum | awk '{print $1}')"
}

# mem_atomic_write <dest> — read stdin, write atomically to <dest>.
mem_atomic_write() {
  local dest="$1"
  local tmp="${dest}.tmp.$$"
  mkdir -p "$(dirname "$dest")"
  cat > "$tmp"
  mv "$tmp" "$dest"
}

# mem_write
#   Create a new memory entry. Arguments parsed by the CLI and passed via
#   environment to keep this function testable in isolation.
#
#   Required env: MEM_CONTENT, MEM_TITLE (may be derived from content)
#   Optional env: MEM_TAGS, MEM_CONFIDENCE, MEM_TTL, MEM_SCOPE (shared|private),
#                 MEM_PATH (explicit path override)
#
#   Prints the final relative path on stdout.
mem_write() {
  mem_require_vault

  local scope="${MEM_SCOPE:-private}"
  local title="${MEM_TITLE:-}"
  local content="${MEM_CONTENT:-}"
  local tags="${MEM_TAGS:-}"
  local confidence="${MEM_CONFIDENCE:-0.7}"
  local ttl="${MEM_TTL:-90}"
  local custom_path="${MEM_PATH:-}"

  [ -n "$content" ] || mem_die "write: empty content"

  # Auto-title from the first non-empty line if not provided.
  if [ -z "$title" ]; then
    title="$(printf '%s\n' "$content" | awk 'NF{print; exit}')"
  fi

  local slug; slug="$(mem_slug "$title")"
  local today; today="$(mem_today)"
  local id; id="$(mem_uuid)"
  local filename="${today}-${slug}.md"

  local base
  if [ "$scope" = "shared" ]; then
    base="$(mem_shared_dir)/LESSONS"
  else
    base="$(mem_agent_dir)/notes"
  fi

  local dest
  if [ -n "$custom_path" ]; then
    # Agent supplied an absolute or vault-relative path.
    case "$custom_path" in
      /*) dest="$custom_path" ;;
      *)  dest="$(mem_vault)/$custom_path" ;;
    esac
  else
    dest="$base/$filename"
    # Collision: append short id.
    [ -e "$dest" ] && dest="$base/${today}-${slug}-${id:0:8}.md"
  fi

  mkdir -p "$(dirname "$dest")"

  # Normalize tags: accept "a,b" or "[a, b]" — store as "[a, b]".
  local tags_fmt
  if [ -n "$tags" ]; then
    tags_fmt="$(printf '%s' "$tags" | sed -E 's/^\[//; s/\]$//' | tr ',' '\n' \
      | awk 'NF{gsub(/^[ \t]+|[ \t]+$/,""); print}' | paste -sd',' -)"
    tags_fmt="[${tags_fmt//,/, }]"
  else
    tags_fmt="[]"
  fi

  local now; now="$(mem_now)"
  local author; author="$(mem_agent_id)"

  local lockname; lockname="$(mem_path_lockname "$dest")"
  mem_with_lock "$lockname" bash -c '
    set -e
    dest="$1"; id="$2"; now="$3"; author="$4"; conf="$5"; ttl="$6";
    status="$7"; scope="$8"; title="$9"; tags_fmt="${10}"; content="${11}"
    {
      printf -- "---\n"
      printf "id: %s\n" "$id"
      printf "title: %s\n" "$title"
      printf "timestamp: \"%s\"\n" "$now"
      printf "last_verified: \"%s\"\n" "$now"
      printf "confidence: %s\n" "$conf"
      printf "ttl_days: %s\n" "$ttl"
      printf "status: %s\n" "$status"
      printf "scope: %s\n" "$scope"
      printf "author: %s\n" "$author"
      printf "tags: %s\n" "$tags_fmt"
      printf -- "---\n\n"
      printf "%s\n" "$content"
    } > "$dest.tmp.$$"
    mv "$dest.tmp.$$" "$dest"
    # FTS5: INSERT OR REPLACE the index row for $id here, still inside
    # the per-entry flock. See EXTENSION POINT at the top of this file.
  ' _ "$dest" "$id" "$now" "$author" "$confidence" "$ttl" \
      "active" "$scope" "$title" "$tags_fmt" "$content"

  # Print vault-relative path for agents to reference later.
  printf '%s\n' "${dest#$(mem_vault)/}"
}

# mem_resolve <ref>
#   Resolve a user-supplied reference (relative path, absolute path, or id)
#   to an absolute path. Prints the path; returns non-zero if not found.
mem_resolve() {
  mem_require_vault
  local ref="$1"
  local v; v="$(mem_vault)"

  # Absolute path
  if [ "${ref:0:1}" = "/" ] && [ -f "$ref" ]; then
    printf '%s\n' "$ref"; return 0
  fi

  # Vault-relative path
  if [ -f "$v/$ref" ]; then
    printf '%s\n' "$v/$ref"; return 0
  fi

  # ID lookup — scan for frontmatter id. Cheap enough for take-home scale;
  # a later SQLite index would turn this into O(1). See README design notes.
  local hit
  if mem_has_rg; then
    hit="$(rg -l --no-messages "^id: $ref\b" "$v" 2>/dev/null | head -n1 || true)"
  else
    hit="$(grep -rl --include='*.md' "^id: $ref" "$v" 2>/dev/null | head -n1 || true)"
  fi
  if [ -n "$hit" ]; then
    printf '%s\n' "$hit"; return 0
  fi

  return 1
}

# mem_update <ref> <key> <value>
#   Read-modify-write a frontmatter field on an existing entry. Updates
#   `last_verified` as a side effect so dreaming decay restarts from now.
#
#   Timestamp-typed fields (timestamp, last_verified) are quoted to keep
#   the frontmatter valid under strict YAML parsers like yq.
mem_update() {
  local ref="$1" key="$2" value="$3"
  local path; path="$(mem_resolve "$ref")" || mem_die "not found: $ref"
  local lockname; lockname="$(mem_path_lockname "$path")"

  # Auto-quote timestamp fields when the caller didn't already.
  case "$key" in
    timestamp|last_verified)
      case "$value" in \"*\") ;; *) value="\"$value\"" ;; esac
      ;;
  esac

  mem_with_lock "$lockname" bash -c '
    set -e
    path="$1"; key="$2"; value="$3"; now_q="$4"
    # shellcheck disable=SC1090
    source "'"$MEMORY_LIB"'/frontmatter.sh"
    mem_fm_set "$path" "$key" "$value"
    [ "$key" = "last_verified" ] || mem_fm_set "$path" "last_verified" "$now_q"
    # FTS5: UPDATE the matching id row here (same lock). See top of file.
  ' _ "$path" "$key" "$value" "\"$(mem_now)\""
  mem_log_ok "updated ${path#$(mem_vault)/} $key=$value"
}

# mem_deprecate <ref> [superseded_by_ref]
#   Mark an entry deprecated, optionally linking to its replacement. We do
#   NOT delete — dreaming should preserve history so future review can
#   audit what changed and why.
mem_deprecate() {
  local ref="$1" succ="${2:-}"
  local path; path="$(mem_resolve "$ref")" || mem_die "not found: $ref"
  mem_update "$path" status deprecated
  if [ -n "$succ" ]; then
    local succ_path; succ_path="$(mem_resolve "$succ")" \
      || mem_die "successor not found: $succ"
    local succ_id; succ_id="$(mem_fm_get "$succ_path" id)"
    mem_update "$path" superseded_by "${succ_id:-$succ}"
  fi
}
