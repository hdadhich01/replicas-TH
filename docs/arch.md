## Technical Architecture for Replicas Agent Memory Framework

### Core Design Philosophy
**Pure filesystem-first with optional SQLite index.** Markdown files as source of truth. Bash CLI for agent access. Mounted volume for multi-VM sharing. Opinionated for **sandboxed coding agents only** — structured, patterned knowledge (architecture, decisions, lessons) where grep/ripgrep excels [napkin-ai GitHub 2026](https://github.com/Michaelliv/napkin) [BSWEN Persistent Memory 2026](https://docs.bswen.com/blog/2026-03-03-how-to-add-persistent-memory-to-ai-agents-with-markdown/).

### Folder Structure (Mounted Volume)
```
/memory-vault/
├── ARCHITECTURE.md          # High-level project structure [ClaudeLab CLAUDE.md Guide 2026](https://claudelab.net/en/articles/claude-code/claude-md-design-productivity-guide)
├── DECISIONS.md             # Key choices + rationale
├── LESSONS/                 # Dated, tagged memories
│   ├── 2026-04-17-auth.md   # YAML frontmatter + content
│   └── 2026-04-17-db.md
├── agents/                  # Per-agent private workspaces
│   ├── agent-uuid-abc/      # Session notes, scratchpad
│   └── agent-uuid-xyz/
└── memory.db (optional)     # SQLite index for fast search [echovault GitHub 2026](https://github.com/mraza007/echovault)
```

### Concurrency Strategy (Multi-Agent Safety)
**Atomic writes + `flock` locking.** Write to `.tmp`, `mv` atomically, lock with `flock` [Flock Bash Guide 2026](https://bashcommands.com/flock-bash). SQLite WAL for index reads during writes [Zylos SQLite WAL 2026](https://zylos.ai/research/2026-02-20-sqlite-wal-mode-ai-agent-systems). Matches SIGARCH "separate caches + shared L2" [SIGARCH Multi-Agent Memory 2026](https://arxiv.org/pdf/2604.12034).

### Memory Drift (Dreaming Mechanism)
**Periodic reflection script.** Cron or post-agent trigger. Agent reviews LESSONS/ vs codebase/logs, updates frontmatter (`confidence: 0.8 → 0.3`, `status: deprecated`), links originals [Tian Pan Garbage Collection 2026](https://arxiv.org/pdf/3f7aaf02860909a16aed37a03ac26446b50c8161.pdf) [OpenClaw Dreaming 2026](https://openclawlab.com/en/docs/concepts/memory/). Improves Claude Auto-Dream lossiness [Claude Code Auto-Dream X Posts 2026](https://x.com/openclaw/status/2040998577372021026).

### Access Layer
**Bash CLI first, Python SDK second.** No MCP (token/speed overhead) [HN MCP vs CLI 2026](https://news.ycombinator.com/item?id=47208398).
```
memory write "PostgreSQL chosen" --tags=decision,db --confidence=0.9
memory search "auth"              # rg + frontmatter filter
memory dream                      # Run reflection
```
Docker bind mount: `docker run -v /host/memory-vault:/memory-vault` [Docker Sandboxes 2026](https://www.docker.com/blog/building-ai-teams-docker-sandboxes-agent).

### Pure vs Hybrid Implementation
**Pure (Recommended for take-home):** Markdown + rg/grep + flock. ~250 LOC bash [AgentFS GitHub 2026](https://github.com/desplega-ai/agent-fs).
**Hybrid:** Add SQLite FTS5 index for tag/confidence search. ~400 LOC [echovault benchmarks 86.7% 2026](https://x.com/sibylcap/status/2043017304116810099).

### Comparison to Existing Tools
| Tool | Storage | Concurrency | Drift | Sandbox Fit | Our Edge |
|------|---------|-------------|-------|-------------|----------|
| Claude Code | `~/.claude/` markdown | Weak locks | Auto-Dream (lossy) | Single VM | Multi-VM + better dreaming [ClaudeLab 2026](https://claudelab.net/en/articles/claude-code/claude-md-design-productivity-guide) |
| napkin-ai | Markdown + keyword map | Basic | Manual | Local | Atomic + dreaming [napkin blog 2026](https://michaellivs.com/blog/building-napkin-memory-system-for-agents/) |
| echovault | Markdown + SQLite FTS5 | WAL | None | Local | Adds dreaming + CLI [echovault GitHub 2026](https://github.com/mraza007/echovault) |
| OpenClaw | Files + dreaming | Per-session | REM phases | Sandboxed | Shared across agents [OpenClaw Memory Docs 2026](https://openclawlab.com/en/docs/concepts/memory/) |

### Why This Wins for Replicas
**Developer UX:** Transparent markdown, git-like CLI, editable in Cursor [Fazm Markdown Memory 2026](https://fazm.ai/blog/agent-memory-structured-markdown-not-rag).  
**Opinionated:** Coding agents only — patterned data where FS traversal shines [BSWEN File vs DB 2026](https://docs.bswen.com/blog/2026-03-03-how-to-add-persistent-memory-to-ai-agents-with-markdown/).  
**Clean Code:** Modular bash (~300 LOC), zero deps, stable locking [Docker Bind Mounts 2026](https://andrewlock.net/running-ai-agents-safely-in-a-microvm-using-docker-sandbox/).  
**Fun:** Agents get a "memory OS" that evolves via dreaming
