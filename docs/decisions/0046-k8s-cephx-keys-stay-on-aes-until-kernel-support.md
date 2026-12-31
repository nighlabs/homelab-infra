# ADR-0046: Kubernetes cephx keys stay on the `aes` cipher until node kernels support `aes256k`

- **Date:** 2026-12-31
- **Status:** Accepted
- **Supersedes / related:** extends [ADR-0006](0006-ceph-csi-external-proxmox-ceph.md) and [ADR-0044](0044-per-cluster-ceph-pool-group-and-users.md)

## Context

Current Ceph releases add a stronger cephx cipher, `aes256k`, and raise
`AUTH_INSECURE_*` health warnings while any key still uses `aes`. Proxmox ships a
helper that moves the cluster's own keys over and can then forbid `aes`.

Kubernetes volumes are mounted by the node's **kernel** (krbd and kernel CephFS).
The kernel understands `aes256k` from Linux 7.0, and from 6.18.66 through a stable
backport; 6.12 has none. On this date Flatcar stable ships 6.12.122, and beta and
alpha ship 6.18.68, which has it.

## Decision

- **Every `client.k8s-*` key uses `aes`.** The setup script asks for it
  explicitly, so a change to Ceph's default cannot produce a key nodes can't use.
- **Ceph keeps allowing `aes`,** and keeps allowing new `aes` keys.
- **Proxmox's own keys, including `client.admin`, use `aes256k`.**
- **ceph-csi stays at a release that supports `aes256k`** (3.17.1 or newer), so the
  kernel is the only thing left to wait for.

**Revisit when** every Kubernetes node runs a kernel with it (6.18.66 or newer). Then rotate the
keys (runbook §5), and only after that restrict the allowed ciphers.

## Alternatives rejected

- **Rotate the keys now.** Nodes could no longer mount any volume.
- **Use `rbd-nbd` and `ceph-fuse`,** which don't depend on the kernel's cephx
  support. Both are slower, and their mounts depend on a process inside the driver
  pod, so a driver restart can break them.
- **Run Flatcar beta now.** It has the kernel, but these nodes follow stable, and
  the only gain is clearing health warnings sooner.
- **Move to another OS or a custom kernel.** Far more work than waiting.

## Consequences

- ⚠ **Never run the Proxmox helper with `--restrict-ciphers`** before then. It
  would cut Kubernetes off from its storage.
- Ceph stays at `HEALTH_WARN` unless three checks are muted (runbook §4.4). Adding
  a cluster adds two keys, which can end the mute.
- These keys keep the weaker cipher's exposure for as long as this lasts.

## Evidence

- Kernel source: `CEPH_CRYPTO_AES256KRB5` is absent in v6.12.122 and v6.18.65, and
  present in v6.18.66, v6.18.68 and v7.0. Flatcar beta and alpha also build the
  crypto module it needs (`CONFIG_CRYPTO_KRB5`).
- [ceph-csi v3.17.1 release notes](https://github.com/ceph/ceph-csi/releases/tag/v3.17.1)
  and the [Proxmox Ceph documentation](https://pve.proxmox.com/pve-docs/chapter-pveceph.html)
  both ask for kernel 7.0 for kernel clients; neither mentions the 6.18 backport.
- The ceph-csi v3.18.2 image carries Ceph 20.2.4 and can create an `aes256k` key.
- `testnode` mounted new RBD and CephFS volumes with `aes` keys after Proxmox's own
  keys had moved to `aes256k` (worklog 2026-12-31).
