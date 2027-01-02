# ADR-0052: k3s minor versions are upgraded in place, control plane first

- **Date:** 2027-01-01
- **Status:** **Accepted — not yet run on a cluster.** The playbook is written and tested against stand-ins for `ssh` and `kubectl`. Its first real run is 1.36 → 1.37 on testnode, after Calico 3.33.
- **Supersedes / related:** replaces the "re-provision, never in place" rule in [ADR-0019](0019-k3s-1.36-calico-3.32.1-version-pair.md), which said it lasted only while clusters were disposable. The k3s and Calico version pairing there stands. Related: [ADR-0004](0004-cluster-shape-kine-single-cp-proxmox-ha.md) (one control plane on SQLite), [ADR-0030](0030-flatcar-os-update-policy.md) (patches and reboots), [ADR-0048](0048-privileged-controllers-on-the-control-plane.md) (pods pinned to the control plane).

## Context

`nc-prod` is about to hold data. Rebuilding it for each Kubernetes minor, about three a year,
would mean restoring that data each time. k3s supports upgrading in place: servers first, then
agents, one minor at a time.

Nodes here differ from k3s's instructions in one way. k3s is a read-only system extension image,
so an upgrade switches an image link and reboots instead of replacing a binary. The minor is
also named in the node's patch settings, which must move with it or patches silently stop.

## Decision

**`ansible/playbooks/upgrade-k3s.yml` upgrades one cluster, one node at a time, and stops at the
first problem.** Each cluster's version is set in `inventory/nodes.yml`.

- **The control plane and the workers are separate runs.** Workers on the old minor work with a
  newer control plane, so there is time to watch it. Until a worker moves, going back involves
  the control plane only.
- **SQLite stays.** The database is on the data disk and is not moved. k3s can only return to an
  older minor with a database copy from that minor, so the playbook requires a Proxmox snapshot
  and also copies the database, token and keys while k3s is stopped.
- **The Kubernetes API is down while the control plane reboots.** Apps on workers keep running.
  The control plane is not drained, because its controllers have nowhere else to go.
- **Workers leave web traffic and are drained first**, the same way kured does it.
- **It refuses to start** if a node is unhealthy or already waiting for a reboot, if the step is a
  downgrade or skips a minor, if Calico is not tested with the target, or if something still
  uses an API the target removes.
- **testnode goes first**, then `nc-prod`.

## Alternatives rejected

- **Rebuild for every minor.** Still the way to recover a broken node, and proven. Too costly as
  routine once there is data.
- **k3s's system-upgrade-controller.** It replaces the k3s binary on the host, which here is
  inside a read-only image.
- **Let nodes pull new minors by themselves, like patches.** Nothing would enforce the order, take
  a backup, or check Calico.
- **Move to etcd with three control planes.** It removes the API outage, for three times the
  control-plane VMs. ADR-0004 stands.

## Consequences

- Before a new minor: read its "Urgent Upgrade Notes", and add the minor to `min_calico` in the
  playbook.
- The checksum comes from the same server as the image. It catches a damaged download, not a
  compromised server.
- New nodes still start on the version in `inventory/nodes.yml`, so set that only when about to
  upgrade: a worker built in between would be newer than its control plane.

## Evidence for 1.37

Checked on both clusters, 2027-01-01:

- `v1.37.4+k3s1` is published for Flatcar, with a checksum.
- No API in use has a removal version.
- No pod uses `hostUsers: false`, the setting behind 1.37.3's warning about the kubelet
  refusing to start.
- **Still to check on testnode:** volumes mount normally. 1.37 changes how SELinux labels are
  applied to them; the two nodes checked run SELinux in permissive mode, which logs and does
  not block.
