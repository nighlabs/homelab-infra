# ADR-0045: Kubernetes VMs float between Proxmox hosts, each with a preferred home

- **Date:** 2026-12-31
- **Status:** Accepted; every node of both clusters uses it. Live migration through HA verified (worklog 2026-12-31); moving off a host in maintenance is not yet tested with it
- **Supersedes / related:** extends [ADR-0004](0004-cluster-shape-kine-single-cp-proxmox-ha.md) (Proxmox HA was for the control plane only; now workers too); [ADR-0006](0006-ceph-csi-external-proxmox-ceph.md) (shared storage is what makes moving cheap)

## Context

Every VM was created on one Proxmox host, so that host was a single point of
failure for a whole cluster. Proxmox hosts also need patching and rebooting,
which should not disrupt Kubernetes.

## Decision

- **`pve_host:` on a node is its home.** The VM is created there. A cluster's
  workers get different homes.
- **`ha: true` lets it float.** Ansible registers the VM with Proxmox HA and adds
  a **non-strict** node-affinity rule for its home. Used for control planes *and*
  workers.
- **Patching a host means putting it in maintenance mode.** Proxmox live-migrates
  the floating VMs off and brings them back when it ends.
- **Ansible looks up where a VM is before changing it,** and never migrates one.

## Alternatives rejected

- **Workers pinned to a host, without HA.** Kubernetes would reschedule their
  pods, but every host patch would then need a `kubectl drain` and would restart
  every pod on that worker.
- **A strict home rule.** The VM could not leave, which defeats the purpose.
- **Anti-affinity between workers.** Proxmox enforces it strictly. With as many
  workers as hosts, draining one host would leave its worker nowhere to go. Homes
  already spread them.
- **Live-migrating by hand.** Easy to forget one, or to not move it back.

## Consequences

- **You can't move a floating VM by hand while its home host is up.** HA would only
  bring it back, so Proxmox refuses with "not allowed on target node". Use
  maintenance mode, or change `pve_host` and re-run the play.
- ⚠ **HA arms a watchdog on every host running an HA VM.** If such a host loses
  cluster quorum for about a minute, it hard-resets, and every other VM on it goes
  down too.
- **A plain reboot moves VMs only because the shutdown policy is `migrate`** in
  Proxmox's `datacenter.cfg`, which Ansible does not manage. ⚠ Under the default
  (`conditional`) they would stop and wait for the host.
- ⚠ **VMs use CPU type `host`,** which live-migrates safely only between hosts with
  the same CPU model and microcode. Patching can briefly make microcode differ.
- **A dead host's worker restarts elsewhere,** so the remaining hosts need spare
  memory for it. While it is there, two workers share a host.
- The API token needs `Sys.Console` on `/`, granted without propagation so it does
  not reach individual hosts.
