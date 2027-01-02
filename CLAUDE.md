# CLAUDE.md — homelab-infra (project root)

Self-hosted inference stack: a Mac Studio (native Metal inference) paired
with a Flatcar + k3s Kubernetes cluster (Proxmox HA) for everything
non-GPU.

**Documentation is split by kind — keep it that way.** `docs/README.md`
explains the split; the short version:

| Kind | Where | Rule |
|---|---|---|
| Reference — how it works now | `docs/architecture.md`, runbooks, each dir's `README.md`/`CLAUDE.md` | Present tense. Rewrite when it changes; never leave strikethroughs or "SUPERSEDED" blocks. |
| Decisions — why, and what was rejected | `docs/decisions/NNNN-*.md` + index | A reversal is a **new** ADR superseding the old. **Read the ADR before re-litigating a choice that looks arbitrary; it almost certainly isn't.** |
| Worklog — what happened when, with evidence | `docs/worklog.md`, newest first | Append-only. Verification evidence, failures found, lessons. |

When you finish a milestone: append a worklog entry, write or update an ADR
if a decision was made, then update the reference text to match. Don't
record status in reference docs.

This file is deliberately short. It holds only what's true regardless of
which part of the repo you're working in. Task-specific detail (current
state, what's next, non-obvious facts) lives in nested `CLAUDE.md` files
next to the code they describe; those load automatically when Claude reads
a file in that subdirectory.

## Repo map

- `docs/` — architecture, decisions, worklog, runbooks. Map: `docs/README.md`.
- `ansible/` — owns **all** provisioning: Proxmox VM lifecycle, Flatcar
  Ignition generation (Butane/Jinja2), Calico priming, Flux bootstrap as the
  last step, and (later) the Mac. See `ansible/CLAUDE.md`.
- `gitops/` — Flux-managed cluster contents, built into a signed OCI
  artifact by CI. See `gitops/CLAUDE.md`.
- `scripts/` — `vendor.sh` regenerates the vendored CRDs and manifests.

## Facts that don't change per-task

**Network topology (Ceph, confirmed live config):** the real subnets, VLAN
tags, bridge names, and mon addresses live in 1Password and
reach the repo only as `{{ secrets.* }}` references (the variable *structure* is
in `ansible/inventory/group_vars/all/vars.yml`) — deliberately not committed
in any form. Described by role only here:
- Ceph **public network** — mons + all client I/O, incl. ceph-csi. A
  dedicated VLAN on the jumbo (`mtu 8996`) bond. This is the only Ceph
  network any k3s node / ceph-csi client ever touches.
- Ceph **cluster network** — OSD-to-OSD replication only, never
  client-facing. **Untagged/native on that *same* bond**, so leaving the
  secondary NIC untagged silently lands it on replication traffic instead of
  the public network — the tag is what keeps clients on the right one.
- **Management** — separate 1Gb bond, general/management only. Ceph does not
  use this network.
- **DMZ / k3s cluster network** — a dedicated VLAN on the 1Gb bond;
  cluster-facing (SSH, k3s API/pod/service traffic, BGP peering).
- **LoadBalancer range** — one routed-only `/24` per cluster, attached to no
  interface anywhere; pfSense learns it over BGP.

**Secrets, credentials, and topology blinding.** **1Password** (cloud-hosted)
is the durable store for everything; the split is about *who reads it when*
(`docs/decisions/0034-secrets-store-1password.md`,
`0038-three-vaults-platform-secrets-seed-and-sync.md`,
`0021-topology-blinding-postbuild-substitution.md`):

| Tier | Example | Mechanism |
|---|---|---|
| **Credentials** | Proxmox API token, k3s join token | **1Password, read at run time** via the `op` CLI — one `op item get` per item, values as labelled fields |
| **Bootstrap secrets** | needed before ESO exists | Ansible-seeded `Secret` at bootstrap, from 1Password |
| **Platform secrets** | Cloudflare DNS-01 token, cephx keys | bootstrap secrets that keep rotating: Ansible **seeds** them and ESO **keeps them current** (`creationPolicy: Merge`), both from that cluster's `homelab-platform-<cluster>` vault |
| **Runtime app secrets** | app passwords, API keys | ESO + the 1Password **SDK provider** (no in-cluster server), from that cluster's own `homelab-apps-<cluster>` vault |
| **Topology (blinding only)** | BGP peer IP/ASN, LB range, node IPs | Flux `postBuild.substituteFrom` the Ansible-seeded `cluster-topology` `Secret` — *placeholders* in Git |

- **Secret zero does not exist on the control node.** `op` authenticates
  against the local 1Password app (Touch ID), so there is no token on disk or
  in a keychain. A scoped, read-only **service account** is used only where no
  app can run: CI, a Linux control node, and **ESO in-cluster**. Vault grants
  on a service account are **immutable** — decide them at creation.
- **Three vaults, split by who reads them** (ADR-0038): `homelab-infra`
  (fleet-wide, control node only: Proxmox token, SSH keys, join tokens, the ESO
  tokens), `homelab-platform-<cluster>` (control node **and** that cluster's
  ESO: the platform secrets above, each in exactly one place) and
  `homelab-apps-<cluster>` (that cluster's ESO only). One ESO service account
  per cluster, granted exactly its two vaults (asserted before seeding).
  It *cannot* reach the infra vault or another cluster's, and a store names
  exactly one vault, so "cluster compromise must not reach the Proxmox token,
  or the rest of the fleet" is enforced by the API shape, not by discipline.
  Same blast-radius rule as per-cluster k3s tokens (ADR-0026).
- **Never commit a credential in any form, including ciphertext.** Encrypted
  secrets in Git are permanent, unrotatable without a commit, and unauditable.
- **There is no `vault.yml`** and no vault passphrase. Nothing secret lives in
  the repo directory.
- **Topology is blinded with `${var}` placeholders + post-build substitution**,
  not SOPS. Reach for **SOPS/age only** where substitution can't go (whole
  blocks/lists, or values needed at kustomize-*build* time).
- **ESO does NOT sit below cert-manager** — the 1Password SDK provider runs
  **no in-cluster server and needs no certificate at all**, so that edge is
  gone (ADR-0034). ESO's earliest position is *immediately after Calico*: it
  needs CRDs Established, pod networking, egress to the vendor API (pod→node
  NAT — **not** BGP, which advertises LoadBalancer ranges *inbound*), and its
  own Ansible-seeded token `Secret`. Its admission-webhook certs come from its
  own bundled `cert-controller`, never cert-manager. ⚠ Do not reintroduce the
  old chain from memory — under Bitwarden the SDK Server did need a cert, and
  that is where the rule came from.
- **`cluster-topology` is Ansible-seeded permanently**, and not for any
  dependency reason: Flux evaluates `postBuild.substituteFrom` at build time
  for the `infrastructure` tier, and a tier applies in one pass with no
  intra-tier ordering, so a Secret produced by a controller *inside* that tier
  can never be a substitution source *for* it. Calico is also Ansible-primed
  from the same values before Flux exists (ADR-0016). **Cluster-bound ≠
  ESO-managed.**
- **Certificates are issued by DNS-01** (ADR-0013), which needs no Gateway and
  no LoadBalancer IP — those are what *serving* the wildcard needs, not what
  *issuing* it needs.
- **The repo and its OCI artifact are public.** Blinding applies to docs too:
  `${placeholder}` / `x.x.x.N`, never a real address.

**Standing guardrails (repo-wide, not phase-specific):**
- **No Terraform.** Provisioning is Ansible-only — a deliberate reversal
  (`docs/decisions/0007-ansible-not-terraform.md`).
- **No MetalLB.** Calico BGP owns *both* LoadBalancer IP allocation/
  advertisement and the pod dataplane (`0018-calico-bgp-replaces-metallb.md`).
- **Calico `v3.32.4` + k3s `v1.36.x`** — a version-matched pair
  (`0019-k3s-1.36-calico-3.32.1-version-pair.md`). **Never Calico `v3.32.0`**:
  its operator (v1.42.0) shipped a kube-controllers ClusterRole without
  `ipamconfigs` ([#12890](https://github.com/projectcalico/calico/issues/12890)),
  so LoadBalancer IPs sit `pending` forever *while BGP advertises the routes
  normally*. Fixed from operator v1.42.1 (Calico v3.32.1 ships v1.42.3); the
  repo's workaround ClusterRole was retired on 2026-10-04.
- **Keep k3s on a supported Kubernetes minor.** Upstream maintains only the
  latest three. Minors go in place with `ansible/playbooks/upgrade-k3s.yml`:
  one at a time, control plane first, testnode before `nc-prod`
  (`0052-k3s-minor-upgrades-in-place.md`). Don't run ahead of the CNI's
  supported Kubernetes.
- **No DHCP anywhere in cluster networking.** All node addressing is static,
  defined in Ignition, sourced from `ansible/inventory/nodes.yml`
  (`0017-static-addressing-no-dhcp.md`).
- **Never put a remote `contents.source:` in Ignition.** The initramfs has no
  network here (no DHCP, and the static config only activates after the
  pivot), so a remote fetch boot-loops the node. Fetch post-pivot from a
  systemd unit instead.
- **No second Ceph in-cluster.** Always the existing external Proxmox Ceph via
  ceph-csi. **That cluster already serves live Proxmox VM storage today** —
  any change to it (mons, networks, pools) affects existing production
  workloads. Treat it with the caution that implies.
- **No CGNAT (`100.64.0.0/10`) for any cluster CIDR** — collides with
  Tailscale and Cloudflare reservations. Cluster CIDRs live in `10.0.0.0/8`
  (`10.42/16` pods, `10.43/16` services).
- **Flatcar nodes have no Python.** Ansible tasks that run *on* a node use
  `raw`; everything k8s-side runs from `localhost` via the kubeconfig.
