#!/usr/bin/env bash
# dream.sh — reflection + garbage collection.
#
# Dreaming has two layers:
#
#   1. Pattern-only maintenance (`memory dream`). Zero LLM calls. Safe
#      to run from cron or a post-task hook. We decay confidence with
#      age, mark TTL-expired entries, and surface duplicates.
#
#   2. LLM-driven review (`memory dream prompt`). Emits a prompt the
#      agent can execute against real code/logs to find stale or wrong
#      claims. The agent then acts through `memory update/deprecate`.
#      This is the "clean up vs ground truth" step from choices.md.
#
# We never delete. History is preserved via `status: deprecated` +
# `superseded_by: <id>` so future review can audit what changed.

# shellcheck shell=bash

# mem_dream_scan
#   Walk the vault, compute decay/expiry candidates. Pure read.
#   Env: MEM_DECAY_PER_DAY (default 0.01), MEM_GRACE_DAYS (default 0)
#
#   Prints a tab-separated table: path status age_days confidence_now action
mem_dream_scan() {
  mem_require_vault
  local v; v="$(mem_vault)"
  local decay="${MEM_DECAY_PER_DAY:-0.01}"
  local grace="${MEM_GRACE_DAYS:-0}"
  local now_epoch; now_epoch="$(date -u +%s)"

  local f
  while IFS= read -r f; do
    local status conf ttl lastv lastv_epoch age_days new_conf action
    status="$(mem_fm_get "$f" status)"
    conf="$(mem_fm_get "$f" confidence)"; [ -n "$conf" ] || conf=0.5
    ttl="$(mem_fm_get "$f" ttl_days)"; [ -n "$ttl" ] || ttl=0
    lastv="$(mem_fm_get "$f" last_verified)"
    [ -n "$lastv" ] || lastv="$(mem_fm_get "$f" timestamp)"

    if [ -n "$lastv" ]; then
      lastv_epoch="$(date -u -d "$lastv" +%s 2>/dev/null || echo 0)"
    else
      lastv_epoch=0
    fi
    if [ "$lastv_epoch" -gt 0 ]; then
      age_days=$(( (now_epoch - lastv_epoch) / 86400 ))
    else
      age_days=0
    fi

    new_conf="$(awk -v c="$conf" -v d="$decay" -v a="$age_days" \
      'BEGIN{ r = c - d*a; if (r<0) r=0; printf "%.2f", r }')"

    action="none"
    if [ "$status" = "expired" ] || [ "$status" = "deprecated" ]; then
      action="skip"
    elif [ "$ttl" -gt 0 ] && [ "$age_days" -gt "$((ttl + grace))" ]; then
      action="expire"
    elif awk -v a="$new_conf" -v b="$conf" 'BEGIN{ exit !(a+0 < b+0) }'; then
      action="decay"
    fi

    printf '%s\t%s\t%d\t%s\t%s\n' \
      "${f#$v/}" "${status:-active}" "$age_days" "$new_conf" "$action"
  done < <(find "$v/shared" "$v/agents" -type f -name '*.md' 2>/dev/null)
}

# mem_dream_apply
#   Apply the scan: expire TTL-exceeded entries, lower confidence by decay.
#   Dry-run by default unless MEM_DREAM_APPLY=1.
mem_dream_apply() {
  mem_require_vault
  local apply="${MEM_DREAM_APPLY:-0}"
  local n_expired=0 n_decayed=0

  local line path status age conf_new action
  while IFS=$'\t' read -r path status age conf_new action; do
    case "$action" in
      expire)
        if [ "$apply" = "1" ]; then
          mem_update "$path" status expired >/dev/null
        else
          printf 'would-expire %s (age=%d)\n' "$path" "$age"
        fi
        n_expired=$((n_expired+1))
        ;;
      decay)
        if [ "$apply" = "1" ]; then
          # Update confidence WITHOUT touching last_verified — decay is
          # passive; only explicit review or `update --verified` resets it.
          local fullpath; fullpath="$(mem_resolve "$path")"
          local lockname; lockname="$(mem_path_lockname "$fullpath")"
          mem_with_lock "$lockname" bash -c '
            set -e
            # shellcheck disable=SC1090
            source "'"$MEMORY_LIB"'/frontmatter.sh"
            mem_fm_set "$1" confidence "$2"
          ' _ "$fullpath" "$conf_new"
        else
          printf 'would-decay  %s -> %s (age=%d)\n' "$path" "$conf_new" "$age"
        fi
        n_decayed=$((n_decayed+1))
        ;;
    esac
  done < <(mem_dream_scan)

  if [ "$apply" = "1" ]; then
    mem_log_ok "dreamed: expired=$n_expired decayed=$n_decayed"
  else
    mem_log_info "dry-run: expired=$n_expired decayed=$n_decayed (use --apply to write)"
  fi
}

# mem_dream_prompt
#   Emit a prompt for an LLM agent to run dreaming against ground truth.
#   The agent runs it, then acts via `memory update`/`memory deprecate`.
mem_dream_prompt() {
  mem_require_vault
  local v; v="$(mem_vault)"
  local agent; agent="$(mem_agent_id)"

  cat <<EOF
# Dreaming task

You are reviewing long-term memory for drift against current ground truth.
Vault: $v
Your agent-id: $agent
Today: $(mem_today)

## Instructions

1. Run \`memory dream\` (no args) to see pattern-based decay/expiry candidates.
2. For each file flagged, and any others you notice during this review:
   - Open the file. Compare its claims against the current code, logs, or
     external source of truth.
   - If the claim is still correct: \`memory update <path> last_verified $(mem_now)\`
     and consider \`memory update <path> confidence 0.9\`.
   - If partially wrong: write a corrected entry with \`memory write\`, then
     \`memory deprecate <old> <new>\` to link them.
   - If wholly wrong or obsolete: \`memory deprecate <path>\`.
3. Look for near-duplicates via \`memory search <topic>\`. Keep the most
   recent / most confident entry; deprecate the rest with a successor link.

## Rules

- Never delete. Always deprecate + link.
- Prefer narrow, verifiable claims. "Uses PostgreSQL 15" > "Uses a database".
- Cite evidence in the body: file paths, commit SHAs, log lines.
- If unsure, lower confidence rather than declaring correct.
EOF
}
