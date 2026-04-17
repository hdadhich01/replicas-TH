# Setup guide

How to deploy this memory framework across a fleet of agent sandboxes.
Simplest path first, platform specifics below.

---

## The shape

Every agent VM needs three things:

1. **The `memory` CLI** installed on the VM's PATH.
2. **The vault** mounted at a known path (e.g. `/memory-vault`) from a shared volume all VMs see.
3. **Two env vars** set before the agent runs: `MEMORY_VAULT` and `MEMORY_AGENT_ID`.

That's it. Once those are in place, the agent just calls `memory read shared` on boot and `memory write …` as it works.

```
                    ┌─────────────────────────┐
                    │   Shared volume         │
                    │   /shared/memory-vault  │
                    │   (NFS, EFS, bind...)   │
                    └──────────┬──────────────┘
                               │ mounted on every VM at /memory-vault
        ┌──────────────────────┼──────────────────────┐
        │                      │                      │
   ┌────▼────┐            ┌────▼────┐            ┌────▼────┐
   │  VM 1   │            │  VM 2   │            │  VM 3   │
   │ agent-a │            │ agent-b │            │ agent-c │
   │ memory  │            │ memory  │            │ memory  │
   └─────────┘            └─────────┘            └─────────┘
```

---

## Step 1 — install the CLI in the VM image

Bake this into the base image your sandboxes boot from so every VM starts with `memory` already on PATH.

```Dockerfile
# In your agent sandbox Dockerfile
RUN apt-get update && apt-get install -y bash gawk util-linux ripgrep \
 && rm -rf /var/lib/apt/lists/*

# Copy the framework in
COPY memory-framework/ /opt/memory
RUN ln -s /opt/memory/memory /usr/local/bin/memory
```

Or, if you're pulling from a repo at boot time:

```bash
git clone https://github.com/you/replicas-memory /opt/memory
ln -s /opt/memory/memory /usr/local/bin/memory
```

Sanity check: `memory help` runs without errors.

---

## Step 2 — set up the shared volume

Pick the row that matches your platform.

### Docker / Docker Compose (local dev, small deployments)

Create one directory on the host; bind-mount it into every container.

```bash
mkdir -p /srv/memory-vault

docker run --rm \
  -v /srv/memory-vault:/memory-vault \
  -e MEMORY_VAULT=/memory-vault \
  -e MEMORY_AGENT_ID="agent-$(uuidgen)" \
  your-agent-image
```

Compose version:

```yaml
services:
  agent-a:
    image: your-agent-image
    volumes: ["/srv/memory-vault:/memory-vault"]
    environment:
      MEMORY_VAULT: /memory-vault
      MEMORY_AGENT_ID: agent-a

  agent-b:
    image: your-agent-image
    volumes: ["/srv/memory-vault:/memory-vault"]
    environment:
      MEMORY_VAULT: /memory-vault
      MEMORY_AGENT_ID: agent-b
```

`flock` and atomic rename both work on overlayfs + bind mounts, no extra config.

### Kubernetes (production, multi-node)

Use a `ReadWriteMany` PVC backed by NFS, EFS, or CephFS.

```yaml
apiVersion: v1
kind: PersistentVolumeClaim
metadata: { name: memory-vault }
spec:
  accessModes: ["ReadWriteMany"]
  resources: { requests: { storage: 10Gi } }
  storageClassName: nfs   # or efs-sc, or cephfs

---
apiVersion: apps/v1
kind: Deployment
metadata: { name: agent-pool }
spec:
  replicas: 10
  template:
    spec:
      containers:
      - name: agent
        image: your-agent-image
        env:
        - { name: MEMORY_VAULT, value: /memory-vault }
        - name: MEMORY_AGENT_ID
          valueFrom: { fieldRef: { fieldPath: metadata.name } }  # pod name = agent id
        volumeMounts:
        - { name: vault, mountPath: /memory-vault }
      volumes:
      - { name: vault, persistentVolumeClaim: { claimName: memory-vault } }
```

### AWS EFS directly

Mount the EFS filesystem on every VM (classic EC2 or Fargate side-mount) and point `MEMORY_VAULT` at it.

```bash
# on each VM
mkdir -p /memory-vault
mount -t efs -o tls fs-xxxxxx:/ /memory-vault
```

EFS supports NFSv4.1 locking — `flock` works natively.

### Firecracker / microVMs

Use `virtiofs` (or `virtio-9p`) to expose a host directory into each microVM.

```bash
# host
virtiofsd --socket-path=/tmp/vfs.sock --shared-dir=/srv/memory-vault
# guest VM config — attach the vfs.sock as a shared filesystem at /memory-vault
```

Both locking and atomic rename work over virtiofs.

---

## Step 3 — set two env vars, every agent run

The sandbox harness (whatever spawns the agent process in the VM) should set:

```bash
export MEMORY_VAULT=/memory-vault
export MEMORY_AGENT_ID="agent-$(hostname)-$(date +%s)"   # or a harness-assigned UUID
```

`MEMORY_VAULT` tells `memory` where the vault lives.

`MEMORY_AGENT_ID` is this agent's identity inside the shared vault. **Set it explicitly** for ephemeral VMs — if you don't, `memory` generates one on first use and caches it at `~/.config/memory/agent-id`, which is fine for persistent laptops but wasteful for throwaway sandboxes.

Use whatever ID scheme fits your harness:
- Pod name in k8s
- `agent-<task-id>` from your job scheduler
- `agent-<customer>-<n>` for named agents

IDs are just strings — they show up in frontmatter (`author:`) and in the per-agent directory name.

---

## Step 4 — wire `memory` into the agent

Paste [`examples/AGENT_SYSTEM_PROMPT.md`](examples/AGENT_SYSTEM_PROMPT.md) into the agent's system prompt. The short version:

```
On startup: run `memory read shared`.
Before decisions: `memory search <topic>`.
After learning: `memory write "..." --scope shared --tags ... --confidence 0.7`.
End of session: `memory dream apply --apply`.
```

No SDK, no client library. The agent already has a bash tool; it uses the CLI directly.

---

## Step 5 — initialize the vault (once, ever)

First time only. From any VM that can see the mount:

```bash
MEMORY_VAULT=/memory-vault memory init
```

This creates the `shared/`, `agents/`, `.memory/` layout and seeds empty `ARCHITECTURE.md` / `DECISIONS.md`. You can run it again safely — it's idempotent.

Bootstrap the vault with project context by hand-writing into `$MEMORY_VAULT/shared/ARCHITECTURE.md` and `$MEMORY_VAULT/shared/DECISIONS.md`. That's the first thing every agent reads; a good seed pays off across every future session.

---

## Step 6 — periodic dreaming (optional, recommended)

Run pattern-based cleanup nightly to prevent vault rot:

```cron
# crontab on one VM that can see the mount (or a dedicated maintenance job)
0 3 * * * MEMORY_VAULT=/memory-vault /usr/local/bin/memory dream apply --apply >> /var/log/memory-dream.log 2>&1
```

Only one instance needs to run — the per-entry locks keep everything safe if multiple accidentally fire at once.

For LLM-driven review against ground truth, `memory dream prompt` emits a prompt an agent can run. Wire that into whatever cadence you like (end of every long session, weekly, etc.).

---

## Troubleshooting

| Symptom | Likely cause | Fix |
|---|---|---|
| `flock: timed out` after 30s | stuck agent holding a lock | check for hung processes; `rm $MEMORY_VAULT/.memory/locks/<name>` to clear stale lock |
| Writes succeed but `flock no` in `memory status` | `flock(1)` not installed | `apt-get install util-linux` (or equivalent) |
| `search` very slow on a huge vault | no ripgrep, using grep fallback | install `ripgrep`; shows as `ripgrep yes` in status |
| Two agents overwriting each other | mount is on two different filesystems | `mv` is atomic only within one filesystem — mount once, consistently |
| Agent's `author:` field is a fresh UUID every run | `MEMORY_AGENT_ID` not being set by harness | set it explicitly in the VM environment |

---

## Quick smoke test after deployment

SSH into any agent VM and run:

```bash
memory doctor           # deps + env + atomic-write + flock smoke test
memory write "setup smoke test" --tags smoke
memory search smoke     # must find it
```

`memory doctor` is the single best first call — it verifies the CLI is on PATH, required deps are installed, the vault is mounted and writable, atomic rename works on the filesystem, and `flock` actually acquires (the classic NFS-without-NLM trap surfaces here).

From a second VM:

```bash
memory search smoke     # should also find what the first VM wrote
```

If both VMs see the same write, the shared volume is wired correctly and you're done.
