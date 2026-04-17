# Onboarding

A walkthrough for someone who is new to this repo, and new to the idea of
autonomous coding agents. Read this end-to-end once and you'll have the
mental model. Everything after that is just filling in detail.

---

## 1. What are we actually dealing with?

### Autonomous coding agents, in 60 seconds

An "agent" here is a language model (Claude, GPT, etc.) given a handful of
tools — usually **a bash shell, a file reader, a file writer, and a
search tool** — and put in a loop:

```
while not done:
    model sees: current task + recent tool output
    model decides: "run `ls src/`" or "read file foo.py" or "done"
    tool runs, output feeds back in
```

That's it. The agent reads code, runs commands, writes patches, hits
errors, iterates. Claude Code, Codex, Cursor's agent mode — same shape.

### What does Replicas do?

Replicas runs those agents in **sandboxes**. Each agent gets its own VM
with a filesystem, a shell, and whatever project code it's working on.
Customers commonly run **many of them in parallel**, each in its own VM,
each making progress on some slice of the work.

### Why agents need memory

A single agent session is like a human showing up to the office with
amnesia:

- They don't remember what the codebase looks like.
- They don't remember what was decided last week.
- They don't remember the JSONB bug from two days ago.
- When the session ends, everything they just learned evaporates.

You can paste context into the prompt, but that doesn't scale. And when
there are **ten agents in ten sandboxes**, even if each one individually
remembered things, they'd re-derive the same facts independently. Every
agent would discover the PostgreSQL gotcha on its own. Nobody would
inherit anyone else's work.

So: agents need a **shared, persistent, multi-VM memory**. That's what
this repo is.

---

## 2. What this repo is

A small bash framework that gives agents a `memory` CLI. The CLI writes
to a directory of markdown files — the **vault** — that lives on a shared
mounted volume every agent VM can see.

```
memory init                                    # set up a vault
memory write "Auth uses JWT 1h" --scope shared  # record a fact
memory search auth                              # find it later
memory read shared                              # agent boot briefing
memory dream apply --apply                      # prune drift
```

Under the hood: markdown files, atomic rename for writes, `flock` for
per-entry locking, `ripgrep` (or `grep`) for search. No database, no
server, no Python, no Node. Any Linux sandbox can run it with zero
install.

### The two things every vault has

```
$MEMORY_VAULT/
├── shared/              # every agent reads and writes this
│   ├── ARCHITECTURE.md
│   ├── DECISIONS.md
│   └── LESSONS/
│       └── 2026-04-17-jsonb-gotcha.md
└── agents/
    ├── agent-alpha-uuid/notes/  # alpha's private scratchpad
    └── agent-beta-uuid/notes/   # beta's private scratchpad
```

Mental model (borrowed from CPU caches):

- `shared/` is the **L2 cache** — slower to update, high value, everyone
  sees it. Architecture overview, decisions, hard-won lessons.
- `agents/<id>/` is each agent's **L1 cache** — fast, private scratch
  space. Reasoning, hypotheses, in-progress exploration.

Agents write to their private L1 by default. Once they're confident a
finding matters to everyone else, they promote it to `shared/` with
`--scope shared`.

### Anatomy of a memory

Every entry is a markdown file with YAML frontmatter on top:

```markdown
---
id: 5c3b4f2a-aaaa-bbbb-cccc-111111111111
title: Chose PostgreSQL for JSONB
timestamp: "2026-04-17T12:00:00Z"
last_verified: "2026-04-17T12:00:00Z"
confidence: 0.9
ttl_days: 180
status: active
scope: shared
author: agent-alpha-uuid
tags: [decision, db]
---

We chose PostgreSQL over MySQL because our analytics layer leans
heavily on JSONB path operators. See `tools/dump.sh:82`.
```

Three fields do real work:

- **`confidence`** (0–1) — how much we trust this claim. Agents bump it
  on re-verification and decay it during dreaming.
- **`ttl_days`** — after this many days past `last_verified` the entry is
  a candidate to be marked `expired`.
- **`status`** (`active` | `deprecated` | `expired`) — the entry's state.
  Deprecated and expired entries stay on disk; they're just filtered out
  by default.

The rest is obvious metadata plus the body.

### The drift problem (and "dreaming")

If you just let agents write memories forever, the vault rots:

- Some claims become wrong when the code changes.
- Two agents independently write near-duplicate notes.
- Confidence in a two-year-old claim should not equal confidence in a
  one-hour-old claim.

"Dreaming" is how we fight that. Two flavors:

- **`memory dream apply`** — pattern-only maintenance. Walks the vault,
  decays `confidence` a little for every day since `last_verified`, and
  marks `ttl_days`-exceeded entries as `expired`. Zero LLM calls. Safe
  from cron.
- **`memory dream prompt`** — emits a prompt the agent itself runs
  against **ground truth** — the real current code, live logs, recent
  commits. The agent re-verifies claims, lowers confidence on shaky
  ones, and deprecates wrong ones.

**We never delete.** When an entry is wrong, the agent writes a corrected
one and runs `memory deprecate <old> <new>`. The old file stays with
`status: deprecated` and `superseded_by: <new-id>`. Audit trail
preserved.

---

## 3. A day in the life of an agent

This is the bit the README doesn't spell out. Imagine an agent called
`alpha` wakes up in a fresh sandbox, tasked with "fix the pg_dump failure
in migration 0042."

### Step 1 — boot briefing

```bash
memory read shared
```

Output: ARCHITECTURE.md, DECISIONS.md, and the eight most recent active
lessons from `shared/LESSONS/`. In one command, alpha learns:

- it's a Go monolith with `api/`, `worker/`, `migrations/`
- PostgreSQL was chosen over MySQL for JSONB reasons
- there's a known `pg_dump` JSONB path-ops regression from 2026-04-05
  with a workaround in `tools/dump.sh:82`

Alpha didn't have to grep the whole codebase. The relevant context was
served in one call.

### Step 2 — check for prior art

```bash
memory search "pg_dump"
memory search "migration 0042"
```

Maybe another agent already looked at this migration and left a note.
Maybe it's a known duplicate of the 2026-04-05 lesson. Worth 200ms of
search to find out before spending minutes re-deriving.

### Step 3 — do the work

Alpha does normal agent things: reads code, runs the failing command,
forms a hypothesis.

```bash
memory write "Migration 0042 fails on v14->v16 upgrade because of \
the same JSONB path-op regression we hit in April. Applying \
--no-comments to pg_dump in scripts/migrate.sh:51 fixes it." \
  --tags migration,postgres,fix \
  --scope shared \
  --confidence 0.85
```

That one command creates a file under `shared/LESSONS/`, with proper
frontmatter, locked and written atomically. If beta is also running
against the same vault, beta sees this within milliseconds — no reboot,
no sync step.

### Step 4 — link the correction

The old 2026-04-05 lesson said "workaround: `--no-comments`". It wasn't
wrong, but it didn't know the fix would also apply to migrations. Alpha
widens the claim:

```bash
new=$(memory write "JSONB path-op regression on v14->v16 affects both \
pg_dump AND migration tools. Workaround: --no-comments on any \
pg_dump call." --tags postgres,gotcha --scope shared --confidence 0.9)

memory deprecate shared/LESSONS/2026-04-05-jsonb-path-ops.md "$new"
```

The old file now has `status: deprecated` and `superseded_by: <new-id>`.
Future agents searching for JSONB see the new entry first, but can still
walk the chain back if they want to know what changed.

### Step 5 — wrap up

Before ending the session:

```bash
memory dream apply --apply
```

Pattern-level maintenance: decay stale confidences, mark anything past
its TTL as expired. Takes a second.

If alpha has tokens to spare, it can also do an LLM-driven review:

```bash
memory dream prompt
```

This prints a prompt telling alpha to pick N entries, read them, and
verify them against the current code. Alpha runs the prompt as if it
came from the user, acts through `memory update` and `memory deprecate`,
and the vault stays honest.

### What does the next agent see?

Tomorrow, beta wakes up, runs `memory read shared`, and immediately sees
alpha's new entry at the top — high confidence, tagged `postgres`,
dated today. Beta never has to reinvent the workaround. That's the
whole game.

---

## 4. Hands-on tour

You don't need a sandbox to try this. On your laptop:

```bash
cd replicas-TH
make test              # sanity check — all 23 tests should pass
make demo              # single-agent walkthrough
make demo-multi        # two "agents" racing on one vault
```

Then play:

```bash
# Use a throwaway vault
export MEMORY_VAULT=/tmp/play-vault
export MEMORY_AGENT_ID=me

./memory init
./memory write "I prefer tabs over spaces" --tags preference --scope shared
./memory write "I am debugging an off-by-one in parser.py"
./memory read shared
./memory recent --hours 1
./memory status
./memory dream scan

# Simulate a second agent
MEMORY_AGENT_ID=another-agent ./memory write "hi from agent 2" --tags greeting
./memory status                # now shows two agents
./memory search greeting
```

When you're done: `rm -rf /tmp/play-vault`.

---

## 5. Code tour: what lives where

Read in this order — each file is short and self-contained.

### 5.1 `memory` — the CLI dispatcher

One bash script. Its job is:

1. Source `lib/*.sh` so the `mem_*` functions are in scope.
2. Parse flags via `parse_flags` — a small parser that fills `MEM_*` env
   vars and pushes positionals into the global `POSITIONAL` array.
3. Dispatch: `init | read | recent | write | recall | search | list |
   update | deprecate | dream | status | help` each map to a small
   `cmd_*` shell function.

If you want to see the whole command surface, read this file top to
bottom. It takes ~5 minutes.

**Subtle bit worth knowing:** `parse_flags` must run in the main shell
(not inside `$(...)` or `< <(...)`) because it uses `export`. If you add
a new subcommand, follow the existing `cmd_*` pattern exactly.

### 5.2 `lib/vault.sh` — the interesting one

The heart of the concurrency story. Three things live here:

- **`mem_vault_init`** — creates the `shared/`, `agents/`, `.memory/`
  layout and seeds the top-level `ARCHITECTURE.md` / `DECISIONS.md`.
- **`mem_with_lock`** — the one helper every mutating operation goes
  through. Acquires an `flock -w 30` on a per-entry lockfile under
  `.memory/locks/`. If `flock` isn't installed (e.g. macOS without
  util-linux), we fall back to atomic-rename-only safety and log a
  warning.
- **`mem_write` / `mem_update` / `mem_deprecate` / `mem_resolve`** —
  the entry-level operations. Every write goes to `<file>.tmp.$$` and
  `mv`s into place (atomic rename). Every read-modify-write holds the
  per-entry lock for the duration.

If you want to understand how concurrent writers coexist, **read this
file.** It's the whole concurrency model.

### 5.3 `lib/search.sh` — read, recent, search, status

All the read paths:

- **`mem_read`** — the agent-boot briefing. Cats ARCHITECTURE +
  DECISIONS + most recent N lessons.
- **`mem_recent`** — entries touched in the last N hours, sorted newest
  first. Driven by file mtime.
- **`mem_search`** — `rg` over bodies + frontmatter filters (tag, status,
  min-confidence).
- **`mem_list`** — same as `mem_search ""` with higher default limit.
- **`mem_status`** — entry counts, average confidence, drift counts,
  per-agent breakdown.

All pure reads. No locking needed — atomic rename means readers see
either the old or new file but never a half-written one.

### 5.4 `lib/dream.sh` — the drift-handling layer

Three pieces:

- **`mem_dream_scan`** — walks the vault, computes per-entry
  decay/expiry candidates. Prints a table. No writes.
- **`mem_dream_apply`** — applies the scan results. Dry-run by default;
  `--apply` writes.
- **`mem_dream_prompt`** — prints the LLM prompt used for ground-truth
  review. The agent then acts via `memory update` / `memory deprecate`.

This is where "a vault that cleans itself" happens.

### 5.5 `lib/frontmatter.sh` — tiny YAML shim

Deliberately **not** a full YAML parser. It supports exactly the keys
this framework writes:

- `mem_fm_get <file> <key>` — read a value (strips surrounding quotes).
- `mem_fm_set <file> <key> <value>` — in-place set, creates frontmatter
  if absent.
- `mem_fm_body <file>` — everything after the frontmatter block.
- `mem_fm_has_tag <file> <tag>` — membership test on the flow-style tag
  list.

If you ever need richer YAML support, swap in `yq` — the frontmatter we
write is valid YAML on purpose.

### 5.6 `lib/common.sh` — utilities

Logging (`mem_log_info/warn/err/ok`), environment resolution
(`mem_vault`, `mem_agent_id`, `mem_agent_dir`), timestamp helpers,
slug helper, feature detection (`mem_has_flock`, `mem_has_rg`).

Agent identity logic lives here. Read it when you're wondering "how does
this system know which agent is writing?"

### 5.7 `tests/test.sh` — executable spec

23 tests in plain bash. Organized by section: init, write,
recall/search/list, update/deprecate, read/recent, dream, status,
**concurrency**.

The concurrency section is the most interesting — it fires 12 parallel
writers at fresh entries and 20 parallel updaters at a single entry,
then asserts the vault is well-formed. If you change anything in
`vault.sh`, `make test` is your safety net.

### 5.8 Everything else

- `install.sh` — symlinks `memory` into `~/.local/bin`.
- `Makefile` — `install / test / lint / demo / demo-multi`.
- `examples/AGENT_SYSTEM_PROMPT.md` — the snippet to paste into an
  agent's system prompt.
- `README.md` — the short external explainer.
- `setup.md` — deploying across a fleet of sandboxes (mounts, env, dispatch).
- `ONBOARDING.md` — this file.
- `directive.md / solution.md / choices.md / arch.md` — the take-home
  prompt and original design notes. Historical; nothing depends on them.

---

## 6. Extending it

Likely first things you might want to add. Each is a good "get hands on
the code" exercise.

### Add a subcommand

Pattern: add a `cmd_foo` in `memory`, add a `mem_foo` implementation in
the appropriate `lib/*.sh`, wire it into the dispatcher, add a test.
Everything funnels through `parse_flags` and `POSITIONAL` — no
departures from that pattern.

### Add a new frontmatter field

1. Add it to the list written in `mem_write` (lib/vault.sh).
2. If it's timestamp-like, add it to the auto-quote case in `mem_update`.
3. If search should filter on it, add a `MEM_*` env var and a
   filter branch in `mem_search` (lib/search.sh).

### Add an SQLite FTS5 index (the big one)

Noted as future work in the README. The rough shape:

- `.memory/index.db` — SQLite in WAL mode.
- Hook `mem_write`, `mem_update`, `mem_deprecate` to upsert/delete index
  rows under the same per-entry lock.
- Add a `memory reindex` command that rebuilds the index from the
  markdown source of truth — markdown stays canonical.
- Prefer the index in `mem_search` if it exists; fall through to `rg`
  otherwise.

Key design constraint: **the markdown files are the source of truth.** A
fresh `git clone` with no index must still work.

### Add an MCP wrapper

If you want native tool-use clients (rather than bash-tool agents) to
speak to the vault, wrap each `cmd_*` as an MCP tool. Probably a few
hundred lines in its own directory (`mcp-server/`) that shell out to
the `memory` CLI so you don't duplicate the logic.

---

## 7. Things that would trip up a newcomer

A short list of non-obvious gotchas the test suite would catch but a
reader might not notice:

- **`parse_flags` must run in the main shell.** If you wrap it in
  `$(...)` or `< <(...)` the `export MEM_*` calls vanish into a subshell
  and nothing works. This was the first bug I hit and the cause of the
  first test-run failure.
- **Per-VM agent identity.** `MEMORY_AGENT_ID` is intentionally NOT
  stored in the vault — the vault is shared across VMs, but which agent
  is "me" is a local notion. Cached at `~/.config/memory/agent-id`.
  Ephemeral sandboxes should set `MEMORY_AGENT_ID` via the harness.
- **Lock timeout exit code.** `flock -w 30` that times out exits 75
  (EX_TEMPFAIL). Callers that retry should treat 75 specially.
- **Tags are flow-style YAML (`[a, b, c]`).** This is intentional — it
  keeps diffs one-line and avoids multi-line parsing in bash. `yq` still
  parses them correctly; they're valid YAML.
- **Atomic rename is per-filesystem.** If you ever mount the vault
  across two filesystems (don't), `mv` stops being atomic. One vault,
  one mount.

---

## 8. Reading order, if you only have 30 minutes

1. This file (you just did it). ✓
2. `README.md` — the short external framing.
3. `memory` — see the whole command surface.
4. `lib/vault.sh` — the concurrency model.
5. `lib/dream.sh` — the drift-handling ideas.
6. `tests/test.sh` — skim the section headers; read the concurrency
   section.

After that, `lib/search.sh`, `lib/frontmatter.sh`, and `lib/common.sh` are
straightforward utilities you can pick up as you touch them. If you're
going to deploy this across a fleet of sandboxes, read `setup.md` next.

Welcome aboard.
