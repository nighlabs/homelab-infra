# Architecture — self-hosted inference stack

A two-tier design: everything GPU-bound runs **natively on a Mac Studio** (the
only place it gets Metal), and everything else runs on a **Flatcar + k3s
Kubernetes cluster** as VMs on the existing Proxmox HA cluster. The two tiers
talk over the LAN using OpenAI-compatible HTTP.

This document describes the system **as designed and, where it exists, as
built** — present tense, no history. The reasoning behind each choice, with the
alternatives rejected, is in [`decisions/`](decisions/README.md) (linked inline
as ADR-NNNN). What was done when, with the evidence, is in
[`worklog.md`](worklog.md). Where a section describes something not yet built,
it says so.

---

## 1. Topology

```
clients / agents
      │
      ▼
┌─ Kubernetes tier — Flatcar + k3s, VMs on Proxmox HA (no GPU) ──────────────
│  nc-prod: 1 tainted CP + 3 workers      testnode: 1 all-in-one node
│  datastore: SQLite via kine (no etcd)   HA: Proxmox restarts the VM
│  CNI: Calico, eBPF dataplane, BGP-routed pods (no encap), no kube-proxy
│  LB IPs: Calico LoadBalancer IPAM, advertised over BGP to pfSense (FRR)
│  ingress: NGINX Gateway Fabric (Gateway API), one shared Gateway
│  certs: cert-manager, Let's Encrypt DNS-01 wildcard, HTTPS on the Gateway
│  secrets: External Secrets Operator, from 1Password
│  planned: Postgres · Redis · Qdrant · LiteLLM · RAG/agent · Open WebUI · OTel
│  storage: ceph-csi → the existing Proxmox Ceph (RBD + CephFS)
│  provisioning: Ansible    delivery: Flux, from a cosign-signed OCI artifact
└─ LAN — segmented VLAN; firewall scopes :8080 to the cluster ────────────────
      │
      ▼
┌─ Mac Studio (256 GB) — native, Metal ──────────────────────────────────────
│  llama-swap  (one stable endpoint :8080)
│    warm group (swap:false, no TTL) : agent · embedding · reranker
│    experiments (swap:true, TTL)    : models being tried out
│  backend per model : vllm-mlx (continuous batching on Metal)
└────────────────────────────────────────────────────────────────────────────
```

**Why this split:** Metal can't be passed through to a container or VM, so
inference must run natively on the host ([ADR-0001](decisions/0001-native-inference-on-the-mac.md)).
Everything that *isn't* inference — routing, storage, app code, UI,
observability — has no such constraint and belongs in Kubernetes, where it's
reproducible and isolated. The two tiers meet at a single HTTP boundary.

**What exists:** two clusters, `testnode` and `nc-prod`, with everything up to and
including secrets and storage. No workloads run on them yet, and the Mac tier is
designed but not automated. See §7.

---

## 2. Tier 1 — Mac Studio inference node

*Status: designed; not yet automated. The Ansible role for the Mac is future
work ([ADR-0007](decisions/0007-ansible-not-terraform.md) gives Ansible the Mac
as well as the VMs).*

### 2.1 Turn macOS into a server

macOS has no official "server mode", but four layers make it behave like one.
The acid test: an unattended `sudo reboot` that comes back fully reachable with
no monitor, keyboard, or person present.

**Never sleep**
```bash
sudo pmset -a sleep 0 displaysleep 0 disablesleep 1 powernap 0 womp 1
# womp 1 = wake on network; powernap 0 = no background wake churn
```

**Auto-login** (so a GUI session exists on boot — Metal is most reliable with an
active WindowServer session): System Settings → Users & Groups → automatic login
for the service user. **FileVault blocks auto-login.** Decide deliberately:
disable FileVault and unattended reboot after a power cut works; keep it and
every cold boot needs a manual unlock. For an inference box on a private
network the usual call is to disable it; if the data on disk matters, keep it
and accept the manual unlock.

**Remote management**
```bash
sudo systemsetup -setremotelogin on        # SSH
# Enable Screen Sharing in Settings → General → Sharing for the rare GUI task
```

**Trim background services** (each frees unified memory and stops disk/CPU
churn): disable Spotlight (`sudo mdutil -a -i off`); turn off Siri, iCloud sync,
Photos analysis, Time Machine (or at least local snapshots), Handoff,
Notifications; Accessibility → Reduce Motion + Reduce Transparency; strip Login
Items; consider a dedicated low-privilege macOS user that owns the whole stack.

**Run the stack under launchd**, not a terminal left open. Because Metal wants
the logged-in session, inference runs as a **LaunchAgent** in the auto-login
user's session (not a system LaunchDaemon). The `iogpu` sysctl below *is* a good
fit for a LaunchDaemon since it's a kernel tunable.

```xml
<!-- ~/Library/LaunchAgents/local.llama-swap.plist -->
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>local.llama-swap</string>
  <key>ProgramArguments</key>
  <array>
    <string>/opt/homebrew/bin/llama-swap</string>
    <string>--config</string><string>/Users/svc/llama-swap.yaml</string>
    <string>--listen</string><string>0.0.0.0:8080</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
</dict></plist>
```
Load with `launchctl load ~/Library/LaunchAgents/local.llama-swap.plist`.

### 2.2 Unlock the memory

By default macOS lets the GPU wire ~75% of unified memory on machines above
36 GB — roughly **192 GB** of 256. Raise it so big models and several resident
models fit, but leave real headroom for the OS and the non-wired parts of each
model process.

```bash
# 224 GB to the GPU, ~32 GB left for macOS + overhead. Tune to taste.
sudo sysctl iogpu.wired_limit_mb=229376
sysctl iogpu.wired_limit_mb                # verify
```

Persist it (it resets to `0` on reboot) via `/etc/sysctl.conf` or a
LaunchDaemon running the `sysctl` at load. Don't go to 100% — too little for the
OS causes beachballs, hard locks, or a reset. Start conservative (32 GB free)
and tighten only after confirming stability under load.

### 2.3 The inference layer: vllm-mlx behind llama-swap

[ADR-0002](decisions/0002-vllm-mlx-behind-llama-swap.md).

- **vllm-mlx** (or the official **vllm-metal** plugin) is the per-model engine:
  continuous batching + paged KV cache on Metal, OpenAI-compatible. This is what
  scales under concurrent agents/RAG, unlike Ollama's sequential queue.
- **llama-swap** sits in front as a single stable endpoint and manages process
  lifecycle: starts a model's backend on first request, health-checks it,
  unloads idle models after a TTL.

The model set is **warm core + swappable experiments**:

```yaml
# llama-swap.yaml — field names are illustrative; verify against the pinned
# llama-swap version, the schema moves fast.
healthCheckTimeout: 300          # multi-GB loads need time before first proxy

groups:
  warm:                          # core stack — always available, never evicted
    swap: false                  # members coexist, no unloading each other
    members: [agent, embed, rerank]
  experiments:                   # the "playing around" tail
    swap: true                   # only one of these loaded at a time

models:
  agent:
    cmd: >
      vllm-mlx serve mlx-community/Qwen3.5-32B-Instruct-4bit
      --port ${PORT} --continuous-batching
    ttl: 0                       # 0 = never auto-unload
  embed:
    cmd: vllm-mlx serve mlx-community/bge-m3 --port ${PORT}
    ttl: 0                       # keep warm — never cold-start mid-retrieval
  rerank:
    cmd: vllm-mlx serve mlx-community/bge-reranker-v2-m3 --port ${PORT}
    ttl: 0

  llama-70b:
    cmd: >
      vllm-mlx serve mlx-community/Llama-3.3-70B-Instruct-4bit
      --port ${PORT} --continuous-batching
    ttl: 1800                    # unload 30 min after last use
  some-experiment:
    cmd: vllm-mlx serve mlx-community/whatever-you-pull --port ${PORT}
    ttl: 900
```

**Never swap the core.** The agent/chat model, the embedding model, and a
reranker live in the `warm` group with `ttl: 0` so retrieval and agent loops
never pay a cold start. Everything being tried out goes in `experiments` with a
TTL so it frees memory on its own. With 256 GB there is room to keep a 70B-class
model plus the embedding/rerank pair warm and still swap experiments underneath.

### 2.4 Storage

All weights on the Mac's local SSD (fast load), in **one** Hugging Face cache so
multi-GB files aren't duplicated: `export HF_HOME=/Users/svc/models` (set in
the LaunchAgent env too). This single-cache discipline matters more than the
RAM suggests — disk fills faster than memory here.

---

## 3. Tier 2 — Kubernetes cluster (everything non-GPU)

### 3.1 Cluster shape

[ADR-0003](decisions/0003-k3s.md), [ADR-0004](decisions/0004-cluster-shape-kine-single-cp-proxmox-ha.md).

- **Host layer:** VMs on the existing 3-host Proxmox HA cluster, on
  shared/replicated Ceph. A node with `ha: true` floats: it live-migrates off a
  host in maintenance, restarts elsewhere if its host dies, and prefers its home
  host (`pve_host`) otherwise
  ([ADR-0045](decisions/0045-floating-vms-with-a-preferred-home-host.md)).
- **Node layout:** `nc-prod` has 1 dedicated control-plane node (small, 2 vCPU /
  6 GB, **tainted** so only privileged controllers run on it) + 3 workers sized for the
  workload set (RAM-heavy for Qdrant/Postgres), each with a different home host.
  `testnode` is a single untainted `all-in-one` node that gets every change first.
  Node roles, sizes and identity come from `ansible/inventory/nodes.yml`.
- **Distribution:** **k3s** `v1.36.x` (single binary, SQLite datastore).
- **Datastore:** embedded **SQLite via kine** — no etcd. A single control-plane
  node; availability comes from the Proxmox layer, not an etcd quorum.

**k3s server config** — rendered by Ansible into Ignition as
`/etc/rancher/k3s/config.yaml` (`ansible/roles/flatcar_vm/templates/k3s-config.yaml.j2`):

```yaml
flannel-backend: none           # Calico is the CNI
disable-network-policy: true    # …and the NetworkPolicy enforcer (this only
                                #    turns off k3s's kube-router controller)
disable-kube-proxy: true        # Calico's eBPF dataplane handles Services (§4.3)
disable:
  - traefik                     #   → NGINX Gateway Fabric
  - servicelb                   #   → Calico BGP (no MetalLB)
  - local-storage               #   → ceph-csi
disable-helm-controller: true   # Flux owns Helm
cluster-cidr: 10.42.0.0/16      # pinned explicitly; Calico's IPPool must match
service-cidr: 10.43.0.0/16
secrets-encryption: true        # aescbc at rest, on from boot 1
node-ip: <eth0/DMZ ip>          # never the Ceph NIC
advertise-address: <eth0/DMZ ip>
tls-san: [<eth0 ip>, <hostname>, <per-cluster extras>]
token: <per-cluster server token, from 1Password>
agent-token: <per-cluster agent token>   # what workers join with
# node-taint: control-plane=true:NoSchedule   (control-plane role only)
```

**CoreDNS** and **metrics-server** stay; Flux sets CoreDNS to two copies, one on an
all-in-one cluster. There is **no kube-proxy** — Calico's
eBPF dataplane replaces it ([ADR-0024](decisions/0024-calico-ebpf-dataplane-no-kube-proxy.md)).
Workers get only the server URL, the agent token and their `node-ip`
(`k3s-agent-config.yaml.j2`), and run `k3s-agent.service`. The agent token can't
join a server; the server token, effectively cluster-admin, never leaves the
control plane ([ADR-0047](decisions/0047-separate-k3s-agent-token.md)).

The k3s datastore, embedded containerd and image cache live on a separate
**data disk mounted at `/var/lib/rancher`** — k3s's *default* data-dir root, so
k3s runs stock with no `data-dir` override (an override broke
`k3s secrets-encrypt` and other tooling that assumes the default).

### 3.2 Availability & datastore durability

- **Control-plane HA = Proxmox HA**, not k8s multi-master. If the host dies,
  Proxmox restarts the CP VM on a surviving host; workloads on the agents keep
  running through the brief blip.
- **Upgrades:** while the cluster is disposable, re-provision at the target
  version rather than upgrading in place ([ADR-0019](decisions/0019-k3s-1.36-calico-3.32.1-version-pair.md)).
  Once there's state: snapshot the CP VM → upgrade k3s → verify (or roll back).
  A single-server k3s upgrade is a sub-minute *control-plane* blip, not cluster
  downtime.
- **Patch updates are unattended**: k3s arrives as a Flatcar sysext and
  `systemd-sysupdate` pulls patch releases within the pinned minor on its own
  (proven live; see the worklog). The version in `group_vars` is the **seed**
  for a fresh node, not what a long-running node runs.
- **Datastore durability:** the SQLite DB lives on replicated Ceph. Litestream
  for continuous offsite point-in-time backup is an option, not yet added.
- *Not* dqlite/rqlite: kine needs a single writer with strictly +1 revisions.

### 3.3 Node OS and provisioning

[ADR-0005](decisions/0005-flatcar-k3s-sysext-ignition-config-drive.md),
[ADR-0017](decisions/0017-static-addressing-no-dhcp.md),
[ADR-0025](decisions/0025-destroy-ignition-snippet-after-first-boot.md).

- **Flatcar Container Linux**, provisioned by **Ignition** — no PXE, no
  Ignition server. Each node's Ignition is delivered as the cloud-init
  **config-drive user-data** (`--cicustom "user=<storage>:snippets/<node>.ign"`),
  which the proxmoxve image's OEM reads as its Ignition source. The Proxmox
  cloud-init GUI fields are inert; **everything** — identity, keys, networking,
  the k3s config — is in the Ignition.
- **k3s via the Flatcar k3s sysext** (`flatcar/sysext-bakery`), not a binary in
  `/opt/bin`: immutable, updated by `systemd-sysupdate`, Renovate-trackable.
  The sysext image is downloaded on first boot by a systemd unit, *not* fetched
  by Ignition — the initramfs has no network here (see the rule in
  `ansible/CLAUDE.md`).
- **Static addressing, no DHCP anywhere.** Two NICs per node, both configured
  by `systemd-networkd` units in Ignition, matched by **MAC address** that
  Ansible pins at VM creation. `eth0` is the DMZ/cluster network; `eth1` is the
  Ceph public VLAN at MTU 8996 with no default route (§4.1).
- **The Ignition snippet is destroyed after first boot.** It embeds the k3s
  join token and Ignition reads it exactly once; `provision-nodes.yml` waits for
  SSH, detaches `cicustom`, then deletes the file — in that order.
- **Auto-updates:** nodes download Flatcar updates and k3s patches themselves, and
  **kured** reboots them: drained, one at a time, 3-6 AM Eastern, `testnode` any night
  and `nc-prod` on Sundays. `locksmithd`, Flatcar's own rebooter, is masked
  ([ADR-0030](decisions/0030-flatcar-os-update-policy.md)).

### 3.4 Provisioning — Ansible

[ADR-0007](decisions/0007-ansible-not-terraform.md). **No Terraform.**

Ansible owns VM provisioning (and, later, the Mac). It is **stateless** — it
queries Proxmox for live state rather than persisting a state file — which is
what kills Terraform's state-secret problem. `ansible/site.yml` runs four plays
in dependency order:

| Play | Does |
|---|---|
| `build-template.yml` | download the Flatcar proxmoxve image → import → convert to template (idempotent) |
| `provision-nodes.yml` | per node: render Butane with Jinja2 from the node map → `butane --strict` → upload the `.ign` snippet (SSH) → clone the template, pin MACs, attach disk + `cicustom` (API) → boot → wait for SSH → destroy the snippet |
| `bootstrap-cluster.yml` | per cluster: wait for k3s `/readyz`, fetch + rewrite the kubeconfig, seed the `cluster-topology`, platform and ESO-token Secrets, prime Calico's CRDs, the tigera-operator release and the BGP CRs, wait for Ready |
| `flux-bootstrap.yml` | on a new cluster, install the flux-operator and a sync-less `FluxInstance` from `gitops/flux/`; seed the `OCIRepository` + root `Kustomization`, wait for the tiers to go Ready |

- **Auth:** a scoped `ansible@pve` API token (never `root@pam`) for the VM
  lifecycle, plus a `provisioner` SSH user with sudo scoped to `qm` and the
  snippet-dir repair — the snippet upload/delete is a file operation with no
  API. Setup in `ansible/README.md`.
- **Secrets** come from 1Password at run time, via the `op` CLI; on a
  workstation there is no stored token at all (§3.6).
- **Rebuild:** delete the VM, re-run the play, and the same MAC + IP + hostname
  + k3s come back; Flux then repopulates the cluster. The source of truth is the
  node map + Proxmox queried live, not a state file.
- **pfSense is a render target:** `render-frr-config.yml` generates the FRR
  config and firewall-alias members from the same node map; delivery is a paste
  (pfSense CE has no API). Runbook: [`pfsense-frr-bgp-setup.md`](pfsense-frr-bgp-setup.md).

### 3.5 Persistent storage — ceph-csi against the existing Proxmox Ceph

[ADR-0006](decisions/0006-ceph-csi-external-proxmox-ceph.md) · [ADR-0031](decisions/0031-ceph-csi-operator-vendored-manifests-not-helm.md) · [ADR-0044](decisions/0044-per-cluster-ceph-pool-group-and-users.md) · Ceph-side runbook: [`proxmox-ceph-k8s-setup.md`](proxmox-ceph-k8s-setup.md).

- Reuse the **Proxmox Ceph** cluster; never a second Ceph inside k8s. That
  cluster serves live production VM storage today — any change to it (mons,
  networks, pools) affects existing workloads.
- Deploy via the **ceph-csi-operator** pointed at the external cluster. Three
  StorageClasses: **`ceph-rbd`** (RWO block, the default); **`ceph-rbd-retain`**,
  the same but the volume outlives its PVC, for data that would hurt to lose;
  **`cephfs`** (RWX) for shared file access.
- RBD volumes aren't node-bound: a dead worker → the pod reschedules and the
  volume re-attaches on a healthy node. Enable Non-Graceful Node Shutdown (the
  `out-of-service` taint) so RBD detaches from a hard-failed node.
- **On the Ceph side, per cluster:** a dedicated RBD pool (`k8s-<cluster>-rbd`)
  that PVE does not know about, so Proxmox can never place VM disks in it; RWX joins PVE's
  **existing** CephFS under its own subvolumegroup (`/volumes/k8s-<cluster>`) rather than
  adding a second filesystem, which would need a second *active* MDS. Two
  cephx users, one per driver: `client.k8s-<cluster>-cephfs` needs `mgr "allow rw"`
  (subvolume ops go through the mgr `volumes` module) and splitting keeps that
  off the RBD credential. RBD keys
  cannot reach another cluster's volumes; CephFS keys are separated by path
  only (ADR-0044). Created once per cluster, by hand, from a rendered script —
  [`proxmox-ceph-k8s-setup.md`](proxmox-ceph-k8s-setup.md).
- **`imageFeatures: layering` only.** krbd supports neither `object-map`,
  `fast-diff` nor `deep-flatten`; an image created with them fails at *attach*
  on the node, not at PVC creation.
- **Delivered as vendored manifests, not a HelmRelease** — forced, not
  preferred: two of the chart's CRD templates are each ~2× the client-side
  apply limit and it has no toggle to skip them (ADR-0031). CRDs live in the
  `crds/` tier, the third occupant.
- **Upgrade order:** confirm version overlap → upgrade Proxmox Ceph (mons → mgr
  → OSDs, `require-osd-release`) → upgrade ceph-csi via the operator → test a
  PVC.

### 3.6 Secrets

[ADR-0034](decisions/0034-secrets-store-1password.md),
[ADR-0038](decisions/0038-three-vaults-platform-secrets-seed-and-sync.md),
[ADR-0033](decisions/0033-secrets-fact-broker.md),
[ADR-0021](decisions/0021-topology-blinding-postbuild-substitution.md).

**1Password (cloud-hosted)** is the durable store for everything. The split is
about *who reads it, when*:

| Tier | Example | Mechanism |
|---|---|---|
| **Control-node credentials** | Proxmox API token, k3s join token, FRR password | **1Password, read at run time** via the `op` CLI — one `op item get` per item, values as labelled fields on it |
| **Bootstrap secrets** | needed before ESO exists | Ansible-seeded `Secret` at bootstrap, from 1Password |
| **Platform secrets** | Cloudflare DNS-01 token, cephx keys | bootstrap secrets that keep rotating: Ansible **seeds** them, then ESO **keeps them current** with `creationPolicy: Merge`, both from the cluster's `homelab-platform-<cluster>` vault |
| **Runtime app secrets** | app passwords, API keys | **External Secrets Operator + the 1Password SDK provider** — no in-cluster server — from the cluster's `homelab-apps-<cluster>` vault |
| **Topology (blinding only)** | BGP peer IP/ASN, LB range, node IPs | `${var}` placeholders in Git, substituted by Flux from the Ansible-seeded `cluster-topology` Secret |

- **There is no `vault.yml`.** Nothing secret lives in the repo directory in
  any form, including ciphertext. The secret manifest is `ansible/SECRETS.md`.
- **On the control node there is no secret zero at all.** `op` authenticates
  against the local 1Password app (Touch ID), so no token is stored on disk or
  in a keychain. A scoped read-only **service account** is used only where no
  app can run: CI, a Linux control node, and ESO in-cluster. ⚠ A service
  account's vault grants are **immutable** — they are decided at creation and
  cannot be widened later.
- **One indirection layer.** `inventory/group_vars/all/vars.yml` is the only
  file that indexes the store; everything else consumes brokered variables, and
  questions about which secrets *exist* go to a separate, safe-to-log
  `secret_names` fact (ADR-0033).
- **Datastore at rest:** k3s `secrets-encryption` (aescbc) from boot 1. A
  KMS-as-KEK upgrade is possible later, traded against a cold-start dependency.
- **ESO does NOT sit below cert-manager.** The 1Password SDK provider runs no
  in-cluster server and needs no certificate, so that edge no longer exists;
  ESO's earliest position is *immediately after Calico* (CRDs Established, pod
  networking, egress to the vendor API via pod→node NAT, and its own
  Ansible-seeded token Secret). Its admission-webhook certs come from its own
  bundled `cert-controller`. ⚠ Under Bitwarden the SDK Server *did* need a
  cert-manager certificate — that is where the old rule came from; don't
  reintroduce it from memory. Anything needed before ESO exists is still
  Ansible-seeded at bootstrap, because ESO is not yet running, not because of a
  certificate. Certificates are issued by **DNS-01** (ADR-0013), which solves
  with no inbound path, so no Gateway and no LoadBalancer IP are involved —
  those are what *serving* the wildcard needs.
- **`cluster-topology` is Ansible-seeded permanently on separate
  grounds**: Flux evaluates `postBuild.substituteFrom` at build time for the
  `infrastructure` tier, and kustomize-controller applies a tier in one pass
  with no intra-tier ordering, so a Secret produced by a controller inside that
  tier can never be a substitution source for it — and Calico is Ansible-primed
  from the same values before Flux exists (ADR-0016). *Cluster-bound ≠
  ESO-managed.*
- **Three vaults, split by who reads them:** `homelab-infra` (control node
  only, fleet-wide), `homelab-platform-<cluster>` (control node **and** that
  cluster's ESO) and `homelab-apps-<cluster>` (that cluster's ESO only). One
  ESO service account per cluster, granted exactly its two vaults, asserted
  before the token is seeded. A cluster compromise must not reach the Proxmox
  token or another cluster's secrets, and under 1Password that is structural
  rather than a matter of discipline: a store names exactly one vault, and the
  grant decides which. In-cluster, the platform store accepts only the
  `cert-manager` and `ceph-csi` namespaces.
- **Undefined `${var}` substitutes to the empty string and reconciles green.**
  The kustomize-controller feature gate `StrictPostBuildSubstitutions=true` is
  mandatory: set in `gitops/flux/fluxinstance.yaml` and asserted by
  `flux-bootstrap.yml`.
- **SOPS/age only where substitution can't go** (whole blocks/lists, or values
  needed at kustomize-*build* time). Not used yet.

### 3.7 GitOps — Flux

[ADR-0008](decisions/0008-flux-via-flux-operator.md),
[ADR-0028](decisions/0028-gitops-delivery-signed-oci-syncless-fluxinstance.md),
[ADR-0016](decisions/0016-calico-ansible-primes-flux-adopts.md),
[ADR-0049](decisions/0049-flux-manages-its-own-install.md).

- **Flux `2.10.x`**, installed by the **Flux Operator** (version in `gitops/flux/ocirepository.yaml`).
  Ansible installs both as the last provisioning step, and Flux then manages them
  itself from `gitops/flux/`. Flux patches install themselves; operator upgrades and
  Flux minors arrive through Git like everything else.
- **The source is a cosign-signed OCI artifact, not the Git branch.** CI
  (`.github/workflows/gitops-artifact.yml`) builds `gitops/` into
  `oci://ghcr.io/nighlabs/homelab-infra/gitops` and signs it keyless via the
  GitHub Actions OIDC identity. An `OCIRepository` with `spec.verify` +
  `matchOIDCIdentity` refuses anything not signed by that workflow running on
  `main`. **Pushing to `main` reaches the cluster only after CI has signed it.**
  `testnode` follows the tag `latest`; `nc-prod` follows `stable`, which moves only when someone runs the
  `gitops-promote` workflow
  ([ADR-0041](decisions/0041-renovate-for-pins-dependabot-for-python.md)).
- **The `FluxInstance` is sync-less** (`spec.sync` can't express `verify`).
  Ansible seeds the `OCIRepository` + root `Kustomization`, both committed
  *inside* the path the root reconciles (`gitops/deployment/<cluster>/`), so
  Flux adopts and then drift-corrects them.
- **Layout — four tiers**, reconciled in `dependsOn` order, plus `flux`, which
  stands alone (see `gitops/CLAUDE.md`):

  ```
  gitops/deployment/<cluster>/  Flux entrypoints: source.yaml, sync.yaml, one file per tier
  gitops/flux/                  Flux's own install: operator release, FluxInstance (never pruned)
  gitops/crds/                  CRDs that must be Established before controllers (vendored: Calico, Gateway API, ceph-csi)
  gitops/infrastructure/        controllers: calico, calico-bgp, nginx-gateway-fabric, cert-manager, ceph-csi, external-secrets
  gitops/infrastructure-config/ their custom resources: issuers + certificate, StorageClasses, secret stores
  gitops/apps/<cluster>/        that cluster's list of workloads, from gitops/apps/base/<app>/ (none yet)
  ```
  The artifact root is `gitops/` itself, so paths inside are artifact-relative
  (`./infrastructure`, not `./gitops/infrastructure`).
- **Controllers that can take over the cluster run on the control plane**, not on
  workers: Flux, tigera-operator, cert-manager, External Secrets, the NGINX Gateway
  Fabric controller and the ceph-csi operator
  ([ADR-0048](decisions/0048-privileged-controllers-on-the-control-plane.md)).
- **"Ansible primes, Flux adopts."** Flux's own pods need a CNI, but the CNI is
  Flux-managed — so Ansible installs Calico once from the *same committed
  definition* (one `values.yaml`, one vendored CRD file, the same BGP
  manifests), and Flux's first reconcile is an adoption with no diff. The
  dual-applied set is deliberately small: Calico's values, the CRDs, the BGP CRs,
  the Flux root and Flux's own install. Everything else is Flux-only.

### 3.8 Workloads (the non-GPU tier)

*Status: none deployed yet.* Each is a normal Deployment/StatefulSet, delivered
by Flux from `gitops/apps/`.

| Component | Role | Notes |
|---|---|---|
| **LiteLLM gateway** | One OpenAI-compatible endpoint for the whole stack | Routes by model name to the Mac's llama-swap **and** cloud providers; virtual keys, spend tracking, fallbacks |
| **Postgres** | LiteLLM's backing store (+ app data) | StatefulSet + `ceph-rbd` PVC |
| **Redis** | Cache, queues, rate-limit state | |
| **Qdrant** (or pgvector) | Vector store for RAG | StatefulSet + `ceph-rbd` PVC |
| **RAG / agent orchestrator** | App logic | Calls LiteLLM, not the Mac directly |
| **Open WebUI** | Chat front-end | Points at LiteLLM |
| **OTel Collector / Alloy** | Ships metrics + logs to a managed backend | Out-of-band; OTLP-swappable (§8) |
| **Gateway + cert-manager** | TLS, routing | §4.5–4.6 |

**LiteLLM is a router, not a loader.** It dispatches requests; the actual
load/unload of weights is llama-swap's job on the Mac. LiteLLM's `/model/new`
only edits the routing table — it never frees Mac memory.

```yaml
model_list:
  - model_name: agent
    litellm_params:
      model: openai/agent                       # name llama-swap serves
      api_base: http://mac-studio.lan:8080/v1
      api_key: "dummy"
  - model_name: embed
    litellm_params:
      model: openai/embed
      api_base: http://mac-studio.lan:8080/v1
      api_key: "dummy"
  - model_name: gpt-cloud                        # mix in cloud freely
    litellm_params:
      model: anthropic/claude-...
```

---

## 4. Networking

### 4.1 Networks, by role

Real subnets, VLAN tags, bridge names and addresses are **not in Git** — they
live in 1Password and reach the repo only as `{{ secrets.* }}` references and `${var}`
placeholders. By role:

| Network | Carries | Where |
|---|---|---|
| **DMZ / k3s cluster network** | node `eth0`: SSH, k3s API, pod and service traffic, BGP peering with pfSense | a dedicated VLAN on the 1Gb bond |
| **Ceph public network** | node `eth1`: ceph-csi → mons + all client I/O. The **only** Ceph network a k3s node ever touches | a dedicated VLAN on the jumbo (`mtu 8996`) bond |
| **Ceph cluster network** | OSD-to-OSD replication only, never client-facing | **untagged/native on that same jumbo bond** — so an untagged `eth1` silently lands on replication traffic; the VLAN tag is what keeps clients on the right one |
| **Management** | general/management only; Ceph doesn't use it | a separate 1Gb bond |
| **LoadBalancer range** | Calico-assigned Service IPs, one `/24` per cluster | **routed-only** — attached to no interface anywhere, learned by pfSense over BGP |

`eth1` has no default route and MTU 8996 set explicitly at both the Proxmox
NIC and the networkd unit (a silent fallback to 1500 defeats the point).

### 4.2 Address plan

[ADR-0011](decisions/0011-cluster-cidrs-never-cgnat.md),
[ADR-0026](decisions/0026-per-cluster-derivation-from-index.md).

- **Never CGNAT (`100.64.0.0/10`)** for any cluster CIDR — Tailscale routes the
  whole `/10` and Cloudflare reserves chunks of it.
- **Cluster CIDRs in `10.0.0.0/8`**, pinned explicitly: pods `10.42.0.0/16`,
  services `10.43.0.0/16`. Calico's IPPool must equal `cluster-cidr`
  (asserted at bootstrap).
- **Everything host-shaped derives from one number.** A node declares
  `node_number`; its DMZ IP, Ceph IP, both MACs and its vmid fall out of it. A
  cluster declares `index`; its ASN (`64600 + index`) and LB range
  (`<lb_range_base>.<index>.0/24`) fall out of that. `node_number` and hostname
  uniqueness is global across clusters (shared subnets, shared vmid space).

### 4.3 CNI and dataplane — Calico, eBPF, BGP-routed

[ADR-0010](decisions/0010-calico-over-cilium.md),
[ADR-0018](decisions/0018-calico-bgp-replaces-metallb.md),
[ADR-0024](decisions/0024-calico-ebpf-dataplane-no-kube-proxy.md),
[ADR-0019](decisions/0019-k3s-1.36-calico-3.32.1-version-pair.md).

- **Calico `v3.32.4`** via the tigera-operator chart, configured from one
  `values.yaml` (`gitops/infrastructure/calico/`).
- **eBPF dataplane (`linuxDataplane: BPF`), kube-proxy removed.** The reason is
  **source-IP preservation** under `externalTrafficPolicy: Cluster`, not
  throughput. DSR is deliberately off (default `Tunnel` mode).
- **BGP is the pod dataplane** (`bgp: Enabled`, `encapsulation: None`). All
  nodes share the DMZ subnet, so Calico's default node-to-node mesh (iBGP,
  one ASN per cluster) distributes pod CIDRs with no `BGPPeer` needed. The pfSense
  peer exists only for LoadBalancer advertisement.
- `natOutgoing: Enabled` — pod egress is SNAT'd to the node IP because nothing
  outside has a route back to the pod CIDR. That is route hygiene, not
  enforcement; real isolation is Calico `GlobalNetworkPolicy` /
  `ClusterNetworkPolicy` (never the deprecated AdminNetworkPolicy path).
- Node address autodetection is pinned to `NodeInternalIP` (= `eth0`), so
  Calico can never land on the Ceph NIC and no subnet appears in Git.
- Calico's CRDs are vendored under `gitops/crds/` and server-side applied,
  because v3.32 moved them out of the chart and three exceed the client-side
  apply limit ([ADR-0020](decisions/0020-crd-tier-vendored-server-side-apply.md)).

### 4.4 LoadBalancer IPs — Calico LB IPAM + BGP to pfSense

[ADR-0018](decisions/0018-calico-bgp-replaces-metallb.md),
[ADR-0022](decisions/0022-pfsense-frr-raw-config-explicit-neighbors.md),
[ADR-0023](decisions/0023-rfc8212-real-policy-le32.md). **No MetalLB.**

- **Allocation:** an `IPPool` with `allowedUses: [LoadBalancer]` over the
  cluster's `/24`; Calico's kube-controllers assigns every LoadBalancer Service
  an address (`assignIPs: AllServices` — revisit if a second LB IPAM provider
  is ever added). This needs kube-controllers to read `ipamconfigs`, which
  the operator's own ClusterRole grants from Calico v3.32.1; **v3.32.0 didn't**
  ([#12890](https://github.com/projectcalico/calico/issues/12890)), and IPs
  then sit `pending` forever while BGP looks healthy.
- **Advertisement:** `BGPConfiguration.spec.serviceLoadBalancerIPs` + one global
  `BGPPeer` to pfSense (eBGP: cluster ASN `64600 + index` ↔ pfSense `64512`). A
  `BGPFilter` exports **only the LB range** with an explicit catch-all `Reject`
  (Calico's default for unmatched routes is *Accept*), so pfSense never learns
  the pod CIDR.
- **pfSense/FRR side:** generated raw config with explicit `neighbor` lines
  per node in a per-cluster peer group; RFC 8212 satisfied by real prefix lists
  (`<CLUSTER>-IN permit <lb_range> le 32`, `-OUT deny any`) rather than
  disabled; `maximum-paths 8` for ECMP across nodes; `timers bgp 3 9` (BFD
  isn't available — open-source Calico doesn't implement it). The inbound prefix
  list is an **independent** control: the `BGPFilter` is enforced by the device
  we'd be guarding against misconfiguring.
- **`le 32` is load-bearing:** `Cluster`-policy Services advertise the whole
  block, `Local` ones a `/32` each; without `le 32` the latter establish a
  healthy session and blackhole.
- **Session state proves nothing.** RFC 8212 refusal and a missing `le 32`
  both look like `Established` with nothing flowing. The test is allocation
  (`EXTERNAL-IP` leaves `pending`) then reachability from another segment.
- Firewall: BGP (TCP/179) from an alias of node addresses to the firewall
  itself; the LB **supernet** sits in the "internal networks" alias so LB
  reachability fails closed. Runbook: [`pfsense-frr-bgp-setup.md`](pfsense-frr-bgp-setup.md).

### 4.5 Ingress / Gateway

[ADR-0013](decisions/0013-ingress-certs-dns-external-access.md).
**Gateway API via NGINX Gateway Fabric** (`gitops/infrastructure/nginx-gateway-fabric/`)
— cert-manager and external-dns both speak Gateway API. One shared `Gateway`
(namespace `nginx-gateway`, routes attach from any namespace); NGF 2.x
provisions its data plane **per Gateway**, so that object is what creates the
nginx Deployment + LoadBalancer Service. The data plane runs two pods on
different nodes; single-node clusters patch that to one. The Service gets its IP from Calico
(§4.4) and uses `externalTrafficPolicy: Cluster` — under eBPF both policies
preserve the source IP; `Cluster` also balances across all endpoints, while
`Local` balances per-node via ECMP `/32`s, so `Local` is only for a Service
that genuinely needs traffic pinned to backend-bearing nodes. The Gateway API
CRDs (standard channel) are vendored in `gitops/crds/gateway-api/` — they
belong to no chart, and `httproutes` exceeds the client-side apply limit
([ADR-0020](decisions/0020-crd-tier-vendored-server-side-apply.md)'s rule).
The `https` listener terminates the wildcard cert (§4.6) for `*.${base_domain}`;
`:80` holds only the catch-all 301 redirect (its `allowedRoutes` is
`Same`-namespace, so an app route can never accidentally serve plaintext).

### 4.6 Certificates

**cert-manager + ACME via Cloudflare DNS-01**
(`gitops/infrastructure/cert-manager/` + `gitops/infrastructure-config/cert-manager/`).
DNS-01 yields valid public certs with **no inbound**, so even internal-only
services get real certs; the `*.${base_domain}` **wildcard** serves the
internal endpoint too. ClusterIssuers `letsencrypt` (prod, in use) and
`letsencrypt-staging` (rate-limit-free testing); the ACME accounts carry **no
email** (optional in ACME; LE ended expiry mail in 2025). The Cloudflare token
is an Ansible-seeded bootstrap Secret, scoped Zone:DNS:Edit + Zone:Zone:Read on
the one zone. ⚠ The DNS-01 **self-check is pinned to public resolvers**
(`dns01RecursiveNameserversOnly`) — the pfSense DNS-redirect NAT can answer in
a public resolver's place, while LE validates only public DNS. A no-redirect
rule exempts the k3s nodes for those resolvers, so **every new node must be in
its source alias**. Runbook: [`pfsense-frr-bgp-setup.md`](pfsense-frr-bgp-setup.md) §6.

### 4.7 Source-IP preservation

- **Internal / direct path:** preserved by the eBPF dataplane under
  `externalTrafficPolicy: Cluster` — verified: the pod sees the real
  off-cluster client, not the node ([ADR-0024](decisions/0024-calico-ebpf-dataplane-no-kube-proxy.md)).
- **Cloudflare path:** L4 preservation is impossible (cloudflared is the origin
  peer). Recover the client IP from `CF-Connecting-IP` / `X-Forwarded-For` via
  NGF's `NginxProxy` `RewriteClientIP` (`mode: XForwardedFor`,
  `trustedAddresses` = the cloudflared source, `setIPRecursively: true`),
  trusting **only** cloudflared.
- **VPN path (type open, §4.9):** the client IP survives only if the VPN endpoint
  does not SNAT. Tailscale subnet routers do by default: they need
  `--snat-subnet-routes=false` plus a return route to `100.64.0.0/10`.

### 4.8 DNS

One public answer per name, in Cloudflare. **There is no split DNS**
([ADR-0042](decisions/0042-cloudflare-by-default-no-split-dns.md)): home clients
use the same route as everyone else. Each cluster has its own zone and its own
token scoped to it
([ADR-0035](decisions/0035-site-scope-multiple-proxmox-clusters.md)).

### 4.9 External access

*Status: designed.* **Cloudflare Tunnel (apps) + a VPN (admin).**

- **Cloudflare Tunnel** carries all app traffic, from home or away, with no port
  forwarding: outbound-only → the shared Gateway, with Cloudflare Access on
  sensitive routes. An app on a domain outside its cluster's zone may go straight
  to its Service.
- **The home network has no general access to the LoadBalancer range.** pfSense
  allows it only for administration and named exceptions, each one DNS record
  and one firewall rule.
- **A VPN** is the remote-access layer for admin tools, which get no public
  hostname. WireGuard or Tailscale is still open (ADR-0042). It is not an
  inter-tier data path.
- Apps are unavailable at home during an internet outage. Accepted.

### 4.10 Inter-tier hop, Mac access & security

- **LiteLLM → Mac stays on the LAN — not a VPN.** One switch-hop apart;
  LiteLLM reaches the Mac at a stable LAN name. The Mac sits on its own VLAN
  with a firewall rule allowing only the cluster to reach `:8080`. If the Mac
  ever leaves the LAN, repoint `api_base` at its VPN name — a one-line
  change bought later.
- **Do not** expose the Mac's llama-swap endpoint publicly. Public exposure (if
  any) is the LiteLLM gateway or Open WebUI, behind TLS + auth.
- **LiteLLM holds the real auth boundary:** per-client/per-agent virtual keys
  with budgets; the Mac endpoint stays a dumb private backend.

---

## 5. Memory budget (the 256 GB)

A rough resident-set plan — adjust to the actual models:

| Item | Approx |
|---|---|
| macOS + background (after trimming) | ~12–20 GB |
| Embedding + reranker (warm) | ~2–4 GB |
| Agent/chat model, 32B 4-bit (warm) | ~20 GB |
| 70B 4-bit (warm or swappable) | ~40 GB |
| KV cache / batching headroom under load | grows with concurrency & context |
| Swappable experiment slot | whatever you pull |

Set `iogpu.wired_limit_mb` so the **sum of resident weights + KV cache** stays
comfortably under it, with the OS reserve outside it. KV cache under continuous
batching grows with concurrency and context length, so leave slack.

---

## 6. Stability notes / gotchas

- **Metal under sustained load** can be flaky on some macOS point releases. Pin
  macOS and tool versions, soak-test under realistic concurrency, and keep
  llama-swap's `KeepAlive` on so a crashed model process restarts. If end-to-end
  tests later fail intermittently, check this before assuming a cluster bug.
- **Cold starts:** a multi-GB model can take tens of seconds to load and
  health-check; hence the generous `healthCheckTimeout` and no TTL on the warm
  core.
- **Version churn:** llama-swap and vllm-mlx both ship fast. Pin versions and
  re-validate the config schema on upgrade.
- **Don't over-wire memory:** if the box beachballs or locks, lower
  `iogpu.wired_limit_mb`. The OS reserve is not optional.

---

## 7. Bring-up order — built and remaining

Each step has a clear pass/fail, so you always know which layer broke. Ansible
rebuilds the VMs + node bootstrap; Flux repopulates the cluster from the signed
artifact; Ceph PVs + backups will hold the data — together that's full
rebuildability. Evidence for every ✅ is in [`worklog.md`](worklog.md).

**Cluster tier**

1. ✅ **Flatcar VM shell** — two NICs, static addressing, data disk, key-only
   SSH; survives unattended reboot and from-scratch rebuild.
2. ✅ **k3s all-in-one server** via the sysext, baked into Ignition; unattended
   patch updates proven.
3. ✅ **pfSense/FRR peering** — generated raw config, prefix lists, firewall
   rules, parked ahead of the cluster.
4. ✅ **Calico** primed by Ansible: v3.32.4, eBPF, BGP no-encap, LB IPAM,
   BGP session `Established`, LoadBalancer IPs allocated and
   reachable from another segment.
5. ✅ **Flux** bootstrapped: operator + sync-less FluxInstance, signed OCI
   source verified (`SourceVerified=True`), all tiers Ready, Calico adopted
   without a diff war. The whole chain verified on one from-scratch `site.yml`.
6. **From Git, in dependency order:** ✅ NGINX Gateway Fabric — the first
   Flux-only delivery: Gateway API CRD tier + NGF 2.9.2 + the shared Gateway;
   LB IP allocated and reachable cross-segment, source IP preserved under
   `Cluster`. ✅ cert-manager — DNS-01 wildcard issued, HTTPS live on the
   Gateway with a valid LE chain, `:80` redirect-only; the
   `infrastructure-config` tier gates `apps` on certs actually working. Then
   ✅ ceph-csi — ceph-csi-operator v1.1.2 against the existing Proxmox Ceph
   (Squid 19.2.7): `ceph-rbd` (RWO, cluster default), `ceph-rbd-retain` and `cephfs` (RWX), all
   provisioning, mounting and reclaiming; RBD mapped by krbd. Then
   ✅ External Secrets Operator — 1Password SDK provider over three vaults
   (ADR-0038); both stores Ready, platform Secrets kept current by `Merge`.
   Then ⬜ Postgres + Redis →
   LiteLLM → confirm a chat completion routes end-to-end to the Mac.
7. ⬜ **Then:** Qdrant → RAG/orchestrator → Open WebUI → OTel Collector.
8. ⬜ **External access:** Cloudflare Tunnel → Gateway, a VPN for admin
   tools, LoadBalancer range closed to the home network; verify source-IP
   preservation on both paths.
9. ✅ **`nc-prod`** (1 tainted CP + 3 workers), following `stable`; the BGP
   mesh carries pod traffic between its nodes. Adding a node is a **dataplane
   event**: mixed eBPF/iptables nodes are unsupported.
10. ✅ **Ceph:** dedicated k8s pool per cluster (unknown to PVE) + a
    subvolumegroup in PVE's existing CephFS + two restricted cephx users, one
    per driver. Created and verified with rendered scripts —
    [`proxmox-ceph-k8s-setup.md`](proxmox-ceph-k8s-setup.md).

**Mac tier**

11. ⬜ Server-ize macOS (§2.1), set + persist `iogpu.wired_limit_mb`, reboot
    and verify it sticks.
12. ⬜ Install vllm-mlx + llama-swap, write `llama-swap.yaml`, wrap in the
    LaunchAgent, reboot and confirm `:8080` comes back unattended. Confirm the
    cluster can reach it on the LAN before wiring LiteLLM.

---

## 8. Platform completeness

Operational layers beyond the core design. Decided; implementation pending.

- **Observability — managed backend, shipped via a vendor-neutral collector**
  ([ADR-0014](decisions/0014-observability-managed-backend.md)). In-cluster only
  a lightweight OpenTelemetry Collector (or Grafana Alloy) scraping Prometheus
  endpoints + the Mac over the LAN; storage, dashboards and alerting live
  **out-of-band** in a managed backend (New Relic free tier, or Grafana Cloud),
  so telemetry survives a cluster outage. Stand it up day 1, not during an
  incident.
- **Backups — NAS as the S3 target** ([ADR-0015](decisions/0015-backups-nas-s3-and-break-glass.md)):
  Velero (CSI snapshots + Kopia) for PVCs + resources; CNPG native backup
  (Barman → S3) for Postgres with PITR; Qdrant snapshot API. Schedule a periodic
  **restore drill**. Crown jewels (the 1Password account's Emergency Kit +
  recovery code, a periodic encrypted vault export, an offsite copy of the
  repo, the data backups) go to offline backup. ⚠ ADR-0015's break-glass
  argument survives the store change; only the export mechanism differs.
  **Proposed replacement** for the S3 target, Velero and Barman: K8up to an
  append-only restic server on the NAS
  ([ADR-0043](decisions/0043-k8up-to-append-only-restic-server-on-the-nas.md)).
- **Dependency currency — Renovate, plus Dependabot for Python**
  ([ADR-0041](decisions/0041-renovate-for-pins-dependabot-for-python.md)).
  Renovate tracks every version with a `# renovate:` marker above it (Flux
  charts, Calico, k3s, flux-operator, ceph-csi) and GitHub Actions, in one
  weekly patch bundle plus separate PRs for bigger jumps. Nothing automerges.
- **Tooling boundaries:** Ansible provisions the **VMs** and configures the
  **Mac**; Ignition configures the **Flatcar nodes** (Ansible only generates and
  delivers it, never converges a running node); Flux delivers **cluster
  contents**. Three tools, one job each.
- **Out of scope (next layer up):** the application itself — agents, RAG
  ingestion/embedding/chunking, model selection/versioning, quality evals. This
  document is the *platform*.

## 9. Open decisions

Tracked with status **Open** or **Proposed** in the
[decisions index](decisions/README.md):

- WireGuard or Tailscale for remote admin access
  ([ADR-0042](decisions/0042-cloudflare-by-default-no-split-dns.md)).
- Alerts to Matrix plus an outside heartbeat
  ([ADR-0050](decisions/0050-alerts-to-matrix-with-an-outside-heartbeat.md)), and a daily
  scan for urgent CVEs ([ADR-0051](decisions/0051-daily-image-scan-for-urgent-cves.md)).
- Dropping Helm for Calico in favour of a manifest install
  ([ADR-0029](decisions/0029-drop-helm-for-calico.md)).
- Rendering the vendored CRDs (Calico, Gateway API, ceph-csi, ~5 MB) at OCI
  build time instead of keeping them in Git
  ([ADR-0020](decisions/0020-crd-tier-vendored-server-side-apply.md),
  [ADR-0031](decisions/0031-ceph-csi-operator-vendored-manifests-not-helm.md)).
  Only Calico's file is also read by Ansible, so Gateway API and ceph-csi
  could move first.
- Control-node kubeconfig hygiene (the cluster-admin cert that
  `bootstrap-cluster.yml` leaves at `ansible/.kube/`) — see `ansible/CLAUDE.md`.
- ⚠ `wait: true` on `infrastructure-config` does NOT gate on ceph-csi's driver
  pods: `Driver`/`ClientProfile`/`CephConnection` expose an empty status, and
  kstatus treats a statusless resource as Current at once. So **`apps` does not
  gate on storage being functional** — unlike cert-manager, whose `Certificate`
  carries a real Ready condition. Anything that must not start before storage
  works needs its own check.
- Tests still owed: the actual API blip during a Proxmox HA restart of the CP VM.
