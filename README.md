# memory

Long-term filesystem memory for sandboxed coding agents. One bash CLI, a directory of markdown, shared across VMs.

```
memory init
memory write "Chose PostgreSQL for JSONB" --scope shared --tags decision,db --confidence 0.9
memory read shared         # agent boot briefing
memory search jsonb
memory dream apply --apply # prune drift
```

quick note: `docs/` stuff I used to build this with CC; `ONBOARDING.md` made CC explain the whole codebase after finishing; `code_explain.md` made it explain individual shell files and funcs within em

---

## What is this?

- A framework that gives coding agents long-term memory that survives across sessions **and** across VMs.
- The **vault** is a plain directory on a shared mounted volume (NFS, EFS, Docker bind).
- Every agent reads the same `ARCHITECTURE.md` and `DECISIONS.md`; each gets a private scratchpad under `agents/<id>/`.
- A lock layer keeps concurrent writers honest; a `dream` pass prunes drift.
- If `memory` disappears tomorrow, the vault is still just markdown.

**Who it's for:** sandboxed coding agents (Claude Code, Codex, Cursor — anything with a bash tool). **Not for:** chatbot history, vector search, research notebooks. Coding-agent knowledge is structured and patterned; `grep` beats embeddings on that data.

---

## Design decisions

- **Storage: markdown on a mounted volume.** No DB, no vector store. Bash agents traverse filesystems natively; `rg`/`grep` are fast and human-inspectable; markdown is trivially hand-editable.
- **Two scopes: shared + private.** `shared/` is the L2 cache (architecture, decisions, durable lessons). `agents/<id>/` is each agent's L1 (scratchpad, hypotheses, in-progress). Write private by default; promote to shared with `--scope shared`.
- **Concurrency: atomic rename + `flock`.** Writes go to `<file>.tmp.$$` then `mv` into place (atomic on POSIX). A 30s per-entry `flock` serializes read-modify-write. Stress-tested with 20 concurrent racers on one entry.
- **Drift: `dream`, and never delete.** `memory dream apply` decays `confidence` with age and marks TTL-exceeded entries `expired` — zero LLM tokens, cron-safe. `memory dream prompt` emits an instruction set an LLM runs against real code/logs. Corrections are written fresh and linked via `superseded_by`.
- **CLI over MCP.** Faster per call, cheaper in tokens, composes with `rg | awk | jq`. An MCP wrapper is a thin adapter on top if ever needed.
- **Pure bash.** `bash`, `awk`, `mv` baseline; `flock` and `rg` feature-detected. No runtime, no deps, no version skew across VMs. ~1000 LOC including tests.
- **Deferred on purpose:** SQLite FTS5 (WAL) index. `rg` is fast enough at take-home scale; a second source of truth adds drift cost. Clear extension point left — see below.

### Extension point — optional SQLite WAL + FTS5 index

Speed-up for large vaults (~50k+ entries), without giving up markdown as source of truth.

- **Where it plugs in:** the full roadmap is in the `EXTENSION POINT` header block at the top of [`lib/vault.sh`](lib/vault.sh); inline `# FTS5:` markers at each hook site (`mem_vault_init`, `mem_write`, `mem_update`, `mem_search`) show exactly where code would go. Grep `FTS5:` to find them.
- **Shape:** `.memory/index.db` with `PRAGMA journal_mode=WAL` and one FTS5 virtual table keyed on entry `id`. Every write happens inside the existing per-entry `flock` — no new locking primitives.
- **Invariant:** markdown stays canonical. `memory reindex` rebuilds the DB from markdown; a fresh clone without an index must still work.
- **Trigger to actually add it:** when `memory search` on a real vault takes visibly longer than a human can tolerate (~500ms+). Before then, don't.

---

## How to use it

### Install

```bash
./install.sh   # symlinks memory into ~/.local/bin
```

- Required: `bash`, `awk`, `mv`
- Optional: `flock` (util-linux), `rg` (ripgrep)

### Quickstart

```bash
export MEMORY_VAULT="$HOME/.memory-vault"
memory init

memory write "Auth uses JWT 1h + refresh token rotation" \
    --scope shared --tags auth,decision --confidence 0.9

memory read shared
memory search auth
memory recent --hours 24
memory status
memory dream apply --apply
```

### From inside an agent

Paste [`examples/AGENT_SYSTEM_PROMPT.md`](examples/AGENT_SYSTEM_PROMPT.md) into the agent's system prompt. TL;DR:

- **Startup:** `memory read shared`
- **Before deciding:** `memory search <topic>`
- **After learning:** `memory write "..." --scope shared --tags ... --confidence 0.7`
- **On correction:** `memory write ...` then `memory deprecate <old> <new>`
- **End of session:** `memory dream apply --apply`

### Try it locally

- `make demo` — single-agent walkthrough
- `make demo-multi` — two agents racing on one vault
- `make test` — 23 tests including concurrency stress

### Commands at a glance

| Command | Purpose |
|---|---|
| `memory init` | Initialize a vault |
| `memory read [shared\|this-agent\|all]` | Agent boot briefing |
| `memory recent [--hours N] [--scope s]` | Entries touched recently |
| `memory write <content> [flags]` | Create an entry |
| `memory recall <ref>` | Cat an entry (path or id) |
| `memory search <query> [flags]` | Ripgrep + frontmatter filters |
| `memory list [flags]` | List entries in scope |
| `memory update <ref> <key> <value>` | Modify frontmatter |
| `memory deprecate <ref> [<successor>]` | Mark deprecated (+ link) |
| `memory dream [scan\|apply\|prompt]` | Reflection / GC |
| `memory status` | Vault stats |
| `memory doctor` | Check deps + env + vault health |

Full flag list: `memory help`.

---

## Brainstorming

The raw reasoning this framework was built from, unedited from `choices.md`:

> **Off the bat:**
> Targeting coding agents (im most familiar w these)
> Multiple VMs, shared memory arch
> Mounted FS makes sense to me, bind with NFS like EFS or whatever native to vm infra
> Keep it simple, reminiscent of how coding agents - FS/bash/CLI everything on device
> No vector db or python library jazz
>
> **Problems ik about:**
> People complain about CC auto dreaming
> Skimmed arch briefly
> CC tries to compress old history
> CC gets dumber though, not good at it
> Maybe not doing logically but rather by individual session
> Sessions have no link / relation / eyes for each other
>
> **Ok i fed this all into scira.ai:**
> Looked for recent advancement / discussion on X/HN for memory arch for agents
> Found a recent paper
> Compare mem to ground-truth
> I think i would run periodically (cron/after each agent?)
> Update some metadata i will store to be smart about updates
> Opposed to CC auto dreaming
>
> **Storage** — found something called SQLite WAL
> Faster performance? (not sure but it's FS based
> Dug deeper
> Ripgrep is fast but this makes it faster at scale
> Serves like an index, recent projects are using
> Honestly buying the hype and recent usage in repos
> Maybe make optional?
>
> **Access:** yeah mcp more tokens / speed, cli is adjacent to what CC/Codex use alr
> Gonna use some frontmatter YAML style prefixing every MD, seems like a good way for updates to travel across files with ease without having to figure out what to reference
>
> Ok I took all this, made scira propose a solution with my intuition and its findings. Then i prompted for a technical arch off this solution and emphasized my goals and deliverable pref. Then i prompted CC with solution + choices (brainstorming) + directive (og doc) + arch (technical arch).

Everything in this repo traces back to those notes. `solution.md`, `arch.md`, and `directive.md` are the intermediate artifacts.

---

## Next

- **New to the repo or to autonomous agents?** Read [`ONBOARDING.md`](ONBOARDING.md).
- **Deploying across a fleet of VMs?** Read [`setup.md`](setup.md).
- **Using it from an agent?** [`examples/AGENT_SYSTEM_PROMPT.md`](examples/AGENT_SYSTEM_PROMPT.md).

## Project layout

```
memory                          CLI entrypoint (bash)
lib/                            common / frontmatter / vault / search / dream
tests/test.sh                   23 tests incl. concurrency stress
install.sh                      symlink into ~/.local/bin
Makefile                        install / test / lint / demo / demo-multi
examples/AGENT_SYSTEM_PROMPT.md drop-in system prompt for agents
README.md                       (you are here)
ONBOARDING.md                   guided tour + autonomous agents 101
setup.md                        deploying across a fleet of sandboxes
directive.md / solution.md / choices.md / arch.md
                                take-home prompt and original design notes
```
