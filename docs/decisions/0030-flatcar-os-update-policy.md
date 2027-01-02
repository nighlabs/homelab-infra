# ADR-0030: Flatcar auto-update/reboot policy is unset — the default is in force

- **Date:** 2026-08-02 (raised) · 2027-01-01 (options compared)
- **Status:** **Open** — decide before there is Ceph-backed state
- **Supersedes / related:** [ADR-0005](0005-flatcar-k3s-sysext-ignition-config-drive.md) (the design said "coordinate auto-updates with FLUO"; nothing implements it yet), [ADR-0024](0024-calico-ebpf-dataplane-no-kube-proxy.md) (eBPF results are kernel-dependent), [ADR-0004](0004-cluster-shape-kine-single-cp-proxmox-ha.md) (a single control plane makes unplanned reboots visible). Code: `ansible/roles/flatcar_vm/templates/butane.yaml.j2`, `ansible/roles/flatcar_template/tasks/main.yml`.

## Context

There is **no `update-engine`/`locksmith` configuration anywhere** in the
Ignition templates (grepped `roles/` + `playbooks/`), so Flatcar's default
auto-update-and-reboot is in force. The VM shell's definition of done
deliberately proved unattended reboot works — that same mechanism now means
**nodes move to new stable on their own schedule**.

## Current state (no decision yet)

The default stays, knowingly, while the cluster is disposable.

- **Consequence for testing:** you cannot pin the tested OS by controlling the
  template; the node walks away from it. That matters most for eBPF — its
  behaviour is kernel-dependent, so an unattended reboot into a new kernel
  mid-trial reads as a flake, and a "verified" result may be against a kernel
  you're no longer running. **Record OS + kernel with every trial result**
  (`4593.2.4` / `6.12.95-flatcar` as of 2026-08-02).
- **Related trap — the template is a pin by accident.** `flatcar_version:
  "current"` means a *rebuild* always fetches latest stable, but
  `flatcar_template`'s build is guarded on `qm status <vmid>` failing, so
  `build-template.yml` **runs green and silently skips** whenever vmid 9000
  exists. A successful run is not evidence of a fresh template. Rebuilding =
  `qm destroy 9000` then re-run (safe: clones are `full: true`, so existing
  VMs are independent). A stale template also means every provision boots
  old, then auto-updates and reboots shortly after — the mid-trial reboot,
  near-scheduled.

## Options

Two things ask for a reboot: a Flatcar OS update, and a k3s patch pulled by
`systemd-sysupdate`. Both create `/run/reboot-required`. Today `locksmithd` acts on the
OS update only, as soon as it is ready; nothing acts on the flag.

| | Drains first | One node at a time | Reboot window | Sees k3s patches | Adds |
|---|---|---|---|---|---|
| **Default** (locksmithd) | no | no | no | no | nothing |
| **locksmithd with windows** | no | only by giving each node its own window | yes | no | Ignition settings |
| **FLUO** (Flatcar's operator) | yes | yes | yes | **no**, it listens to the OS updater only | controller + DaemonSet |
| **kured** | yes | yes, with a lock in the Kubernetes API | yes, with days and time zone | **yes**, it watches the flag file | privileged DaemonSet |
| **Reboots off** | – | – | – | – | unpatched nodes; rejected |

system-upgrade-controller is not an alternative: it upgrades k3s by replacing the binary,
which here lives in a read-only sysext image.

**Leaning: kured**, because it is the only one that covers both kinds of update.

What kured needs here:

- **`locksmithd` masked on every node**, or it reboots the node before kured can drain it.
  Ignition covers new nodes; running nodes need it applied once. `update-engine` stays on.
- **It must run on the control plane too**, so it needs a toleration for that taint.
- **testnode cannot drain.** Calico's disruption budget waits for a replacement pod, which
  has nowhere to go on a single node. It needs a drain timeout and a forced reboot.
- **testnode first is a matter of timing, not a guarantee.** Nodes download updates
  themselves, so the order comes from the reboot days: testnode nightly, `nc-prod` weekly.

What kured does not fix: a control-plane reboot is still a short API outage, and single-replica
workloads still restart when their node drains.

## Cheap mitigation available now

Add a `flatcar_template_force` flag so a template rebuild is `-e
flatcar_template_force=true` rather than a manual `qm destroy`, and so the
silent skip stops being a trap.

## Evidence

2027-01-01:

- Flatcar's `flatcar-postinst` ends with `touch /run/reboot-required`, commented "for kured".
  Read in the upstream source and on all four `nc-prod` nodes. Not yet seen during a real
  OS update.
- `nc-prod` nodes check for OS updates about every 50 minutes, each on its own timer, with
  `locksmithd` running and unconfigured.
- The only CoreDNS pod runs on `nc-prod-c1`, and both `calico-apiserver` pods on one worker,
  so an undrained reboot of either node is felt cluster-wide.
- A node boots in 33–40 s.

2026-08-02: the silent-skip behaviour and the missing update config were both observed.
