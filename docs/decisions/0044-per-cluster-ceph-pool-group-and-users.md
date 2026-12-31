# ADR-0044: Each cluster gets its own Ceph pool, subvolumegroup and cephx users

- **Date:** 2026-12-30
- **Status:** Accepted. Render tested with a made-up second cluster; no objects exist on Ceph under the new names yet. `testnode` moves to them at its next rebuild
- **Supersedes / related:** extends [ADR-0006](0006-ceph-csi-external-proxmox-ceph.md); settles the cephx question left open by [ADR-0038](0038-three-vaults-platform-secrets-seed-and-sync.md); [ADR-0043](0043-k8up-to-append-only-restic-server-on-the-nas.md) (backups)

## Context

The pool, subvolumegroup and two cephx users had one fixed name each. A second
cluster on the same Ceph would have shared them, so a test cluster's
credentials could delete another cluster's volumes.

Both StorageClasses also use `reclaimPolicy: Delete`: a PVC removed by a bad
commit or a Flux prune takes its data with it.

## Decision

- **Names derive from the cluster key:** `k8s-<cluster>-rbd` (pool and user),
  `k8s-<cluster>` (group), `k8s-<cluster>-cephfs` (user). The render refuses if
  any two clusters share one.
- **`testnode` is renamed too, at its next from-scratch rebuild.** It holds no
  volumes, so nothing needs moving. The old pool, group and users (`k8s-rbd`,
  `k8s`, `client.k8s-rbd`, `client.k8s-cephfs`) are then deleted by hand.
- **Add `ceph-rbd-retain`**, identical to `ceph-rbd` except
  `reclaimPolicy: Retain`. `ceph-rbd` stays the default.

## Alternatives rejected

- **Copy the same key into each cluster's vault.** One compromise reaches every
  cluster, which is what per-cluster vaults exist to prevent.
- **Pin `testnode` to its original names.** A permanent exception to protect
  volumes that don't exist.
- **One pool with a RADOS namespace per cluster.** Caps can be scoped to a
  namespace, but a separate pool reuses the scripts and caps already verified.
- **A CephFS per cluster.** Each needs another active MDS, spending the standby
  that PVE's filesystem relies on (runbook §2).
- **Switch `ceph-rbd` to Retain.** `reclaimPolicy` is immutable on an existing
  class, and scratch volumes should still clean up after themselves.

## Consequences

- **RBD is a hard boundary; CephFS is not.** An RBD key's caps stop at its pool.
  A CephFS key is held to its path only by the `mds` cap: its `osd` cap covers
  the whole filesystem, and `mgr "allow rw"` can delete any subvolume. A stolen
  CephFS key therefore reaches other clusters' CephFS data and PVE's own files.
  Data that needs isolation goes on RBD.
- **CephFS could be tightened later** with namespace-isolated subvolumes and an
  `osd` cap scoped to match. Not evaluated; it would not fix the `mgr` cap.
- **Retained volumes are never cleaned up.** Images have to be deleted by hand.
  Retain is not a backup.
- **A cluster's names are fixed once it holds volumes.**
- ⚠ **Between merging this and the rebuild, don't run `bootstrap-cluster.yml`
  against the running `testnode`**, and don't store its new keys early. Either
  one mixes old and new names and breaks its storage. A StorageClass's pool is
  also immutable, so the live classes could not follow the rename.
- Each new cluster needs one manual run of the Ceph runbook.
