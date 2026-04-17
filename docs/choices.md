Research

Off the bat:
Targeting coding agents (im most familiar w these)
Multiple VMs, shared memory arch
Mounted FS makes sense to me, bind with NFS like EFS or whatever native to vm infra
Keep it simple, reminiscent of how coding agents - FS/bash/CLI everything on device
No vector db or python library jazz

Problems ik about:
People complain about CC auto dreaming
Skimmed arch briefly
CC tries to compress old history
CC gets dumber though, not good at it
Maybe not doing logically but rather by individual session
Sessions have no link / relation / eyes for each other

Ok i fed this all into scira.ai:
Looked for recent advancement / discussion on X/HN for memory arch for agents
Found a recent paper 
Compare mem to ground-truth
I think i would run periodically (cron/after each agent?)
Update some metadata i will store to be smart about updates
Opposed to CC auto dreaming

Storage - found something called SQLite WAL
Faster performance? (not sure but it’s FS based
Dug deeper
Ripgrep is fast but this makes it faster at scale
Serves like an index, recent projects are using
Honestly buying the hype and recent usage in repos
Maybe make optional?

Access: yeah mcp more tokens / speed, cli is adjacent to what CC/Codex use alr