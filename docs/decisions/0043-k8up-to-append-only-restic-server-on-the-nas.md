# ADR-0043: App data is backed up by K8up to an append-only restic server on the NAS

- **Date:** 2026-12-30
- **Status:** **Proposed.** Nothing is built. Accept after the tests under "Before this is accepted" pass on the test cluster.
- **Supersedes / related:** would partially supersede [ADR-0015](0015-backups-nas-s3-and-break-glass.md): its S3 target, Velero, and Barman for Postgres. Its principles stand: backups leave Ceph, restores are drilled, and the crown jewels get an offline copy. Qdrant is out of scope until it exists. Related: [ADR-0006](0006-ceph-csi-external-proxmox-ceph.md) (the storage being backed up), [ADR-0038](0038-three-vaults-platform-secrets-seed-and-sync.md) (where the passwords live), [ADR-0041](0041-renovate-for-pins-dependabot-for-python.md) (the test cluster gets changes first).

## Context

The first stateful apps are small: a chat server (Postgres, uploaded media, an
on-disk message queue) and a web app whose whole state is one SQLite file.
Ansible and Flux rebuild everything else, so **only app data needs a backup**.

ADR-0015 assumed an S3 service on the NAS. Two things changed since:

- **MinIO, its suggested server, is gone.** The open-source repository was
  archived in 2026 and gets no fixes.
- **S3 turned out to be the requirement of two tools, not of the data.** Velero
  and CNPG's continuous backup need object storage. Nothing else here does.

What matters, in order: a backup survives losing Ceph; a compromised cluster
cannot destroy it; a restore is simple and has been done; there is little to run.

Losing up to an hour of data is the working target for these apps.

## Decision

**K8up in each cluster, sending to restic's `rest-server` on the NAS in
append-only mode.**

- **K8up** runs restic on a schedule declared in Git, one per app.
- **Databases are dumped, not copied:** `pg_dump` for Postgres, SQLite's own
  backup command for SQLite. Raw Postgres volumes are excluded.
- **`rest-server` runs with `--append-only`, `--private-repos` and TLS**, with one
  login per cluster. The cluster can add backups but cannot delete or change one.
- **Pruning runs on the NAS**, because the cluster cannot do it. No `prune` is
  scheduled in K8up.
- **NAS snapshots of the repository folder** are a second layer, for a mistake
  or compromise on the NAS side.
- **The restic password is a crown jewel.** Without it the backups are unreadable.
  It lives in 1Password with an offline copy, as ADR-0015 requires for the others.
- **The firewall admits the cluster to that one port on the NAS**, nothing else.
- **An offsite copy** of the repository uses the NAS's existing backup job.

### What is consistent, and what is not

K8up reads live files. It has no volume-snapshot support (k8up#918, open since
2023).

| Data | Consistent? | Why |
|---|---|---|
| SQLite | Yes | the backup command gives one point in time while the app writes |
| Postgres | Yes | `pg_dump` reads a single database snapshot |
| Uploaded media | Nearly | files are written once; a half-finished upload is caught next time |
| Message queue | **No** | changes constantly, so a live copy may be unusable |
| Database against media | **Not by itself** | see below |

- **K8up does not order dumps before files.** They run as separate jobs, started
  in no fixed order (read from the source). So **restore a dump together with a
  file backup taken after it**: every file the database mentions then exists,
  apart from any deleted in between.
- **The message queue is left out**, on the expectation that the server can start
  with an empty one and lose only work in flight. That is unproven, and is the
  first test below. If it fails, choose between a snapshot of that volume and a
  short nightly stop.

## Before this is accepted

On the test cluster:

1. Back up and **fully restore** both kinds of database, and the media.
2. Start the chat server from that restore with an **empty message queue** and
   federation off, and confirm it works. Until this passes, its data does not
   move into the cluster.
3. Confirm the cluster's login is **refused a delete**, and that K8up still runs
   cleanly against an append-only server.
4. Prune on the NAS, then confirm the next backup and an integrity check pass.
5. Restore with plain `restic`, **without the cluster**.

## Alternatives rejected

### Other tools in the cluster

- **Velero (ADR-0015).** Needs object storage. Its main extra is backing up
  Kubernetes objects, which Flux already rebuilds.
- **VolSync.** The strongest alternative: it copies from a volume snapshot, so
  every file is from one moment with no per-app setup. Not chosen because:
  - it removes old backups on every run (`--keep-last 1` if no policy is set),
    which an append-only server refuses;
  - a copied Postgres volume is recoverable but awkward to load back into CNPG;
  - it needs snapshot support the cluster does not have yet;
  - snapshots are per volume, so a database and its media on separate volumes
    would *still* not match exactly.

  Revisit it if there are many apps, or one that cannot be dumped.
- **Benji.** Backs up Ceph images directly. No release since 2023.
- **Plain CronJobs.** Would work. K8up adds retention, encryption, deduplication,
  integrity checks, metrics and restores for one operator.
- **CNPG's continuous backup (Barman).** The only option that restores Postgres
  to an exact minute. Needs object storage; see "If S3 is needed later".

### Other places to put the backups

- **CephFS, or Ceph's S3 gateway (RGW).** Ceph can serve S3, but the backup would
  fail together with the data. RGW would also be one more service to run on the
  cluster that holds the VMs' disks. Ceph snapshots have the same limit: good for
  undoing a mistake, not a backup until copied elsewhere.
- **Cloudflare R2.** Offsite, nothing to run, and free at this size. Not chosen as
  the primary because private messages would sit with a third party and backups
  would need the internet. Still a candidate for the offsite copy.
- **NFS share on the NAS.** The previous front-runner, and K8up can write to it.
  But the cluster could then delete its own backups, leaving NAS snapshots as the
  only protection. `rest-server` is a similar amount of work and closes that gap.
- **iSCSI or SMB.** iSCSI is a raw disk meant for one machine at a time. SMB adds
  nothing over NFS here.
- **The NAS pulls from Ceph.** Attractive, because the cluster would hold no
  backup credentials. But RBD volumes are disk images rather than folders, and
  the NAS would need Ceph credentials and a place on the storage network.
  Append-only gives most of the benefit without either.

### S3 servers, had S3 been needed

- **MinIO.** Archived, no fixes.
- **Garage.** Small and maintained, but has no versioning or object lock, so
  whoever holds the key can delete the backups. CNPG's docs do not list it.
- **RustFS.** Simple to run, has versioning and object lock, and CNPG's docs
  list it. Too young for this job at the time of writing: 1.0 shipped in
  2026-09, and it has 53 published advisories, including one that let a bucket
  delete destroy locked objects (fixed in 1.0.2). Its docs recommend XFS and warn
  against ext4 and Btrfs, the usual choices on a NAS.
- **RustFS in the cluster, storing to NFS.** Its docs say not to use NFS, because
  of phantom writes and locking problems.

## If S3 is needed later

The trigger is an app that cannot lose an hour, or must restore Postgres to an
exact minute. Look first at **Versity Gateway**: a stateless S3 front end over an
ordinary folder, so objects stay plain files readable without it. Open question:
it normally keeps metadata in extended attributes, which may not work over NFS.

## Consequences

- **Up to an hour of data can be lost**, and Postgres restores only to a dump.
- **The NAS must be patched and watched** for one more small container, and
  someone must notice if pruning stops.
- Restoring needs `restic` and the password. It does not need the cluster.
- Backup failures must raise an alert. K8up exposes metrics, but nothing collects
  them until observability exists ([ADR-0014](0014-observability-managed-backend.md)).
  Until then, check by hand.
- A new app states how it is backed up before it holds real data.

## Evidence

Nothing deployed. From documentation and source read on 2026-12-30: K8up v2.16.1
(REST backend, custom CA, job layout), VolSync's `main` branch (cleanup default),
`rest-server` v0.15.0 (append-only, private repositories), RustFS 1.1.0 docs and
advisories, Garage's S3 compatibility page, and the CNPG Barman plugin's list of
object stores.
