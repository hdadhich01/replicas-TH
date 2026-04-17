#!/usr/bin/env bash
# common.sh — shared helpers: logging, env resolution, agent identity
#
# Sourced by lib/* and the memory CLI. All public functions are prefixed
# `mem_` to avoid collisions in any caller's environment.

# shellcheck shell=bash

mem_log_info() { printf '\033[36m->\033[0m %s\n' "$*" >&2; }
mem_log_warn() { printf '\033[33m!\033[0m %s\n' "$*" >&2; }
mem_log_err()  { printf '\033[31mx\033[0m %s\n' "$*" >&2; }
mem_log_ok()   { printf '\033[32mv\033[0m %s\n' "$*" >&2; }

mem_die() { mem_log_err "$*"; exit 1; }

# mem_vault: print the vault root. Resolves MEMORY_VAULT env var with default.
mem_vault() {
  printf '%s\n' "${MEMORY_VAULT:-$HOME/.memory-vault}"
}

# mem_require_vault: die if the vault is not initialized.
mem_require_vault() {
  local v; v="$(mem_vault)"
  [ -d "$v/.memory" ] || mem_die "No vault at $v. Run: memory init"
}

# mem_now: ISO 8601 UTC timestamp.
mem_now() { date -u +'%Y-%m-%dT%H:%M:%SZ'; }

# mem_today: YYYY-MM-DD UTC.
mem_today() { date -u +'%Y-%m-%d'; }

# mem_uuid: short UUID-ish identifier. Prefers uuidgen, falls back to /proc.
mem_uuid() {
  if command -v uuidgen >/dev/null 2>&1; then
    uuidgen | tr 'A-Z' 'a-z'
  elif [ -r /proc/sys/kernel/random/uuid ]; then
    cat /proc/sys/kernel/random/uuid
  else
    # Last resort: timestamp + pid + rand
    printf '%s-%s-%s\n' "$(date +%s)" "$$" "$RANDOM"
  fi
}

# mem_slug: turn a string into a filename-safe slug (lowercase, dash-separated).
mem_slug() {
  local s="${1:-}"
  s="$(printf '%s' "$s" | tr 'A-Z' 'a-z' | tr -c 'a-z0-9' '-' | sed -E 's/-+/-/g; s/^-|-$//g')"
  [ -n "$s" ] || s="untitled"
  # Cap length
  printf '%s\n' "${s:0:60}"
}

# mem_agent_id: resolve the identity of this agent.
#
# Priority:
#   1. $MEMORY_AGENT_ID         (explicit, e.g. set by the sandbox harness)
#   2. ~/.config/memory/agent-id (per-VM, generated on first call)
#
# We intentionally do NOT write agent-id into the shared vault — the vault is
# shared across VMs, but each VM's "this agent" identity is local.
mem_agent_id() {
  if [ -n "${MEMORY_AGENT_ID:-}" ]; then
    printf '%s\n' "$MEMORY_AGENT_ID"
    return
  fi
  local cfg_dir="${XDG_CONFIG_HOME:-$HOME/.config}/memory"
  local id_file="$cfg_dir/agent-id"
  if [ ! -s "$id_file" ]; then
    mkdir -p "$cfg_dir"
    mem_uuid > "$id_file"
  fi
  cat "$id_file"
}

# mem_agent_dir: absolute path to this agent's private workspace in the vault.
mem_agent_dir() {
  printf '%s/agents/%s\n' "$(mem_vault)" "$(mem_agent_id)"
}

# mem_shared_dir: absolute path to the shared vault scope.
mem_shared_dir() {
  printf '%s/shared\n' "$(mem_vault)"
}

# mem_lock_dir: where lock files live. Never inside a subdir we traverse.
mem_lock_dir() {
  printf '%s/.memory/locks\n' "$(mem_vault)"
}

# mem_has_flock: feature-detect flock(1). macOS lacks it by default.
mem_has_flock() { command -v flock >/dev/null 2>&1; }

# mem_has_rg: prefer ripgrep, fall back to grep.
mem_has_rg() { command -v rg >/dev/null 2>&1; }
