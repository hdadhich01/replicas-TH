Agent Infrastructure Take Home
Founding Engineer @ Replicas
Background
Replicas is a way to run coding agents like CC / Codex in sandboxes.
Our customers often have several running in parallel in separate VMs.
One thing that makes agents stickier and stronger from a product
perspective is long-term memory. Memory that allows agents to have a
high-level understanding of what projects are happening, how the
backend is structured, etc.
In our opinion, memory for agents is genuinely unsolved. Claude Code
recently shipped a memory system in ~/.claude/ that stores markdown
for each session in the form of journal entries. It also added a
dreaming mechanism that reviews and corrects past entries. It is a
very reasonable start, but it’s simply not portable to multiple VMs.
Deliverable
Build a library of lightweight framework for long-term filesystem
memory, designed for sandboxes agents.
- A working library or framework where an agent can write and
recall memories, durable across many sessions and memories.
- A README that covers:
- What is this?
- Design decisions
- How to use it
Storing memory as markdown in a filesystem has proven surprisingly
effective.
- Bash agents are strong on FS traversal
- grep/ripgrep for search
- Markdown is easy to read and write
(Markdown is not required, happy to see your take!)
Problems to think about
- Concurrency: Many agents in parallel, sharing memory. How do you
handle concurrent writers? Are these agents ‘separate’ entities
or the same? Both, somehow?
- Memory Drift: Long-term memory is judged by how much it
hallucinates. How do you clean up old, stale, or wrong memories,
assuming that the agent and its harness has access to correct
information.
- Access: CLI? MCP? A mounted volume? A set of bash tools?
- Scope: A system designed for all agents is probably very bad. Be
opinionated about who should use this and why.
What we’re looking for
- You put a lot of care into developer UX.
- You are clearly very opinionated about who this is for and why.
- You wrote clean, stable, beautiful code.
- You had fun making it :)
Time
Spend no more than a day, no less than 3 hours.
A few focused hours is enough to build something interesting, and we
also do not want to waste your time.
Use whatever tools you’d use on the job - Claude Code, Codex, Cursor,
whatever gets the highest quality output fastest.
And remember, the goal of this is to see how you work and if we’d work
well together!