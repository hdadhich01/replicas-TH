# code_explain.md — Interview Cheat Sheet

A file-by-file, function-by-function walkthrough of `replicas-TH`.

---

## 1. The One-Sentence Pitch

A **filesystem-based long-term memory system for sandboxed coding agents** — pure bash, no database, works across multiple VMs via a shared mounted volume (NFS/EFS/Docker bind mount).

**Problem:** Agents in isolated sandboxes forget between sessions, and parallel agents re-derive the same facts. One agent learns something → every other agent sees it.

---

## 2. Mental Model (30 seconds)

- **Vault** = directory of markdown files + YAML frontmatter
- **Two tiers:**
  - `shared/` → L2 cache, visible to all agents
  - `agents/<id>/notes/` → L1 cache, private per agent
- **CLI** = `memory` script → dispatches to `lib/*.sh`
- **Concurrency** = atomic rename + per-entry `flock`
- **No delete** — only `status: deprecated` with `superseded_by` link

---

## 3. Repo Layout

```
memory              # CLI dispatcher (entry point)
lib/common.sh       # logging, identity, utilities
lib/frontmatter.sh  # tiny YAML get/set
lib/vault.sh        # writes, locks, atomic rename
lib/search.sh       # reads, search, doctor, status
lib/dream.sh        # decay, TTL expiry, review prompts
tests/test.sh       # 23 bash tests incl. concurrency stress
examples/           # agent system prompt
install.sh          # symlinks memory into ~/.local/bin
Makefile            # install / test / lint / demo
```

---

## 4. `memory` — CLI Dispatcher

Top-level bash script. Resolves its real path through symlinks, sources all `lib/*.sh`, dispatches subcommands.

- **`parse_flags`** — consumes `--tags/--scope/--confidence/…` into `MEM_*` env vars. **Must run in the main shell** (subshell = exports vanish). Fills `POSITIONAL[]` array.
- **`cmd_init`** → `mem_vault_init` (set up vault dirs)
- **`cmd_write`** — reads content from args or stdin (`-`), calls `mem_write`
- **`cmd_recall`** — cat an entry by path or id → `mem_recall`
- **`cmd_search`** — free-text + filter search → `mem_search`
- **`cmd_list`** — list all entries in scope → `mem_list`
- **`cmd_read`** — agent boot briefing (ARCH + DECISIONS + recent) → `mem_read`
- **`cmd_recent`** — entries touched in last N hours → `mem_recent`
- **`cmd_update`** — edit one frontmatter field → `mem_update`
- **`cmd_deprecate`** — mark entry deprecated, optionally link successor → `mem_deprecate`
- **`cmd_dream`** — subcommands `scan|apply|prompt` for drift management
- **`cmd_status`** — vault stats → `mem_status`
- **`cmd_doctor`** — env + deps health check → `mem_doctor`
- **`main`** — case statement routing `$1` to the right `cmd_*`

---

## 5. `lib/common.sh` — Foundations (95 lines)

Shared utilities everything else depends on.

- **`mem_log_info/warn/err/ok`** — colored stderr logging (->, !, x, v)
- **`mem_die`** — log error + `exit 1`
- **`mem_vault`** — resolves `$MEMORY_VAULT` (default `~/.memory-vault`)
- **`mem_require_vault`** — asserts vault exists, else dies
- **`mem_now`** — ISO-8601 UTC timestamp (for `last_verified`)
- **`mem_today`** — UTC date (for LESSONS filenames)
- **`mem_uuid`** — uses `uuidgen` if present, else falls back to `/dev/urandom + awk`
- **`mem_slug`** — turns a title into a kebab-case filename segment
- **`mem_agent_id`** — identity resolution, priority order:
  1. `$MEMORY_AGENT_ID` env var (sandbox harnesses set this)
  2. `~/.config/memory/agent-id` file (persistent laptops)
  3. Generates a UUID + caches it
- **`mem_agent_dir`** → `$vault/agents/<id>/notes`
- **`mem_shared_dir`** → `$vault/shared`
- **`mem_lock_dir`** → `$vault/.memory/locks`
- **`mem_has_flock` / `mem_has_rg`** — feature detection (graceful fallbacks)

---

## 6. `lib/frontmatter.sh` — Tiny YAML Layer (129 lines)

**Deliberately not a full YAML parser** — only knows the ~10 fields the framework writes. Easier to verify, diff-friendly.

- **`mem_fm_get <file> <key>`** — awk-based extraction of one frontmatter field; strips quotes, handles flow-style `[a, b]` tags
- **`mem_fm_set <file> <key> <value>`** — atomic update of one field (writes to tmp, `mv`s into place); auto-quotes strings/timestamps; keeps YAML valid for `yq`
- **`mem_fm_body <file>`** — prints just the markdown body (skips frontmatter block)
- **`mem_fm_emit <fields…>`** — generates a fresh frontmatter block with sane defaults
- **`mem_fm_has_tag <file> <tag>`** — returns 0 if the entry's `tags:` list contains `<tag>`; used by search filters

**Why flow-style tags (`[a, b, c]`)?** One-line diffs + grep-friendly + still valid YAML.

---

## 7. `lib/vault.sh` — Writes & Concurrency (333 lines)

The **core complexity** lives here. Big header comment (lines 4–60) explains the concurrency strategy.

- **`mem_vault_init`** — creates `shared/`, `agents/<id>/notes/`, `.memory/locks/`, seeds `ARCHITECTURE.md` and `DECISIONS.md` if missing; idempotent
- **`mem_with_lock <lockname> <cmd…>`** — acquires an exclusive `flock` on `.memory/locks/<lockname>` with 30s timeout; exits **75 (EX_TEMPFAIL)** on timeout (callers can retry); no-op if `flock` missing
- **`mem_path_lockname <path>`** — hashes a filename with `cksum` (portable, no md5 dependency) → one lock per entry
- **`mem_atomic_write <path> <content>`** — writes to `<path>.tmp.$$` then `mv` into place; POSIX `rename(2)` atomicity guarantees readers never see a half-written file
- **`mem_write`** — the main entry creator: generates UUID, slug, resolves scope → target dir, builds frontmatter with `mem_fm_emit`, wraps whole thing in `mem_with_lock` + `mem_atomic_write`; reads `MEM_CONTENT` / `MEM_TAGS` / `MEM_CONFIDENCE` / etc. from env
- **`mem_resolve <ref>`** — turns an id *or* vault-relative path into an absolute file path (glob scan by id if needed)
- **`mem_update <ref> <key> <value>`** — locked read-modify-write; updates one field + bumps `last_verified` to `mem_now`
- **`mem_deprecate <ref> [<successor>]`** — sets `status: deprecated`, optionally adds `superseded_by: <id>` link; never deletes → audit trail preserved

**Concurrency model in one line:** atomic rename for durability + per-entry flock for read-modify-write. Works multi-VM because both primitives are POSIX and honored by NFS/EFS.

---

## 8. `lib/search.sh` — Reads, Health, Stats (378 lines)

All read paths + operator tooling.

- **`mem_search <query>`** — uses `rg -l` (falls back to `grep -rli`) to find files matching query in body; **post-filters on frontmatter**: `MEM_TAG`, `MEM_STATUS` (default excludes `expired`), `MEM_SCOPE`, `MEM_MIN_CONF`; respects `MEM_LIMIT`
- **`mem_list`** — thin wrapper: `mem_search ""` with a default limit of 200
- **`mem_recall <ref>`** — resolve ref → cat the file
- **`mem_read <scope>`** — **agent boot briefing**: prints ARCHITECTURE.md + DECISIONS.md + last 10 lessons; what an agent runs at session start to regain context
- **`mem_recent`** — lists entries where `last_verified` is within `MEM_HOURS` (default 24h); answers "what did I/others just touch?"
- **`mem_doctor`** — health check: confirms bash/awk/find versions, flock + rg availability, vault writability, lock dir permissions, clock skew; prints actionable warnings
- **`mem_status`** — vault stats: counts per scope, per status, per tag; total size; latest activity; one-screen dashboard

**Why no search index?** At <50k entries ripgrep is <500ms. SQLite FTS5 is a marked extension point, intentionally deferred.

---

## 9. `lib/dream.sh` — Drift Management (152 lines)

Three layers to fight vault rot.

- **`mem_dream_scan`** — walks vault, computes `new_confidence = old - decay_per_day * days_since_last_verified`; flags entries past `ttl_days` as `expired`; **read-only** — just prints a plan (zero LLM calls, cron-safe)
- **`mem_dream_apply`** — same walk, but with `--apply` flag actually writes decayed confidence + flips `status: expired` where applicable; uses locked `mem_fm_set` so it's safe during normal writes
- **`mem_dream_prompt`** — emits a prompt an *LLM agent* can run: "here are high-value claims; verify them against live code, then run `memory update` or `memory deprecate`"; active ground-truth review (opt-in, explicit)

**Tunables (env):** `MEM_DECAY_PER_DAY` (default 0.01), per-entry `ttl_days` in frontmatter.

**Key property:** Nothing is ever deleted — expired entries stay searchable with a filter flag. Audit trail > aggressive GC.

---

## 10. Supporting Files

- **`tests/test.sh`** — 23 tests, pure bash, no deps. Covers init, write, recall, search filters, update, deprecate, dream scan/apply, status, doctor. Concurrency stress at lines 150–190: 12 parallel distinct writes + 20 parallel updates to the same file; asserts end state is well-formed.
- **`examples/AGENT_SYSTEM_PROMPT.md`** — drop-in prompt teaching agents the 5-step loop: boot read → search before decisions → write on learning → update/deprecate on corrections → dream apply at session end.
- **`install.sh`** — resolves real path through symlinks, creates `~/.local/bin`, symlinks `memory`, warns if not on `$PATH`.
- **`Makefile`** — `install`, `test`, `lint` (shellcheck), `demo` (single agent), `demo-multi` (two agents racing), `clean`.
