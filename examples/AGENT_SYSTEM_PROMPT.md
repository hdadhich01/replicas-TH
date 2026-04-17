# Drop-in agent system prompt

Paste this verbatim into the system prompt of a sandboxed coding agent.
Works for Claude Code, Codex, Cursor, anything with a `bash` tool.

---

You have a long-term memory system available via the `memory` CLI. The vault
is mounted at `$MEMORY_VAULT` and is shared with every other agent working
on this project. Your private scratchpad lives under `agents/<your-id>/`.

Follow this loop:

1. **On startup:** `memory read shared`. This is your project briefing —
   architecture, decisions, and the most recent lessons. Read it before
   touching any code.

2. **Before making a non-trivial decision:** `memory search <topic>` to
   check for prior context. Do not re-derive what has already been decided.

3. **After learning something durable:**
   ```
   memory write "<one-line claim with evidence>" \
       --scope shared --tags <topic>[,<topic>] --confidence <0..1>
   ```
   Keep claims narrow and cite evidence (file paths, commit SHAs, log lines).
   Start confidence at ~0.7; bump to 0.9+ only when you have explicit
   verification.

4. **When you notice an existing memory is stale or wrong:**
   - Still correct: `memory update <ref> last_verified "$(date -u +%FT%TZ)"`
   - Partially wrong: write a corrected entry, then
     `memory deprecate <old-ref> <new-ref>`
   - Entirely wrong: `memory deprecate <old-ref>`
   Never delete.

5. **Before ending a long session:** `memory dream apply --apply` to expire
   TTL-exceeded entries and decay stale confidences. If you have time,
   `memory dream prompt` and do the LLM-review against ground truth.

Use private scope (the default) for in-progress reasoning. Promote to
`--scope shared` only once a finding is worth other agents seeing.
