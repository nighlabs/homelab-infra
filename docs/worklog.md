# Worklog

Chronological record of milestones, verifications, and the failures found along
the way — newest first. Reference material lives in
[`architecture.md`](architecture.md) and the per-directory `CLAUDE.md`/`README.md`;
the reasoning behind each choice lives in [`decisions/`](decisions/README.md).
This file is append-only history: entries are never rewritten when later
superseded — a later entry says so.

Blinding applies here as in every committed doc: node addresses appear as
`x.x.x.N`, topology as `${placeholder}`. Hostnames (`snoop-a2o`, `phoenix-1`)
and private-range ASNs are fine.

---

## 2027-01-01 — Playbook for in-place k3s minor upgrades: written, UNTESTED on a cluster

**Related:** [ADR-0052](decisions/0052-k3s-minor-upgrades-in-place.md)

`ansible/playbooks/upgrade-k3s.yml` has **not been run on a real cluster**, and neither has the
rollback in `ansible/README.md`. Not urgent: moving apps to `nc-prod` does not wait for it.

- **Tested:** 14 scenarios against stand-ins for `ssh` and `kubectl`, covering normal runs, a
  failed drain and each refusal. The control plane's scripts also ran on copies of
  `nc-prod-c1`'s files, with the reboot faked.
- **Found that way, and fixed:** the wait for ready pods used a filter option that does not
  exist, and the check for removed APIs never matched anything.
- **Owed:** Calico 3.33, then 1.36 → 1.37 on testnode, a rollback there, and a volume test on
  both StorageClasses.

---

## 2027-01-01 — Rebooting nodes leave web traffic first; CoreDNS runs two copies

**Related:** [ADR-0030](decisions/0030-flatcar-os-update-policy.md) · #67 · #68

Both are on both clusters. Repeated the kured test on `nc-prod-w1`, which held one of the two
gateway pods, with three HTTPS checks a second.

| | nc-prod-w2, before | nc-prod-w1, with the label |
|---|---|---|
| Checks failed while the node was down | 5 | 0 |
| Checks failed as the drain started | 0, no gateway pod there | 3, all in the same second |
| Total checks | 603 | 1656 |
| Trigger to back in service | 1 min 43 s | 1 min 18 s |

- **The one-second blip is accepted.** The evicted gateway pod stopped at once and refused
  connections still on their way to it.
- **CoreDNS:** two copies on two nodes, both answering. All four nodes, Calico and the Flux
  tiers were healthy afterwards, and the Sunday schedule was put back.

---

## 2027-01-01 — kured reboots the nodes

**Related:** [ADR-0030](decisions/0030-flatcar-os-update-policy.md) · #66

kured is on both clusters and `locksmithd` is masked on all five nodes. `update-engine` still
checks for updates. Both tests used a hand-made `/run/reboot-required` and a window opened by
patching the live DaemonSet, then put back.

| | testnode | nc-prod-w2 |
|---|---|---|
| Drain | skipped | 17 s |
| Trigger to answering again | 47 s | 29 s |
| Back in service (uncordoned) | 2 min 19 s after the trigger | 1 min 43 s after the trigger |
| Lock released | 5 min later | 5 min later |

- **Disruption budgets hold.** `nc-prod-w2` ran both `calico-apiserver` pods. kured was refused
  the second until the first was running on another node, then rebooted.
- **Web traffic was not clean.** 5 of 317 HTTPS checks failed over about 35 s, although no
  gateway pod ran on that node. pfSense balances over every node and kept using this one.
  Fix: label the node out of LoadBalancer advertisement before the drain. To be tested.
- **The unmount warning is harmless.** `/var/lib/rancher` reports "target is busy" at shutdown
  because container processes outlive k3s. Neither disk needed recovery on the next boot.
- **kured is slow to start by design.** It waits up to 90 s, then up to 1.5 times `period`,
  before its first check: 9 minutes at most with our settings.
- **CoreDNS had one copy, on the control plane.** It now gets two, on separate nodes, except
  on an all-in-one cluster. k3s leaves the count unset, so Flux can set it.
- **Lesson: dry-run with `flux diff`, not `kubectl`.** #67 passed a kubectl server-side dry run
  and then failed on testnode, which blocked its `infrastructure` tier until the next fix. Flux
  fills a partial Deployment's missing fields with blanks, so the selector has to be included.

---

## 2027-01-01 — Flux 2.10 and cert-manager 1.22 on both clusters

**Related:** [ADR-0049](decisions/0049-flux-manages-its-own-install.md) · [ADR-0013](decisions/0013-ingress-certs-dns-external-access.md) · #63 · #64

The first Flux minor upgrade through GitOps. None of the breaking changes in either release
apply here: no Alerts, Providers, image automation or remote clusters, and the wildcard is
an RSA certificate with no CNAME delegation.

testnode took them one at a time, Flux first, after a Proxmox snapshot with RAM. `nc-prod`
took both in one promotion, so the two upgrades overlapped there. Neither disturbed the other.

| Check | testnode (`latest`) | nc-prod (`stable`) |
|---|---|---|
| Flux 2.10.2 Ready after triggering | 22 s | 33 s |
| cert-manager 1.22.0 Ready after triggering | 108 s | 65 s |
| Artifact signature re-verified by 2.10 | yes | yes |
| `StrictPostBuildSubstitutions` still on | yes | yes |
| Flux tiers Ready | 6 of 6 | 6 of 6 |
| Wildcard certificate unchanged, HTTPS valid | yes | yes |
| New certificate issued over DNS-01 (staging) | yes, 79 s | not run |
| Pods replaced | Flux controllers, cert-manager | Flux controllers, cert-manager |

**Lesson:** a healthy cert-manager upgrade does not prove renewal works, because the existing
certificate is left alone. Issue a throwaway certificate from `letsencrypt-staging`, for a
hostname not used before, to exercise DNS-01 for real.

**No way back:** the operator refuses to downgrade a Flux minor.

---

## 2027-01-01 — Flux upgrades its own operator, 0.58.0 → 0.65.0

**Related:** [ADR-0049](decisions/0049-flux-manages-its-own-install.md) · [ADR-0041](decisions/0041-renovate-for-pins-dependabot-for-python.md) · #61

The first upgrade through the new path, and Renovate's first weekly bundle, started early
from the dependency dashboard. It also updated the Flux CLI, cosign and registry login
actions, so this was the first artifact built, signed and promoted with those.

| Check | testnode (`latest`) | nc-prod (`stable`) |
|---|---|---|
| Artifact `sha256:be3303a5…` signature verified | yes | yes |
| Operator on 0.65.0 after triggering Flux | 27 s | 24 s |
| Flux still 2.9.6, `StrictPostBuildSubstitutions` still on | yes | yes |
| Pods restarted | flux-operator only | flux-operator only |
| Flux tiers Ready | 6 of 6 | 6 of 6 |

**Still untested:** a Flux minor upgrade. 2.10 is available and has breaking changes to
the default permissions.

---

## 2027-01-01 — Flux manages its own install

**Related:** [ADR-0049](decisions/0049-flux-manages-its-own-install.md) · #58, #59

The flux-operator had fallen seven minors behind (0.58.0, with 0.65.0 available),
because merging its update changed nothing until someone ran `flux-bootstrap.yml`. The
operator release and the `FluxInstance` now live in `gitops/flux/` and Flux manages
both. No versions changed, to keep this apart from the first upgrade.

| Check | testnode | nc-prod |
|---|---|---|
| Flux adopted its own install; still 2.9.6 | yes, in under 30 s | yes, in under 30 s |
| Pods restarted | flux-operator only | flux-operator only |
| Flux tiers Ready, signature verified | 6 of 6 (`latest`) | 6 of 6 (`stable`, same digest `sha256:987637b1…`) |
| A normal `flux-bootstrap.yml` run skips the install | yes | not run |
| Recovery run (`flux_force_prime=true`) | yes, after two fixes | not run |
| From-scratch build | yes, 9 minutes | not run |

On the new testnode, `ceph-rbd` and `cephfs` data written by one pod was intact in a
second, HTTPS had a valid chain, BGP was up, and all three platform secrets synced.

**The recovery run failed the first time (#59):**
- Helm 4 refused to overwrite fields that helm-controller owned after the adoption. It
  now forces them, on recovery runs only.
- With the operator and helm-controller scaled to zero, the play still reported success.
  The chart doesn't reset the replica count, and the `FluxInstance` kept its last Ready
  status with nothing running to update it. Recovery now starts the operator, and every
  run checks that Flux's pods are running.

**Lesson:** a Ready condition is only as fresh as the controller that writes it.

**Not tested:** Flux upgrading the operator to a new version, and a Flux minor upgrade.

---

## 2027-01-01 — only `gitops-artifact.yml` on `main` can sign for the clusters

**Related:** [ADR-0028](decisions/0028-gitops-delivery-signed-oci-syncless-fluxinstance.md) · #56

Outside reviews of the repo pointed out that Flux and `gitops-promote` accepted a
signature from any workflow on any branch here, so anyone able to push a branch could
sign an artifact the clusters would apply. Both now require `gitops-artifact.yml` on
`main`, and that workflow skips other branches.

**Before merging:** the artifact then on `latest` and `stable` passed `cosign verify`
with the new identity, and a different workflow name failed. The regex rejected other
branches, other workflows and tags.

**Rollout:** testnode first, then `gitops-promote` moved `stable` to the same digest
(`sha256:6baaa427…`).

| Check | testnode | nc-prod |
|---|---|---|
| New identity in the live `OCIRepository` | yes | yes |
| `SourceVerified=True` under it | yes (`latest`) | yes (`stable`) |
| Flux tiers Ready on the new digest | 5 of 5 | 5 of 5 |

**Not tested:** a wrongly signed artifact being refused by live Flux.

**Still possible:** someone able to push a branch can move `latest` or `stable` from
their own workflow. They can roll a cluster back to an older signed artifact or stall
its updates, but not get their own content applied.

---

## 2027-01-01 — takeover-capable controllers moved off the workers

**Related:** [ADR-0048](decisions/0048-privileged-controllers-on-the-control-plane.md)

The plan was to move Flux to the control plane. Checking every controller's permissions
first showed that wasn't enough: the ceph-csi node plugins, on every worker, could
create a token for any service account, including Flux's. A dry run then showed that
Calico's token could relabel a worker as a control-plane node. Both are closed, and
both clusters were destroyed and rebuilt again.

**Build:** 11 minutes each, overlapping, with no failures. `nc-prod-c1` now has 6 GB.

| Check | testnode | nc-prod |
|---|---|---|
| Flux tiers Ready, artifact signature verified | yes (`latest`) | yes (`stable`) |
| Moved controllers | single node | all on c1; nginx pods on two workers |
| Wildcard certificate, platform secrets | issued, synced | issued, synced |
| `ceph-rbd` and `cephfs`, 20 MB written then read by a second pod | intact | intact, across two workers |
| HTTPS through the Gateway; BGP sessions per node | valid chain; 1 | valid chain; 4 |
| Calico's token changing the control-plane label (dry run) | denied | denied |
| Calico's token setting a node annotation (dry run) | allowed | allowed |

**Service accounts left on `nc-prod`'s workers:** none can create pods, workloads, tokens
or role bindings in `flux-system`, or read Secrets there. The ceph-csi driver pods can read
Secrets in `ceph-csi` only.

**Memory:** c1 uses about 3.0 GB with everything running and no apps installed.

**Lesson:** `kubectl auth can-i create serviceaccounts/token` asks about an account
*named* `token` and answers "no". Use `--subresource=token`.

**Not tested:** losing the control plane or a Proxmox host, and `ceph-rbd-retain`.

## 2027-01-01 — both clusters rebuilt; workers join with their own token

**Related:** [ADR-0047](decisions/0047-separate-k3s-agent-token.md)

Workers used to hold the k3s server token, which is effectively cluster-admin. They
now get a separate agent token. Both server tokens were replaced in 1Password and
`k3s_agent_token_nc-prod` was added. Every VM was then destroyed and rebuilt.

**Build:** one `site.yml` run per cluster, at the same time, sharing the existing
Flatcar template. They took 10 and 11 minutes, with no failures.

| Check | testnode | nc-prod |
|---|---|---|
| Nodes Ready, k3s v1.36.8, Flatcar 4757.2.6 | 1 | 4 |
| Flux tiers Ready, artifact signature verified | yes (`latest`) | yes (`stable`) |
| BGP sessions per node | 1 | 4 (pfSense and the other three nodes) |
| HTTPS through the Gateway | valid chain, 404 as no app is installed | same |
| `ceph-rbd` and `cephfs`, 20 MB written then read by a second pod | intact | intact, across two workers |

**Tokens, compared by hash on the nodes:** all three workers hold the same value, which
is the control plane's `agent-token` and not its `token`. testnode has no agent token,
so k3s links that file to the server token, as documented.

**Still true:** Flux's controllers, ESO and the tigera-operator run on `nc-prod`'s
workers, so root on a worker can still reach powerful service-account tokens.

**Docs:** the READMEs and `architecture.md` still described one node, with the Gateway,
certificates, storage and ESO as future work. Both `CLAUDE.md` files also said the
bootstrap uses `flux build`; it replaces the placeholders itself.

**Not tested:** `ceph-rbd-retain` on these builds, and losing a Proxmox host.

---

## 2026-12-31 — nodes advertise only their own LoadBalancer route

pfSense had eight paths to `nc-prod`'s LB range: four through the control plane,
four through `w1`, none through `w2` or `w3`. Calico's BIRD peers with `add paths on`,
so each node also re-advertised the routes it learned from the other three over the
mesh, with itself as next hop. That made 16 paths, and `maximum-paths 8` kept the
first eight. Traffic still arrived, but only through two nodes.

The BGP filter now rejects routes learned from other nodes. A single-node cluster has
no mesh, so testnode could not have shown this.

---

## 2026-12-31 — two gateway pods on different workers

`nc-prod` had one nginx data-plane pod, so losing its worker would have stopped all
ingress until Kubernetes rescheduled it. The chart now runs two with a hard spread
across usable nodes. testnode patches the count back to one, since a second pod on
its only node protects nothing.

---

## 2026-12-31 — Flux retries a failed tier after 2 minutes

Every Flux Kustomization on both clusters now sets `retryInterval: 2m`. Without it a
failed tier waits its full `interval` (30 minutes) before trying again, which is why
`nc-prod` stayed failed after its certificate was issued (entry below).

---

## 2026-12-31 — `nc-prod` built: the first multi-node cluster

**Related:** [ADR-0041](decisions/0041-renovate-for-pins-dependabot-for-python.md) ·
[ADR-0045](decisions/0045-floating-vms-with-a-preferred-home-host.md) ·
[ADR-0013](decisions/0013-ingress-certs-dns-external-access.md)

**Promotion:** the first `gitops-promote` run pointed `stable` at the digest testnode
was running healthily.

**Build:** `site.yml -e cluster_filter=nc-prod` created the four VMs on their home
hosts, and all three workers joined on the first try. The first run timed out
waiting for the certificate (below); a rerun after the fix finished with 0 failures.

| Check | Result |
|---|---|
| Nodes | 4 Ready, all registered with HA |
| BGP | every node Established with pfSense and with the other three |
| Pods between workers | all 9 pairs, including a 3 MB transfer |
| Storage | `ceph-rbd` written and read back on each worker; one `cephfs` volume shared by all three |
| HTTPS | wildcard certificate valid, chain verified |

**Found: the certificate was blocked by pfSense's DNS redirect.** cert-manager's
self-check of `1.1.1.1`/`8.8.8.8` was sent to PiHole, while the TXT record was live
in public DNS. Two causes:

1. The new nodes were missing from the `AllowedSelectExternalDns` alias.
2. Adding them was not enough. That alias was used in an *inverted redirect*, which
   only skips itself, and the next DMZ redirect caught the queries anyway. The rule
   is now a No RDR rule. All five nodes then reached the real Cloudflare and the
   certificate was issued seconds later.

testnode reached the resolvers directly at first and lost access while the aliases
were being edited. Why it worked before is not known. The 2026-09-05 entry names
`OkayDnsServers` as the alias holding the resolvers; it holds only the PiHole.

**Found: Flux does not retry a failed tier early.** `infrastructure-config` has a
30-minute interval and no `retryInterval`, so after the certificate was issued it
stayed failed until a reconcile was requested by hand.

**Not tested:** live-migrating these VMs, and losing a host.

---

## 2026-12-31 — testnode floats; ceph-csi 3.18.2; worker support and `nc-prod` written

**Related:** [ADR-0045](decisions/0045-floating-vms-with-a-preferred-home-host.md) ·
[ADR-0041](decisions/0041-renovate-for-pins-dependabot-for-python.md) ·
[ADR-0046](decisions/0046-k8s-cephx-keys-stay-on-aes-until-kernel-support.md)

**ceph-csi 3.17.0 → 3.18.2** through Flux. Data written to all three StorageClasses
was read back intact by a second pod. New volumes stayed `Pending` for about two
minutes after the upgrade: the new controller waits for the old one's
leader-election lease (137 s) to expire.

**Floating:** `provision-nodes.yml` registered the running testnode with HA without
restarting it. Changing its home rule moved it to phoenix-2 and back:

| | Out | Back |
|---|---|---|
| Migration time | 31 s | 30 s |
| Pause reported by Proxmox | 38 ms | 64 ms |
| Failed half-second probes, API and Gateway | 1 each | 1 each |
| Failed volume writes | 0 | 0 |

**Found:** `ha-manager migrate` to another host is refused while the home host is up.
Failback would undo the move. Not a misconfiguration.

**Written, not run for real:** worker (k3s agent) support, the promote workflow, and
`nc-prod`'s inventory and Flux entries. Against a fake Proxmox, all four nodes were
created on the right hosts with the right configs, a worker without a server was
refused, and testnode's rendered Ignition was unchanged apart from comments.

**`nc-prod` prerequisites:** its Ceph pool, subvolumegroup and users were created
from the rendered scripts (verify 19/19, both keys `aes`); the stored keys match
Ceph's by fingerprint. Its Cloudflare token sees only its own zone, and its ESO
token exactly its two vaults. pfSense has the new neighbors.

---

## 2026-12-31 — Proxmox's Ceph keys moved to `aes256k`; the Kubernetes keys stay on `aes`

**Related:** [ADR-0046](decisions/0046-k8s-cephx-keys-stay-on-aes-until-kernel-support.md)

**Proxmox:** after the upgrade to Ceph 19.2.7, Proxmox's helper moved the monitor,
daemon, bootstrap and `client.admin` keys to `aes256k`. All three hosts were
restarted one at a time to refresh their clients, then the old admin key was
retired. The two `client.k8s-testnode-*` keys were left alone: Flatcar's kernel
(6.12) can't use the new cipher.

| Check on testnode | Result |
|---|---|
| New RBD and CephFS volumes, before and after the old admin key was retired | mounted, data intact |
| Volumes in use while the node was rebooted | remounted without help, new data intact |
| Flux and pods after the reboot | all five tiers Ready, all pods healthy |
| QEMU guest agent | runs without any configuration; Flatcar ships it |

**Found:** the runbook's rotation command, `ceph auth get-or-create-key`, returns
the existing key and rotates nothing. Corrected. The new steps are untested.

---

## 2026-12-31 — testnode rebuilt from scratch on per-cluster Ceph names

**Related:** [ADR-0044](decisions/0044-per-cluster-ceph-pool-group-and-users.md) ·
[ADR-0038](decisions/0038-three-vaults-platform-secrets-seed-and-sync.md) ·
closes the from-scratch `site.yml` run owed since 2026-10-05

**Ceph:** the original pool, subvolumegroup and two cephx users were checked
empty, then deleted by hand. The rendered setup script created the
`k8s-testnode` set, and verify passed 17/17. The stored keys were matched to
Ceph's by comparing SHA-256 fingerprints, so neither was displayed again.

**Rebuild:** the old VM and Flatcar template were deleted first. The node was
renamed `snoop-a2o` → `k8s-testnode`; `node_number` stayed 50, so its addresses,
MACs and vmid did not change. One `site.yml -e cluster_filter=testnode` run took
about 11 minutes with no failures.

| Check | Result |
|---|---|
| Node | Ready; Flatcar 4757.2.6, k3s v1.36.8 |
| Flux | all five tiers Ready |
| ESO 3.0.0, first from-scratch build | both stores Ready, all three platform Secrets synced |
| Wildcard certificate | issued about 80 s after it was requested |
| HTTPS through the Gateway | valid chain; 404, as no app is installed |
| `ceph-rbd`, `ceph-rbd-retain`, `cephfs` | 20 MB written, then read back intact by a second pod |
| Test namespace deleted | the two Delete volumes went; the Retain volume stayed, `Released` |

**Expected noise on a first build:** each platform ExternalSecret fails a few
times with `ClusterSecretStore … is not ready`, then syncs within seconds. ESO's
webhook also waits about 90 s for its own certificate.

**Found on the way:**
- **The template play reused a stale image.** `get_url` kept a download from
  2026-08-30 in the Proxmox host's `/tmp`, so a "new" template would have been
  four months old. Now `force: true`.
- An error message in the Ceph setup script had unescaped backticks, so bash
  would have run `ceph:` as a command. Fixed.

---

## 2026-12-30 — Ceph names split per cluster; `ceph-rbd-retain` added

**Related:** [ADR-0044](decisions/0044-per-cluster-ceph-pool-group-and-users.md)

Pool, subvolumegroup and cephx users now derive from the cluster key. **Nothing
was run against Ceph**, and no objects exist under the new names yet.
`testnode` holds no volumes (no PVs, PVCs or attachments), so it is renamed too,
at its next from-scratch rebuild; the old Ceph objects are removed after that.

**Tested** in a scratch copy, with fake secrets and a made-up second cluster:

| Case | Result |
|---|---|
| `testnode` and a second cluster | four derived names each; all scripts pass `bash -n` |
| `testnode` pinned to its old names by a `ceph:` override | same commands as the old render |
| First run, no mons or fsid stored yet | renders |
| `cluster_filter` set to one cluster | renders only that one |
| Two clusters sharing a cephx user | refused |
| `cluster_filter` matching nothing | refused |

`ceph-rbd-retain` is the only change in the built `infrastructure-config`, and
the live API server accepted it in a dry run. No volume has used it yet.

**Found on the way:** the runbook said the CephFS user cannot read PVE's files.
That holds through the filesystem only; its `osd` cap covers the whole
filesystem's pools. Corrected.

---

## 2026-12-30 — ESO failure tests: broken refs retry every 7 min, not 16.7; the grant assert fires

**Related:** [ADR-0038](decisions/0038-three-vaults-platform-secrets-seed-and-sync.md) ·
closes two of the three tests owed by the 2026-10-05 entry

**Broken remote ref** (ESO 3.0.0): a throwaway ExternalSecret in its own
namespace, on `onepassword-apps`, naming an item that doesn't exist. No real
ExternalSecret was touched.

| Attempts | Gap before each |
|---|---|
| 2 to 10 | doubling, from under 1 s to 256 s |
| 11 to 16 | **420.4 s, six times running** |

- **The predicted ~16.7 min cap was wrong; it is 7 min.** The 2026-10-04 entry
  said ESO doesn't override controller-runtime's queue. It does:
  `BuildRateLimiter` sets 1 s base, 7 min cap, and is identical in 2.11.0 and
  3.0.0, so this was a misreading, not an upgrade change.
- **Status updates don't bypass the backoff**: the gaps never fell below it.
- **Cost is ~206 calls/day per broken ref, not ~86.** Five at once exceed the
  1,000/day account cap, where the old figure allowed eleven.

**1Password's count agrees with ESO's.** `op service-account ratelimit`, run as
ESO's token, reported 18 reads in the hourly window: 16 failed `Resolve`, 1
`VaultsList`, and 1 `op vault list` from the assert test below. So failed calls
do count. Two back-to-back runs of the command showed the same usage, so it is
free.

**Grant assert:** `bootstrap-cluster.yml` run twice against the live cluster.

| Case | Result |
|---|---|
| Malformed token (`-e eso_op_service_account_token=…`) | refused: "rejected by 1Password" |
| Real token, expected apps vault renamed (`-e eso_apps_vault_prefix=…`) | refused: lists the vaults seen and expected |

The token Secret's `resourceVersion` was unchanged after both; stores, Flux
tiers and the Calico release were undisturbed.

**Not tested:** a well-formed but revoked token, a genuinely over-granted
service account, and the stores' own retry cost with a bad token.

**Still owed:** the from-scratch `site.yml` (rebuild-before-ESO, and first boot
with the k3s download fix), to be run on its own.

---

## 2026-12-30 — Renovate live; vendored files regenerate themselves

**Related:** PR #35 (`scripts/vendor.sh`, required `vendor-check`) · PR #37 (Renovate, `vendor-autofix`) · [ADR-0041](decisions/0041-renovate-for-pins-dependabot-for-python.md)

Docs had said Renovate bumps the pins, but no config existed. It now tracks nine
marked pins plus GitHub Actions.

**Verified:**
- `scripts/vendor.sh` reproduces all five committed vendored files, on macOS and
  in CI. `vendor-check` is a required check on `main`.
- Dry run (Renovate 45.60.1) with old pins put back: every pin found, and
  flux-operator 0.66.0, released that day, held back by the 3-day wait.
- Test PR #36: `vendor-autofix` regenerated the Calico and Gateway API CRDs in a
  signed commit and the PR became mergeable. The commit before it failed.
- Hosted app: the dashboard (issue #38) lists all nine pins. Calico, k3s and
  Flux minors wait for approval; everything else waits for Monday.

**Failures found:**
- Starting `vendor-check` by `workflow_dispatch` after an auto-fix passes, but
  GitHub does not count it towards the PR, which stayed `BLOCKED`. The auto-fix
  job now runs the check itself and posts it as a commit status.
- `separateMinorPatch` split the weekly bundle into two PRs. Fixed with an
  explicit `groupSlug`.
- The hosted app started in **Silent** mode: jobs succeed, but nothing reaches
  GitHub. Switched to Interactive in the Mend portal. That setting is not in
  Git, so check it first if Renovate goes quiet.

**Not yet verified:** `vendor-autofix` on a branch Renovate itself pushed. The
first weekly bundle (due 2027-01-04, includes ceph-csi-operator 1.0.5) tests it.

---

## 2026-12-30 — k3s 1.36.8 on `snoop-a2o`; the download unit had been downgrading k3s

**Related:** PR #34 · [ADR-0005](decisions/0005-flatcar-k3s-sysext-ignition-config-drive.md)

The node was running k3s 1.36.2 although unattended patch updates had worked.
The node's journal gives the sequence:

| Date (UTC) | Event |
|---|---|
| 09-14 | provisioned on 1.36.2; next boot runs 1.36.4 |
| 10-23 | boots 1.36.5 |
| 11-25 | sysupdate installs 1.36.6 and deletes the 1.36.2 image (`InstancesMax=3`) |
| 12-15 | reboot: `k3s-sysext-download.service` finds the seed image missing, re-downloads it, re-points `/etc/extensions/k3s.raw` → **1.36.2** |
| 12-18 | sysupdate installs 1.36.8, deleting the seed again; the reboot that evening downgrades again |

**Cause:** the unit's `ConditionPathExists` tested for the *seed version's* file
instead of for any active image. **Why it was silent:** sysupdate looks at the
newest image on disk, not the active link, so it kept logging "No update needed".

**Fix:** gate on `/etc/extensions/k3s.raw`. Applied by hand on `snoop-a2o`
(existing nodes don't re-read the template) and the link pointed at the 1.36.8
image already on disk, after checking its sha256 against upstream. Proxmox
snapshot with RAM taken first (`pre-k3s-1-36-8`).

**Verified:** node Ready on `v1.36.8+k3s1` 50 s after the reboot command; the
download unit logged *skipped, unmet condition*; all pods, Flux tiers and
`tigerastatus` healthy within about 2 min; BGP `Established`, HTTPS chain valid,
secrets-encryption still enabled. containerd is 2.3.8, CoreDNS 1.15.0.

**Not yet verified:** first boot of a new node with the changed condition (the
owed from-scratch `site.yml`), and an unattended update surviving the seed's
deletion. **Still exposed:** the 2026-12-22 containerd advisories need 2.3.9,
which no k3s 1.36 release ships yet.

**Also found:** the automation token has no `VM.Snapshot`, so snapshots are
taken in the Proxmox UI.

---

## 2026-12-30 — Security upgrades rolled out by Flux alone: Calico, cert-manager, ESO, NGF

**Related:** PR #31 (Python toolchain) · PR #32 (`27ab0f5`) · artifact `latest@sha256:…439385e5102b`

First multi-component upgrade delivered purely by merge → CI sign → Flux, with
no manual reconcile and no `kubectl` or Helm writes during the rollout.

| Component | From | To | Main reason |
|---|---|---|---|
| Calico | 3.32.1 | 3.32.4 | CVE-2026-129109 (critical container escape via the FlexVolume driver), CVE-2026-16789 |
| cert-manager | 1.21.1 | 1.21.4 | two medium advisories; compromised root CA dropped from the image |
| ESO | 2.11.0 | 3.0.0 | GHSA-wqhx-484h-p4r2, GHSA-ghx2-3pvr-6px5 and others |
| Gateway API CRDs | 1.5.1 | 1.7.0 | required by NGF 2.9 |
| NGF | 2.6.7 | 2.9.2 | CVE-2026-66362, five CVEs fixed in 2.9.2, nginx 1.31.11 |

**Timeline (EST):**

| Time | Event |
|---|---|
| 10:16:14 | PR merged |
| 10:16:40 | artifact signed and published |
| 10:18:57 | Flux picked it up on its own 10-minute poll |
| 10:19:17 | `crds` tier Ready |
| 10:20:26 | all four HelmReleases upgraded, first attempt, no remediation |
| 10:20:33 | every tier Ready |
| 10:21:08 | Calico fully rolled, `tigerastatus` all Available |

**Outage: one, ~43 s** (10:20:14 to 10:20:57), measured by an HTTPS probe
through the LoadBalancer IP about once a second. It matches the `calico-node`
restart; the NGF data-plane swap caused no failed probe.

**Verified after:** all pods Ready with no new restarts; BGP session
`Established`; Gateway `Programmed`, HTTPS with a valid chain; both
ClusterIssuers and the wildcard Ready; a forced ESO sync of the Cloudflare token
succeeded under 3.0.0, still `Merge` with no ownerReference. **Not tested:** a
fresh PVC on Ceph, and a new DNS-01 issuance.

**Findings:**

1. **`infrastructure` goes Ready before Calico has rolled.** It did so at
   10:20:26, during the outage and 42 s before Calico was healthy. The
   HelmRelease only covers the operator; the operator rolls `calico-node`
   afterwards, where Flux's `wait` can't see it. Same class of gap as the
   ceph-csi driver pods.
2. **Dependabot covered one alert package of four.** #29 bumped only
   `aiohttp`; `certifi` (critical), `oauthlib` and `multidict` needed a manual
   lock update.
3. **There is no Renovate config in the repo**, though comments and
   `architecture.md` describe Renovate as bumping these pins. Nothing announces
   new cluster component versions, which is how they fell this far behind.

**Still owed:** k3s 1.36.8 (needs a re-provision, so it pairs with the owed
from-scratch `site.yml`); ceph-csi-operator 1.0.5; flux-operator; a Renovate
config.

---

## 2026-10-05 — ESO live on `testnode`: stores Ready, Merge onto the seeded Secrets, flood gate observed

**Related:** [ADR-0038](decisions/0038-three-vaults-platform-secrets-seed-and-sync.md) ·
[ADR-0039](decisions/0039-helm-installs-crds-over-the-apply-limit.md) ·
PR #28 (`cc4452d`) · artifact `latest@sha256:cce5248e…`

The go-live half of the 2026-10-04 entry. Order: 1Password set up per
`ansible/SECRETS.md` → Proxmox snapshot with RAM → `bootstrap-cluster.yml`
on the live cluster → merge → CI sign → Flux.

**`bootstrap-cluster.yml` re-run on a Flux-managed cluster: no disturbance.**
This was the first such re-run. Compared against a baseline taken just
before:

| Check | Result |
|---|---|
| Play | `failed=0`, `changed=4`: Calico CRDs (SSA `force_conflicts`), `cluster-topology` (new `cluster_name`), `external-secrets` namespace + token |
| tigera-operator release | still revision 2, no new revision; live values == committed `values.yaml` (checked before the run) |
| Flux | all Kustomizations + HelmReleases Ready throughout |
| Pods | identical set, identical restart counts |
| ESO token grant | assert passed: sees exactly `homelab-platform-testnode` + `homelab-apps-testnode` |
| Platform Secrets re-seeded from the **new** vault | Cloudflare + both cephx **unchanged**, so the 1Password move was byte-exact |
| `base_domain` from the new item | matches the live wildcard Certificate's dnsNames (compared without printing it) |

**ESO landing:**

| Check | Result |
|---|---|
| HelmRelease | `external-secrets` 2.11.0 installed; controller, webhook and cert-controller Running, 0 restarts |
| CRDs | **all 25 installed by Helm**, including `secretstores`/`clustersecretstores` (~374 KB each). ADR-0039 is now proven by a real install, not just a dry-run |
| Stores | `onepassword-platform` + `onepassword-apps` Valid / Ready |
| ExternalSecrets | all 3 `SecretSynced`, refresh `24h` |
| Merge semantics | same Secrets as before (created 2026-09-14), **no ownerReference**, `userID` retained, no extra keys |
| Everything else | all tiers Ready, wildcard cert Ready, no non-ESO pod restarted |

**Findings:**

1. **The flood gate works as read from the source.** The ExternalSecrets
   applied in the same pass as their store, and were refused *"ClusterSecretStore
   onepassword-platform is not ready"* three times in ~5 s (13.8 s, 14.8 s,
   18.8 s: the controller-runtime backoff). Then they synced. None of those
   refusals reached 1Password: `Resolve` is exactly 3, all `success`.
2. **Store checks cost nothing in steady state; startup costs a few calls.**
   The first sync cost 3 `Resolve` + **6** `VaultsList`. The source predicted
   2 `VaultsList`, one per store. A sample 7 min later, past a full 5-min store
   requeue, showed **no change**, and both stores' `resourceVersion`s held
   steady. So the 6 is a one-time startup cost. The likely mechanism is client
   rebuilds as the first status writes bump `resourceVersion` (the provider
   caches clients by it), but that wasn't isolated.
3. **ESO marks the Secrets it merges into:** label
   `reconcile.external-secrets.io/managed=true` and annotation
   `reconcile.external-secrets.io/data-hash`. That's harmless; Ansible's apply
   leaves them, because it never sets them.

**Rotation round-trip: verified, Cloudflare token.** The token was *rolled*
in the Cloudflare console. Rolling invalidates the old value at once, so the
cluster held a dead token until the sync. Then the new value went into
`homelab-platform-testnode/cert-manager` only.

| Step | Result |
|---|---|
| `force-sync` annotation | Secret updated in ~1 s: value sha256 `9e7a5cf3…` → `c66af4a7…`, new ESO data-hash, still one key, no ownerReference |
| Secret == 1Password | sha256 of the Secret matches sha256 of `op read` on the field (hashes only, never values) |
| Token live at Cloudflare | `GET /zones` succeeds (1 zone). `/user/tokens/verify` fails, the known account-owned-token quirk (`SECRETS.md` §2b) |
| Wildcard re-issue | revision 2, new serial, **but proves nothing**: the order's authorization was `initialState: valid`, reused from 2026-09-14, so no DNS-01 ran |
| Throwaway Certificate for a never-validated hostname | fresh Challenge → *Presented* (TXT written with the new token) → *DomainVerified* → Ready in ~77 s. TXT record cleaned up; Certificate and Secret deleted |

⚠ **Lesson: re-issuing a certificate does not test a DNS-01 credential**
while Let's Encrypt still holds a valid authorization for that name. The
order completes from the cached authorization, in seconds, without
touching DNS. To test the token, issue for a name that has never been
validated (and accept that it appears in CT logs). Check the order's
`authorizations[].initialState`: `valid` means nothing was solved.

**Still owed:** a deliberately broken
remote ref to measure the real retry cadence (expected ~16.7 min at the cap;
faster means status events bypass the backoff); a deliberately wrong token
to see the grant assert fire; and the from-scratch `site.yml` that proves
the rebuild-before-ESO claim end to end.

---

## 2026-10-04 — ESO milestone, repo half: three vaults, seed + Merge, chart-installed CRDs

**Related:** [ADR-0038](decisions/0038-three-vaults-platform-secrets-seed-and-sync.md) ·
[ADR-0039](decisions/0039-helm-installs-crds-over-the-apply-limit.md) ·
[ADR-0040](decisions/0040-whether-infrastructure-config-splits-per-domain.md) (Open) ·
[ADR-0034](decisions/0034-secrets-store-1password.md)

**Status: in the repo, NOT yet live.** It waits on the 1Password setup
(`ansible/SECRETS.md` §1.3–1.4, §2b), then `bootstrap-cluster.yml`, then the
merge. That order is forced: the gitops change substitutes a new
`cluster-topology` key (`${cluster_name}`), and under strict substitution
`infrastructure-config` fails if the key isn't seeded first.

**What was built.** ESO 2.11.0 (OCI chart, `installCRDs: true` +
`helm.sh/resource-policy: keep`) in `infrastructure`. Two ClusterSecretStores
(`onepassword-platform`, namespace-restricted to `cert-manager`/`ceph-csi`;
`onepassword-apps`) and three `creationPolicy: Merge` ExternalSecrets over the
Ansible-seeded platform Secrets, in `infrastructure-config`. The loader learned
to read per-cluster platform vaults (opt-in, labels suffixed `_<cluster>`).
`bootstrap-cluster.yml` seeds ESO's token after checking its grant with
`op vault list`.

**Three findings changed the plan.**

1. **The CRD-size rule was wrong about Helm.** ESO's `secretstores` /
   `clustersecretstores` CRDs are ~374 KB, which the existing rule would have
   vendored. Tested instead, with server dry-runs against `testnode` (nothing
   persisted):

   | Command | Result |
   |---|---|
   | `kubectl create --dry-run=server` (no annotation — Helm's path) | `created (server dry run)` |
   | `kubectl apply --dry-run=server` (client-side apply) | `metadata.annotations: Too long: may not be more than 262144 bytes` |

   The limit is client-side apply's `last-applied-configuration`
   annotation, and Helm writes none. Looking back, the 2026-08-02 Calico
   failure was *"ensure CRDs are installed first"*, an install-contract
   change; the size explanation was attached afterwards. ADR-0039 corrects
   the rationale in 0020/0031. ceph-csi's chart route is open again, which
   is a separate decision.
2. **"Adopt, keep the seed" would have duplicated credentials.** ESO cannot
   read `homelab-infra`, so adopting the Cloudflare token meant a second copy
   in the apps vault, and Ansible would undo half-done rotations. Resolved by
   a third, per-cluster `homelab-platform-<cluster>` vault that both writers
   read (ADR-0038).
3. **Store validation is free; a bad token is not.** From the provider source
   (`providers/v1/onepasswordsdk`, v2.11.0): `Validate()` returns Ready with
   no call, and `NewClient` is cached per store `resourceVersion`. Its one
   vault lookup happens at startup. Steady-state cost is one `Resolve` per data
   entry per refresh: 3/day for the platform secrets at `24h`. A bad token
   retries at reconcile cadence (#4925), hence the grant/validity check
   before seeding.

4. **ESO's retry behaviour has no ESO-side knob.** v2.11.0 has no backoff
   flags and doesn't override controller-runtime's queue. A failing reconcile
   backs off from 5 ms, doubling, to a 1000 s cap, forever: ~86 calls/day
   per failing object. The default-on flood gate is what makes a bad token
   survivable: ExternalSecrets skip the provider while their store is
   NotReady, so only the 2 stores retry (~170/day). A broken remote ref with
   a *good* token is the real amplifier, since its store stays Ready.
   Platform refresh moved 6h → 24h (3 calls/day). The failure table and the
   emergency brake (scale the controller to 0) are in `gitops/CLAUDE.md`.

5. **Placement is by scope, not by delivery** (raised during the 1Password
   setup). `base_domain` moved into the platform `cert-manager` item beside
   the token, because they are one zone scope and must fork together
   (ADR-0035), even though it reaches the cluster via `cluster-topology`, not
   ESO. Ceph topology stays in `homelab-infra`: it is site-scoped, and the
   first `render-ceph-setup.yml` run needs it.

**Loader verified offline** against a stub `op` serving fixture items.
Values arrive suffixed (`cloudflare_api_token_testnode` etc.). A leftover
`cloudflare_api_token` on `control-node` **fails** the new single-home assert,
so the negative case fires. A missing platform item fails with the
platform-vault hint. With the opt-out, only the two fleet items are read.
`bootstrap-cluster.yml` and `render-ceph-setup.yml` pass `--syntax-check`.
`kubectl kustomize` builds both tiers, and `flux envsubst --strict` resolves
`homelab-{platform,apps}-testnode`.

**Owed, live:** `ClusterSecretStore`s Ready; each platform ExternalSecret
`SecretSynced` with **Merge** on a pre-existing, unlabelled Ansible Secret
(confirm ESO reads it without managing its lifecycle); a rotation round-trip
via `force-sync`; the grant assert run against the real token, plus a
deliberately wrong token to see it fire; cert-manager and ceph-csi unaffected
throughout; how a transient 1Password error moves the Ready condition
(ADR-0040's first question); and **the backoff in practice**. Break one
remote ref deliberately and read `externalsecret_provider_api_calls_count`
over an hour. It should settle to one attempt per ~16.7 min. A faster
cadence would mean status-update events are re-queuing it past the backoff,
which is the likely #4925 mechanism.

---

## 2026-10-04 — Retired the #12890 RBAC workaround: it was never needed on v3.32.1

**Related:** [ADR-0019](decisions/0019-k3s-1.36-calico-3.32.1-version-pair.md) ·
[ADR-0018](decisions/0018-calico-bgp-replaces-metallb.md) ·
[projectcalico/calico#12890](https://github.com/projectcalico/calico/issues/12890)

ADR-0019's removal criterion (a) is met, and has been from the start.
Upstream closed #12890 on 2026-08-04: the fix is tigera/operator#4775,
cherry-picked as #4776 into operator **v1.42.1**. Calico v3.32.0 pinned
v1.42.0, the one affected release; **v3.32.1 pins v1.42.3**, and that is what
`testnode` runs.

**Why we got it wrong.** The workaround's "NOT FIXED IN v3.32.1" came from
reading RBAC changes on the calico repo's `release-v3.32` branch. Under an
operator install the `calico-kube-controllers` ClusterRole is generated by
**tigera/operator**, a different repo, so the fix could never have shown up
there. Nor was the failure ever observed at v3.32.1. The workaround was
pre-applied, and the 2026-08-16 entry already said a passing `can-i` "does NOT
prove upstream is still broken". The lesson: for operator-installed Calico,
check RBAC in tigera/operator at the operator version the Calico release
pins, in `charts/tigera-operator/values.yaml`.

**Live check on `testnode`, workaround removed by hand first** (Flux's
`infrastructure` Kustomization suspended so it couldn't restore it):

| Check | Result |
|---|---|
| Operator-owned `calico-kube-controllers` ClusterRole (owner `Installation/default`) | grants `ipamconfigs` + `ipamconfigurations` on `projectcalico.org` and `crd.projectcalico.org`, verbs get/list/create/update/delete/watch, the same as the workaround |
| `kubectl auth can-i {get,list,watch,update} ipamconfigs.crd.projectcalico.org --as=…:calico-kube-controllers` | `yes` for all four (`projectcalico.org` says `no` only because the aggregated API serves no `ipamconfigs` resource) |
| kube-controllers restarted, so its watches re-establish under the upstream role alone | rolled out; no `forbidden` or `ipamconfig` errors in its logs |
| Fresh `LoadBalancer` Service in a throwaway namespace | allocated from `${lb_range}` in ~8 s; namespace deleted afterwards |

**Removed:** `gitops/infrastructure/calico-bgp/kube-controllers-ipamconfigs-rbac.yaml`
and its `resources:` entry; the Ansible prime task; and the
`SubjectAccessReview` assert in `bootstrap-cluster.yml`. The assert went
deliberately rather than being kept as a regression guard: the operator now
grants the resource on purpose, so a regression is unlikely enough not to
justify a bootstrap step. The manual `can-i` survives as a diagnostic hint in
`ansible/README.md`, where `pending` LB IPs are already triaged. Reference
docs and ADR-0019's status updated. ADRs 0016, 0018 and 0029 and the eBPF
trial record are left as written.

---

## 2026-10-04 — Looked at oMLX and LLMKube for the Mac tier; recorded as two Open ADRs

**Related:** [ADR-0036](decisions/0036-whether-omlx-replaces-vllm-mlx-and-llama-swap.md) (Open) ·
[ADR-0037](decisions/0037-whether-llmkube-manages-mac-models.md) (Open) ·
[ADR-0002](decisions/0002-vllm-mlx-behind-llama-swap.md) ·
[ADR-0001](decisions/0001-native-inference-on-the-mac.md) ·
[ADR-0013](decisions/0013-ingress-certs-dns-external-access.md) ·
[ADR-0014](decisions/0014-observability-managed-backend.md)

Nothing built and nothing decided. This was a look at new technology for a
tier that comes after the cluster stack. Recorded as two records rather than
one because oMLX stands on its own: if LLMKube is rejected, the oMLX question
shouldn't be reverted with it.

Checking the evaluation notes against existing records turned up four things
the notes got wrong or left out, now carried in the ADRs:

| Found | Where it landed |
|---|---|
| The notes had ESO delivering the metal-agent's credential. ESO only creates `Secret`s inside the cluster, and the agent runs on the Mac, outside it. The Mac's half comes from Ansible reading 1Password. | ADR-0037, "What adopting it would change" §3 |
| LLMKube reverses two properties earlier records treat as fixed: the Mac as a passive backend with no cluster credential (0001), and firewall-scoped `:8080` (0013), which the 0.10.0 relay replaces. | ADR-0037, framed as partial supersessions to accept explicitly |
| Pinning models against oMLX's LRU eviction was raised only as an LLMKube question. It's an oMLX question first: ADR-0002's "never swap the core" applies whatever engine is used. | ADR-0036's test, criterion 2 |
| ADR-0014's Mac-tier metrics line names vllm-mlx's `/metrics`. That's stale as soon as oMLX is chosen, with or without LLMKube. | ADR-0036, Consequences |

Upstream claims (oMLX's feature set, LLMKube's 0.10.x RBAC and relay model)
are unverified. Both records list them to re-check before deciding.

---

## 2026-09-14 — From-scratch `site.yml` on 1Password: cluster `testnode` up clean

**Related:** [ADR-0034](decisions/0034-secrets-store-1password.md) ·
[ADR-0033](decisions/0033-secrets-fact-broker.md) ·
[ADR-0028](decisions/0028-gitops-delivery-signed-oci-syncless-fluxinstance.md) ·
[ADR-0026](decisions/0026-per-cluster-derivation-from-index.md).

First full provisioning run with 1Password as the only store, on the renamed
cluster, from a deleted cluster and an empty Proxmox. This is the evidence the
cutover record could not have on its own: the parallel-run gate proved the two
stores held the same values, but only a real `site.yml` proves every secret is
consumed correctly *by the things that use it*.

| Check | Result |
|---|---|
| node | `snoop-a2o` Ready, k3s `v1.36.2+k3s1` |
| Flux tiers (crds, infrastructure, infrastructure-config, apps, flux-system) | all Ready on `latest@sha256:73147bae` |
| HelmReleases | cert-manager 1.21.1, NGF 2.6.7, tigera-operator v3.32.1 — all Ready |
| pods | zero not-Running, cluster-wide |
| StorageClasses | `ceph-rbd` (default) + `cephfs`, both drivers Running |
| wildcard `Certificate` | `True` |
| bootstrap-seeded Secrets | `cluster-topology`, `cloudflare-api-token`, both cephx keys |

**What the green results prove about the store change**, which is the point of
recording them rather than just "it worked":

- **The wildcard cert issued**, so the Cloudflare API token reached cert-manager
  from 1Password intact — a truncated or mis-copied token fails ACME, loudly.
- **Both ceph-csi drivers are Running and the two cephx Secrets are seeded**, so
  the concealed fields came across byte-exact; a wrong key fails at *attach on
  the node*, not at PVC creation, so this is a real check.
- **LB IPAM allocated an address**, so `cluster-topology` substitution worked —
  which means the topology values survived the store change and the
  `postBuild.substituteFrom` path is intact.
- **Flux reconciled the artifact built from the renamed path**, confirming the
  `gitops/deployment/<cluster>/` rename landed end-to-end: artifact digest
  verified before the run, and the running cluster reports that same digest.

**LoadBalancer reachability: verified.** TCP 443 open from the control node,
`HTTP 301` on :80 (the https redirect), and `HTTP 404` over HTTPS with correct
SNI — which is the *right* answer: the Gateway is serving, and nothing matches
yet because `apps/` is still empty. BGP session `Established`, with Calico
exporting the aggregated LB supernet to the peer
(`serviceLoadBalancerAggregation: Enabled`, so the `/24` rather than
per-service `/32`s).

⚠ **This was first recorded as NOT reachable. That was a bad test, not a bad
cluster** — and the mistake is reusable enough to keep:

- `curl https://<LB-IP>/` sends **no SNI**, and a hostname-listener Gateway
  rejects it with `tlsv1 unrecognized name`. A pass/fail check on curl's exit
  status **cannot distinguish that from having no route** — both simply fail.
- `ping` to a service IP is **not answered under the eBPF dataplane**, so a
  silent ping proves nothing here. Treating it as corroboration turned one
  ambiguous signal into false confidence, and cost a needless pfSense re-paste.
- The checks that actually discriminate: `nc -z <LB-IP> 443` for **routing**,
  and `curl --resolve <host>:443:<LB-IP>` for **serving**. The first isolates
  the network path; the second supplies the SNI the Gateway requires.

Same standing rule this repo already applies to asserts — *a test whose failure
mode is indistinguishable from success is not a test* — applied to a
reachability probe rather than to an assert.

**Four Touch ID prompts**, one per play, as designed: the load task is included
once per play and there is no stored token anywhere on the control node.

**Leftover to sweep:** `ansible/.kube/homelab.config` from the old cluster is
stale and git-ignored; the live one is `testnode.config`.

---

## 2026-09-13 — 1Password cutover verified; Bitwarden deleted

**Related:** [ADR-0034](decisions/0034-secrets-store-1password.md) (now Accepted,
verified) · [ADR-0033](decisions/0033-secrets-fact-broker.md) ·
[ADR-0027](decisions/0027-control-node-secrets-bws-runtime.md) (superseded, and
now with no code left behind it).

Vaults created and the `control-node` item populated by hand from the rendered
import template. Gate run against **both live stores** before deleting anything.

| Check | Result |
|---|---|
| `render-frr-config.yml` under each backend | byte-identical |
| `render-ceph-setup.yml` under each backend | byte-identical |
| all 29 secrets compared value-by-value | 28 shared names, **0 differing**; only delta = the expected cluster rename, value confirmed intact |
| renders after the teardown vs during the gate | identical — removal changed no behaviour |

⚠ **The byte-identical render is necessary but NOT sufficient, and that nearly
mattered.** Those two templates only consume part of the store — nothing in
either touches `proxmox_api_*`, `ssh_authorized_keys` or the k3s join token. A
mistyped Proxmox token would have passed the documented gate cleanly and failed
later, at provision time, against a store with no fallback left. So the gate was
widened to compare every value across both backends, printing names and counts
only — never a value, never a hash of one. It is the check worth keeping in mind
for any future store move: *diff the whole store, not just what today's
templates happen to render.*

Auth is the desktop app integration: **29 secrets in one `op item get`, and no
token stored anywhere on the control node.**

**Bitwarden removed in full** on ADR-0034's own criteria, all in one commit:
the backend task, both `library/bws_secret*.py` modules (and the `library/`
directory), the `library =` line in `ansible.cfg`, `bitwarden-sdk` from
`pyproject.toml` + `uv.lock`, the `bws_*` vars and `secrets_backend`, the
one-shot import renderer, and SECRETS.md's migration/cutover sections.

**A simplification worth noticing.** `tasks/load-secrets.yml` stopped being a
dispatcher and became the loader. ADR-0033 aimed for "the store is reachable
from exactly two files — the module and the load task"; with the `op` CLI there
is no custom module, so it is now **one file**, and `ansible.cfg` needs no
`library =` path at all. The store change bought that, not just a vendor swap.

⚠ **Not code, still outstanding:** delete the `BWS_ACCESS_TOKEN` / `BWS_ORG_ID`
Keychain items and the Bitwarden machine account. Until then a live credential
exists for a store nothing reads.

---

## 2026-09-13 — Renamed the k3s cluster `homelab` → `testnode`

**Related:** [ADR-0026](decisions/0026-per-cluster-derivation-from-index.md)
(the cluster key and what derives from it) ·
[ADR-0034](decisions/0034-secrets-store-1password.md) (the vault it renames) ·
[ADR-0028](decisions/0028-gitops-delivery-signed-oci-syncless-fluxinstance.md)
(the Flux entrypoint path).

The cluster key is load-bearing: it names the kubeconfig cluster/user/context,
`.kube/<cluster>.config`, the Flux entrypoint `gitops/deployment/<cluster>/`,
the per-cluster secrets `k3s_token_<cluster>` / `k3s_tls_sans_<cluster>`, and
now the apps vault `homelab-apps-<cluster>`. All moved together.

⚠ **`homelab` means two different things in this repo, and a blind
find-and-replace would have broken the second.** The ESTATE is `homelab-infra`
— the repo (`ghcr.io/nighlabs/homelab-infra`), ADR-0027's project name, and the
`homelab-` vault prefix — and it does **not** move. Only the *cluster* named
`homelab` did. The sweep was anchored on `\bhomelab\b(?!-)` so `-infra` /
`-apps` / the prefix were protected, and `docs/decisions/` + `docs/worklog.md`
were excluded as records.

⚠ **Two things that regex missed, both worth knowing:**

- **`\b` does not match between `_` and a letter**, so `k3s_token_homelab` and
  `k3s_tls_sans_homelab` were silently protected — exactly the fields that most
  needed renaming. Caught by grepping `_homelab\b` afterwards rather than by
  trusting the sweep.
- **`homelab-admin`** is the kubeconfig USER, derived as `<cluster>-admin`, so
  the `(?!-)` guard protecting the estate prefix also protected it. Fixed
  separately.

**A side benefit:** no cluster is named after the estate any more, so vault
names stop repeating themselves — `homelab-apps-testnode`, not
`homelab-apps-homelab`. Worth keeping that way; a cluster named for the estate
is what made `homelab-infra` / `homelab-apps` read as a matched pair when they
sit on different axes.

**The old store cannot be renamed, so the import renderer does it.** Bitwarden
still holds `k3s_token_homelab` and its write machine account was deleted after
the last migration (ADR-0027), so `render-1password-import.yml` gained an
explicit one-shot `op_field_renames` map — labels only, values byte-for-byte —
which prints what it renames before anything is written. Without it the import
would have created `k3s_token_homelab` in a repo whose only cluster is
`testnode`, and provisioning would have stopped at preflight *after* the vault
was already populated wrongly. Verified: `k3s_token_homelab -> k3s_token_testnode`,
still classified `clusters` / CONCEALED.

**Verification.** `render-frr-config.yml` diffs against the pre-rename baseline
in **names only** — peer group, prefix-lists (`HOMELAB-IN` → `TESTNODE-IN`) and
comments. ASN 64601, the LB range and every node address are byte-identical,
confirming ADR-0026's property that cluster-scoped values derive from `index`
and not from the name. `render-ceph-setup.yml` is completely unchanged, which is
the expected result for a site-scoped artifact (ADR-0035). All playbooks
syntax-check.

⚠ **Two follow-ups this creates:**
1. **pfSense must be re-pasted.** The peer-group and prefix-list names changed
   on the router side; the node addresses and ASNs did not. Until then FRR still
   has `homelab`-named objects.
2. **The running cluster is not renamed in place.** `gitops/deployment/homelab/`
   moved, so the live cluster's Flux root points at a path the artifact no
   longer contains. This is a re-provision, which is the plan anyway.

---

## 2026-09-12 — Moved the secret store to 1Password, read with the `op` CLI; the control node now keeps no secret zero

**Related:** [ADR-0034](decisions/0034-secrets-store-1password.md) (new) ·
[ADR-0032](decisions/0032-secrets-store-1password-migration.md) (answered) ·
[ADR-0027](decisions/0027-control-node-secrets-bws-runtime.md) (superseded) ·
[ADR-0009](decisions/0009-secrets-aescbc-and-eso-bitwarden.md) (layer 2 only) ·
[ADR-0033](decisions/0033-secrets-fact-broker.md) · Code:
`ansible/playbooks/tasks/load-secrets*.yml`,
`ansible/playbooks/render-1password-import.yml`, `ansible/SECRETS.md`.

ADR-0032 raised this as an Open question and stopped there. Decided in favour,
and implemented the control-node half the same day — the broker seal above is
what made it a two-file change instead of a ~40-site sweep.

**Three reversals, all deliberate, all recorded rather than glossed:**

| Reversed | Because |
|---|---|
| ADR-0027: "shelling out is brittle **when the SDK is already a dependency**" | It isn't. 1Password's Python SDK would be a *new* 0.x dep with breaking minors and a native libssl/glibc requirement; `op` is a static Go binary and `--format json` is a contract, not a scraped table. |
| ADR-0027: grouping rejected because **"a BWS secret has no fields"** | 1Password items have typed, labelled fields. The premise is void, so grouping is now correct rather than a JSON hack — and it is what keeps the call count at one per item. |
| ADR-0032: **"do not make `op` biometrics the default"** | Overruled *for the control node only*. Secret zero doesn't relocate — it ceases to exist. ESO still uses a scoped service account, because a pod has no desktop app. |

**The auth change is the one worth remembering.** With the desktop-app
integration there is no token on disk, in a keychain, or in the repo. The trade
is real and is stated in the ADR: `op` then authenticates as the operator, with
read/write on every vault they own. It is acceptable because the operator at the
keyboard already had that access — the token was a boundary against a stolen
laptop, not against them, and a silently-readable Keychain item was a *worse*
answer to that threat than Touch ID plus a session timeout. It also deletes the
immutable-grant trap from this side: with no control-node service account, the
only fixed grant left is ESO's.

**Migration by rendering, not retyping.** `render-1password-import.yml` reads
the old store and renders a 1Password item template — same shape as
`render-ceph-setup.yml`, same reason. ⚠ A *template file*, not `op item create
name=value`, because 1Password's own CLI warns that assignment statements are
visible in argv and shell history. It renders rather than writes because
creating the item needs write access, which no run-time credential here has.

**Verification so far** (live BWS store, 29 secrets, against a `.frr`/`.ceph`
baseline taken before any change):

| Check | Result |
|---|---|
| Import renderer output | valid item JSON; 29 fields → 6 sections, **nothing** in the catch-all (asserted, not observed); labels unique; both STRING and CONCEALED present |
| Bitwarden backend through the new dispatcher | byte-identical renders, re-checked after every commit — the control for the whole migration |
| 1Password path reaches `op` | reports desktop-app mode and the correct "enable the integration" instruction with no account configured; `op` 2.39.0 clears the >= 2.18.0 assert |
| `--syntax-check`, all seven playbooks | pass |

⚠ **The parallel run has NOT happened** — no vault or item exists yet. Until
`render-frr-config.yml` and `render-ceph-setup.yml` are byte-identical under
*both* backends, the Bitwarden half stays. ADR-0034 lists what gets deleted, and
it is deleted together.

**Two findings that outlive the migration:**

- ⚠ **A latent ADR-0027 bug, exposed the first time it mattered.** The Keychain
  `pipe` lookup turns `security`'s exit-44 into a hard AnsibleError *while
  resolving the variable* — before the assert that explains how to create the
  item. So on any machine without the item, the carefully-written "here is the
  `security add-generic-password` command" message **could never render**; you
  got `lookup_plugin.pipe(...) returned 44`. Same shape as the
  `render-ceph-setup.yml` trap found hours earlier: a good error message behind
  a failure that fires first. Fixed on the 1Password path; the masking cost (a
  locked keychain now reads as "no token") is named in the fail_msg.
- ⚠ **`op` treats the PRESENCE of `OP_SERVICE_ACCOUNT_TOKEN` as mode selection.**
  Exporting it empty selects service-account mode and then fails to
  authenticate, instead of falling back to the desktop app — and the resulting
  error talks about a bad token on a machine that was never meant to have one.
  The task therefore builds the environment conditionally rather than passing
  `""`. Caught by reasoning about the fallback, not by hitting it.

**Also corrected while sweeping:** "ESO sits below cert-manager" is now **false**
— no in-cluster server, no certificate — so both copies of that rule were
replaced, each noting where it came from so it isn't reinstated from memory.
`cluster-topology` was split into its own bullet: it had been written as a rider
on that chain, but survives for unrelated reasons (one-pass tier application;
Calico primed before Flux), and leaving it attached to a now-false claim would
have made it look retired. The `infrastructure-config` split question lost its
only hard forcing edge as a result, and is now coupled to the ESO-adoption
question — they must be decided together.

⚠ **The sweep was scoped by explicit file list**, never `grep -rl | xargs`:
`docs/worklog.md` is append-only and `docs/decisions/*` are records. ADR-0032
warned about exactly this.

**Corrected on review: the apps side is now ONE VAULT PER CLUSTER.** The first
pass carried ADR-0027's single shared apps project straight across. That shape
was a **budget artefact, not a judgement** — BWS capped the free tier at 3
projects / 3 machine accounts, which is the same squeeze that forced deleting
its migration write account. 1Password allows 100 service accounts and unlimited
vaults, so the per-cluster split the blast-radius argument always wanted is
simply affordable: `<cluster>-apps`, one ESO service account each, and
`eso_op_service_account_token_<cluster>` in the infra vault, cluster-suffixed
exactly like `k3s_token_<cluster>` (ADR-0026). ⚠ The infra vault stays
**fleet-wide** on purpose — the control node provisions every cluster, so
splitting it would fragment one Proxmox credential across vaults the same actor
reads anyway. No code change: the loader reads one vault and that is still
correct; ESO's SecretStore names its own.

⚠ **A guard added with it.** `render-1password-import.yml` renders ONE item
holding every secret, titled `op_items[0]` — right for the migration (BWS had
29 flat secrets, no items), wrong the moment `op_items` grows for the ESO item,
when the extra titles would be silently ignored and their fields swept into the
first item. It now refuses, and says the real answer: by then this one-shot play
should already be deleted. Verified both ways.

⚠ **Vault naming settled before anything was created:** `homelab-` + scope +
(cluster) — `homelab-infra`, `homelab-apps-<cluster>` — so they group in
1Password and state their own scope. Two forms were rejected. `<cluster>-apps`
gave `homelab-infra` + `homelab-apps`, which read as a matched pair while
sitting on **different axes** (the first is named for the REPO and is
fleet-wide; the second for the CLUSTER KEY) — at cluster #2 that becomes
`homelab-infra`, `homelab-apps`, `edge-apps` and invites reading the infra vault
as cluster `homelab`'s. And `k8s-`, because `homelab-infra` holds the Proxmox
API token, SSH keys, Ceph credentials and the FRR password, and ADR-0001 keeps
the Mac tier out of Kubernetes — so that prefix would be wrong twice over. Free
to settle because no vault existed yet; the same class of mistake as a guard
whose stated reason doesn't match its actual scope, which this session has now
hit three times.

**Raised while reviewing the vault layout: a THIRD scope the repo doesn't have**
— [ADR-0035](decisions/0035-site-scope-multiple-proxmox-clusters.md), Open.
Everything is fleet-wide or per-k3s-cluster today, but `proxmox_*`, `ceph_*` and
`dmz_*` are neither: they belong to a **site** (one Proxmox cluster + its Ceph +
its L2), and several k3s clusters can share one. Nothing is wrong today — there
is one of each — but the assumption was stated as a *fact* in two places, which
is the expensive kind. ⚠ Concretely: the global `node_number` uniqueness assert
is justified in `load-node-map.yml` by "all clusters share the DMZ/Ceph subnets
and the Proxmox vmid space", so at site #2 it goes from correct to
**wrong-by-being-too-strict** — it would reject a valid node map, and the
tempting fix (loosen the assert) is the wrong one. Both sites of that assumption
are now labelled and point at the ADR.

**Three of its rules were settled on review (2026-09-13), leaving only the
implementation open:**

- ⚠ **`node_number` / hostname uniqueness stays GLOBAL — but as a REQUIREMENT,
  not as a consequence.** The distinction is the whole value here. The old
  justification ("all clusters share the DMZ/Ceph subnets and the vmid space")
  expires at site #2, which would make a correct guard look wrong and invite
  someone to loosen it. The rule is kept on new footing: a node may move to
  another Proxmox node, another site, or a completely separate network, and a
  globally unique number means such a move is never an identity change. The
  assert is untouched; only its reason changed, in both places that stated it.
- ⚠ **`cloudflare_api_token` is ZONE-scoped, not fleet-scoped.** `vars.yml`
  undersold it as forkable "if per-cluster revocation is wanted" — it is a
  **correctness** constraint: the token is restricted to specific zone
  resources, so a token for zone A cannot solve DNS-01 for zone B. It is one
  scope with `base_domain` and they must fork together, or a cluster can name a
  hostname it cannot get a certificate for. Subdomains of one zone keep a single
  token serving everything.
- **Vaults are for access, suffixes are for description.** Considered using
  per-site vaults as the namespace (bare `proxmox_api_host` in each) and
  rejected it for now: the control node provisions *every* site, so there is no
  access boundary to draw, and a per-site vault would be a namespace wearing an
  access-control costume. It would also fork ADR-0033's flat `secrets` contract
  into two shapes. ⚠ Revisit if a scoped-per-site operator ever becomes real —
  that would make sites a genuine boundary, exactly as clusters are for ESO.

The reassuring half: the *store* needs no new machinery. Field labels are a flat
global namespace suffixed by owning scope (`proxmox_api_host_<site>` alongside
`k3s_token_<cluster>`), items are organisational only — ⚠ they cannot be the
namespace, because labels must be globally unique across items — so the loader,
the broker and `secret_names` are untouched. That falls straight out of
ADR-0033's flat `secrets` shape.

**Open, and it is a subscription question rather than an engineering one:**
1Password's daily cap is **per account, shared across every service account** —
1,000/24h on Individual/Families. Ansible is nowhere near it (~4 calls per
`site.yml`). ESO would be: ~480/day at the default `1h` refresh with 20
`ExternalSecret`s, and per external-secrets#4925 an invalid token can exhaust a
*daily* quota at retry cadence in ~20 minutes. Set `refreshInterval`
deliberately at that milestone, and re-evaluate the plan tier.

---

## 2026-09-12 — Sealed the secrets broker: `secret_names` published, `bws.*` gone from call sites, fact renamed to `secrets`

**Related:** [ADR-0033](decisions/0033-secrets-fact-broker.md) (now Accepted, verified) ·
[ADR-0027](decisions/0027-control-node-secrets-bws-runtime.md) ·
[ADR-0026](decisions/0026-per-cluster-derivation-from-index.md) ·
Code: `ansible/playbooks/tasks/load-secrets.yml`,
`ansible/inventory/group_vars/all/vars.yml`, `ansible/inventory/hosts.yml`,
`ansible/roles/flatcar_vm/tasks/preflight.yml`,
`ansible/playbooks/render-ceph-setup.yml`.

Implemented as argued, in two commits — the seal, then the rename — because a
~40-site mechanical rename folded into a behavioural change is an unreviewable
diff.

**The seal.** `secret_names` is published from the `names` list the module was
already returning and already printing. The two *structural* sites were rewritten
against it and now read no secret value at all; the two plain leaks
(`proxmox_ssh_addr`, `proxmox_ssh_user`) got brokered variables.

⚠ **One thing the ADR did not anticipate.** `render-ceph-setup.yml`'s CephFS-name
assert could not simply move to the brokered `ceph_csi.fs_name`: reading *any*
key of `ceph_csi` templates the whole dict, and on a first run `ceph_csi.mons`
calls `.splitlines()` on an absent secret and raises a Jinja error in place of
the carefully-worded `fail_msg` — the very trap the original `bws.ceph_fs_name`
dereference existed to dodge. Fixed with a standalone `ceph_fs_name` broker
(one reference to the secret, `ceph_csi.fs_name` sourced from it). The assert
also relies on `assert` short-circuiting on the first false condition, so the
presence test must be listed *before* the length test; that ordering is now a
comment at the site, because it is invisible otherwise.

**Verification** (live store, 29 secrets):

| Check | Result |
|---|---|
| `render-frr-config.yml` + `render-ceph-setup.yml` byte-identical to a pre-change baseline | pass, after the seal **and** again after the rename; `changed=0` both times |
| `k3s_tls_sans_*` assert still fires | pass — poisoned with a `k3s_tls_sans_ghost` name via `-e`, failed naming `ghost`, aborted in preflight before any Proxmox call |
| new name-list gates vs the old dict gates | identical on every secret; `secret_names` sorted and equal to `secrets.keys()` |
| `--syntax-check` on all seven playbooks | pass |

**Lesson, and it cost a failed run.** The rename swept `bws.`, `` `bws` ``,
`bws[` and `) in bws` — but not the `set_fact` **key** `bws:` itself, which is
the one place the name is defined rather than used. Every consumer moved to
`secrets` while the fact was still published as `bws`, and the whole repo failed
with `'secrets' is undefined`. A rename regex that covers every *reference* and
misses the *definition* fails 100% of the time, which is the good case — caught
by simply running the safest play. The byte-identical baseline is what made
"caught immediately" possible.

**Not done here, deliberately:** the `bws_*` connection variables, the
`bws_secrets` module and the `bws_fetch` register still name Bitwarden. They
describe the vendor connection, and go with the store rather than with this
record — so `grep -rn 'bws' ansible/` is expected to be non-empty until it does.

---

## 2026-09-12 — Explored replacing BWS with 1Password; found two claims already wrong

**Related:** [ADR-0032](decisions/0032-secrets-store-1password-migration.md) (Open) ·
[ADR-0033](decisions/0033-secrets-fact-broker.md) (Proposed) ·
[ADR-0027](decisions/0027-control-node-secrets-bws-runtime.md) ·
[ADR-0009](decisions/0009-secrets-aescbc-and-eso-bitwarden.md) ·
[ADR-0021](decisions/0021-topology-blinding-postbuild-substitution.md)

No migration performed and none decided. Recorded as an Open ADR because the
investigation turned up things that outlive the question, and because the
answer gets more expensive after the ESO milestone rather than before.

**Two corrections landed, both true regardless of any store change:**

| Found | Fix |
|---|---|
| `tasks/load-bws-secrets.yml` claimed Keychain unlock "is Touch ID rather than a typed passphrase". `vars.yml` says the opposite, in detail, and is right — `security` has no biometry flag. | Comment rewritten, pointing at the authoritative note. |
| The "ESO cannot be pulled earlier" chain is written as SDK Server → cert → **Gateway → LoadBalancer IP → BGP**. The last two links do not belong: this cluster issues by **DNS-01**, which solves with no inbound path. Gateway and LB IP are what *serving* the wildcard needs, not *issuing* it. | Reference text corrected in root `CLAUDE.md` and `architecture.md` §3.6. ADR-0009/0021 left standing — records are not edited to change the past; ADR-0032 carries the correction. |

The second one also cost `cluster-topology`'s stated justification, so the
reference text now gives the two reasons that actually hold: a tier applies in
**one pass with no intra-tier ordering**, so a Secret produced by a controller
inside `infrastructure` can never be a `postBuild` source for `infrastructure`;
and Calico is Ansible-primed from the same values before Flux exists (ADR-0016).
The conclusion — permanently Ansible-seeded — was never in doubt; only the
argument for it was wrong.

**On the swap itself.** `feat/eso` was zero commits ahead of `main` with a
clean tree, so the cluster half is greenfield — not a migration, just a
different choice at an unstarted milestone, and the cheaper one there (the
1Password SDK provider runs **no in-cluster server**, so no Deployment,
Service, `Certificate` or image digest). The control-node half is ~3–4 days,
more than half of it prose.

⚠ The finding that would decide it: 1Password's daily rate limit is **per
account, shared across every service account** — 1,000/24h on
Individual/Families. Ansible fits easily (~20 calls per `site.yml` with grouped
items). ESO does not: ~480/day at the default refresh with 20 `ExternalSecret`s,
and per external-secrets#4925 an invalid token consumes quota at retry cadence
and can exhaust a **daily** limit in ~20 minutes — locking out ESO *and* the
control node, including the playbook that would fix it. Below Teams this is a
regression against BWS's undocumented-but-burst-shaped throttling.

One genuine reversal is available if it proceeds: ADR-0027 rejected grouping
secrets because *"a BWS secret has no fields"*. 1Password items have typed,
labelled fields, so that premise is simply void — grouping by purpose becomes
correct rather than a JSON hack, and it is also what keeps the call count down.

**ADR-0033 split out deliberately.** Grepping for consumers showed the `bws`
fact escaping its `vars.yml` broker in four files. Two are ordinary omissions;
two are **structural** — `preflight.yml`'s `k3s_tls_sans_*` guard and
`render-ceph-setup.yml`'s presence checks ask questions about the *set of
secret names*, which a brokered value cannot express, so there is no correct
way to write them today. The module already returns a safe-to-log `names` list
that is printed but never published as a fact. Publishing it as `secret_names`
fixes both, and drops those tasks out of the `no_log` blast radius of a
structure whose values they never read. Correct either way, so it is not
buried inside the contested decision.

---

## 2026-09-07 — ceph-csi live against the Proxmox Ceph: both StorageClasses provisioning, RBD on krbd

**Related:** [ADR-0006](decisions/0006-ceph-csi-external-proxmox-ceph.md) ·
[ADR-0031](decisions/0031-ceph-csi-operator-vendored-manifests-not-helm.md) ·
[`proxmox-ceph-k8s-setup.md`](proxmox-ceph-k8s-setup.md) ·
`gitops/{crds,infrastructure,infrastructure-config}/ceph-csi*` · commit `0d3b44c` (#16)

ceph-csi-operator **v1.0.4** against the existing Proxmox Ceph (**Squid
19.2.3**), with `ceph-rbd` (RWO, **cluster default**) and `cephfs` (RWX). The
last infrastructure controller before ESO.

The Ceph side is a new kind of artifact here: a generated-then-run-by-hand
procedure ([`proxmox-ceph-k8s-setup.md`](proxmox-ceph-k8s-setup.md) +
`render-ceph-setup.yml`), the same shape as the pfSense/FRR runbook and for the
same reason — live production gear with no safe automation path. Concretely:
`ceph` reads `/etc/pve/ceph.conf` out of pmxcfs (root-only), the `provisioner`
SSH user's sudo is scoped to `qm`, and **cephx user creation is not in the
Proxmox API at all**.

| Evidence | |
|---|---|
| Ceph side | `ceph-k8s-verify.sh` **16/16 PASS** on `phoenix-1`: pool `k8s-rbd` size 3/min_size 2/app rbd, subvolumegroup `k8s` at `/volumes/k8s`, all 7 caps on both users, plus the negative check (RBD osd cap pool-scoped, no wildcard) |
| Guardrail | `k8s-rbd` is **not** registered as a PVE storage — Proxmox cannot place VM disks in the Kubernetes pool |
| Path | 3 mons reachable on msgr1+msgr2; **jumbo 8996 end-to-end, DF, unfragmented**; `rbd.ko`/`ceph.ko`/`libceph.ko` present on Flatcar 6.12.102 |
| Source | `SourceVerified=True` on `latest@sha256:bfe98a5b…`; all 5 CRDs **Established** via server-side apply |
| Drivers | operator + both ctrlplugins (4/4) + both nodeplugins (2/2) Running |
| **RBD PVC** | Bound in ~1 s **without naming a class** (proving the default annotation); mounted `/dev/rbd0 … type ext4` — the **kernel** client mapped it |
| **CephFS PVC** | Bound RWX; mounted `type ceph`, `name=k8s-cephfs`, path `/volumes/k8s/csi-vol-…`, `mon_addr=` all three mons on the Ceph public net |
| Lifecycle | Wrote and read back on both, then deleted: **no orphaned PVs** — `reclaimPolicy: Delete` works on both classes |

**`imageFeatures: layering` is now proven, not assumed.** ADR-0006 carried "RBD
image features vs the Flatcar kernel" as an untested risk since July. The mount
line `/dev/rbd0 … type ext4` is the proof: krbd — not fuse, not nbd — mapped the
image. krbd supports neither `object-map`, `fast-diff` nor `deep-flatten`, and
an image created with them fails at **attach on the node**, long after the PVC
looks healthy.

**Four things worth carrying forward:**

1. **The operator's Helm chart cannot be installed by Flux at all** (ADR-0031).
   Its `operatorconfig` (536 KB) and `driver` (505 KB) CRD templates are each
   ~2× the 262144-byte client-side apply limit, helm-controller can't apply
   server-side, and — unlike Calico's and cert-manager's charts — there is **no
   `crds.enabled` toggle**: both templates are unconditional, the only
   expression in either being a labels helper. Vendored manifests instead. That
   makes ceph-csi the **third** occupant of the `crds/` tier; three independent
   charts have now hit the same wall, so that tier is load-bearing
   infrastructure rather than a Calico-specific workaround.
2. **⚠ `wait: true` on `infrastructure-config` does NOT gate on the drivers
   running** — this corrects a claim made while building it. `Driver`,
   `ClientProfile` and `CephConnection` all expose an **empty status**, and
   kstatus treats a statusless resource as Current immediately, so the tier went
   Ready while the plugin pods were still `ContainerCreating`. **Consequence:
   `apps` does not gate on storage being functional**, which is *not* what the
   tier's cert-manager precedent implies — a `Certificate` carries a real Ready
   condition, so there the gate genuinely means "issuance worked". Anything that
   must not start before storage works needs its own check (a health check on
   the Kustomization, or an init container).
3. **`monitors` is a YAML list while post-build substitution is string-level** —
   the "substitution can't go here" case in `gitops/CLAUDE.md`. Solved without
   SOPS and without baking in a mon count: `cluster-topology` carries
   `ceph_mons_yaml`, a single value that is already a complete JSON array (a
   valid YAML flow sequence), substituted whole. The `to_json` quoting is
   load-bearing — an unquoted `host:port` is not a valid scalar in flow context.
4. **RWX shares PVE's existing CephFS under its own subvolumegroup** rather than
   adding a second filesystem, which would need a second *active* MDS and spend
   the standby redundancy PVE's production filesystem relies on (1 active + 2
   standby, confirmed). Two cephx users, not one: `client.k8s-cephfs` needs
   `mgr "allow rw"` because subvolume operations run through the mgr `volumes`
   module and Ceph ships no narrower profile — splitting keeps that cap off the
   RBD credential guarding Postgres/Qdrant/Redis.

**Two verification traps, both of which produced a confident wrong answer:**

- **Flatcar's bash has no `/dev/tcp`** (built without net-redirections), so a
  port check written that way reports **every** port closed — including the k3s
  API, which was open. Caught only by testing a known-open port as a control.
  Use `curl telnet://host:port`.
- **`ceph fs status` never prints the string `up:standby`** — it renders a human
  table whose STATE column says `active`, and lists standbys under a `STANDBY
  MDS` heading. `ceph-k8s-verify.sh` grepped for `up:standby` and so reported
  "0 standby" on a cluster that had two, which would have argued for exactly the
  wrong CephFS layout. Fixed to read `ceph fs dump -f json` `.standbys`, and
  promoted from an informational line to a check that fails at zero.

Also: the control node's **macOS Local Network Privacy** grant lapsed mid-work,
blocking venv Python from the on-link PVE API while Apple-signed `curl`
connected in 7 ms. The three-legged A/B is what settles it — the *same* Python
process reached the **routed** k3s API fine and failed only on the same-link
host (`ansible/README.md`).

**Next:** ESO + Bitwarden SDK Server, where the bootstrap-seeded-Secret adoption
question gets decided (`decisions/README.md`, "Open questions"). Note ceph-csi's
two cephx Secrets are **not** upstream of ESO the way cert-manager's token is:
ESO and the Bitwarden SDK Server are both stateless, so nothing about ESO needs
a StorageClass. **ceph-csi before ESO is a choice, not a dependency** — see that
open question for why the order is worth keeping.

## 2026-09-05 — cert-manager + the wildcard cert: ADR-0013's cert half done, HTTPS live on the Gateway

**Related:** [ADR-0013](decisions/0013-ingress-certs-dns-external-access.md) ·
`gitops/infrastructure/cert-manager/` · `gitops/infrastructure-config/` ·
commits `197cc04` (#12), `742019f` (#13)

cert-manager **v1.21.1** (OCI chart), Let's Encrypt prod + staging
ClusterIssuers (Cloudflare DNS-01), and the `*.${base_domain}` wildcard —
plus a **new `infrastructure-config` tier** for CRs whose CRDs arrive with
their controller's chart (same-pass apply fails). The chain is now
`crds → infrastructure → infrastructure-config → apps`, and that tier's
`wait: true` makes tier-Ready mean *the cert actually issued*. Ansible seeds
`base_domain` into `cluster-topology` and the `cloudflare-api-token` Secret
(bootstrap tier — upstream of ESO; the adoption question stays open).

| Evidence | |
|---|---|
| HelmRelease | cert-manager v1.21.1 install → later upgrade (#13) both **succeeded**; controller rolled |
| Issuers | `letsencrypt` + `letsencrypt-staging` both Ready — ACME accounts registered (no email, deliberately: optional in ACME, LE ended expiry mail in 2025, keeps personal data out of a public repo) |
| Certificate | `wildcard` **Ready**; issuer Let's Encrypt (YR1), subject `*.<domain>`, notAfter 2026-12-04 |
| Gateway | `https` listener `ResolvedRefs=True, Programmed=True`; `:80` narrowed to the redirect route only |
| Endpoint | `curl --resolve` → **404 over a valid LE chain** (`ssl_verify_result: 0`, no `-k`) in 0.17 s; `:80` → **301** to https |
| Tiers | all five Ready at the same digest (`7aaebd94…`), #13's resolver flags verified on the deployment |

**Three catches, each with a lesson:**

1. **The Cloudflare token had account-wide `DNS:Edit` (4 zones)** where a
   single zone was intended — caught by preflight (TXT write on a NON-target
   zone succeeded), fixed by editing the token in place (same secret value, no
   reseed). Lessons: `/user/tokens/verify` answers `Invalid API Token` for
   **account-owned** tokens — a false negative; verify with `GET /zones` and a
   TXT round-trip instead. And account-owned tokens are edited under *Manage
   Account → Account API Tokens*, not the profile page — editing the
   similarly-named profile token silently changes nothing.
2. **Issuance stalled ~30 min on "not yet propagated"** while the TXT was live
   publicly. Two stacked causes: pfSense's **DNS-redirect NAT** sends port-53
   traffic for any destination outside the `OkayDnsServers` alias to PiHole —
   *answering as the destination's address*, so the self-check believed it had
   asked 1.1.1.1 — and the zone's SOA negative TTL (1799 s) kept the
   pre-record NODATA alive. Fix (#13, permanent): `dns01RecursiveNameservers`
   = 1.1.1.1/8.8.8.8 + `...Only=true` — the self-check must ask what LE asks,
   *especially* once split-horizon DNS diverges the internal view forever.
   Those resolvers must be in the `OkayDnsServers` alias, and the only honest
   verification is a CHAOS-class `whoami.cloudflare` query from a cluster pod
   (answered = genuine; a plain lookup cannot detect the hijack).
3. The cert actually issued through the redirect path once the negative cache
   expired — *before* #13 rolled. Working ≠ correct: without #13 every ~60-day
   renewal replays the same race.

**Next:** ceph-csi-operator + StorageClasses (then ESO, where the
secret-adoption open question gets decided).

## 2026-09-05 — NGINX Gateway Fabric deployed; the first Flux-only delivery, verified

**Related:** [ADR-0013](decisions/0013-ingress-certs-dns-external-access.md) ·
[ADR-0020](decisions/0020-crd-tier-vendored-server-side-apply.md) ·
[ADR-0024](decisions/0024-calico-ebpf-dataplane-no-kube-proxy.md) ·
`gitops/infrastructure/nginx-gateway-fabric/` · commit `2b2f12a` (#9)

First delivery through the pure GitOps path — merge → CI signs → Flux applies —
with **no Ansible priming anywhere**. Verified against the live cluster within
minutes of the merge (source poll nudged with a `reconcile.fluxcd.io/requestedAt`
annotation rather than waiting out the 10m interval):

| Evidence | |
|---|---|
| Source | `SourceVerified=True` on `latest@sha256:3d08dd4f…`; all four tiers Ready at that digest |
| CRD tier | all 8 `gateway.networking.k8s.io` CRDs **Established** (Gateway API v1.5.1 standard bundle, vendored from NGF's repo — `httproutes` ~431 KB exceeds the client-side apply limit, same admission rule as Calico) |
| HelmRelease | NGF **2.6.7** install succeeded, via `OCIRepository` + `chartRef` (NGF publishes charts only to OCI — first use of that pattern here) |
| Gateway | GatewayClass `nginx` **Accepted**; Gateway **Accepted + Programmed** — NGF 2.x provisions the data plane *per Gateway*, so creating it is what spun up the `gateway-nginx` Deployment + LoadBalancer Service |
| LB allocation | `EXTERNAL-IP` assigned from `${lb_range}` immediately — the #12890 workaround doing its job |
| Reachability | `HTTP 404` from nginx in ~9 ms, curled from the control Mac on a **different segment** — the BGP-advertised route carries real traffic |
| Source IP | the nginx access log shows the Mac's **real address** (`x.x.x.N` on its own segment, not a node IP) under `externalTrafficPolicy: Cluster` — ADR-0024's source-IP claim now proven at the Gateway itself |

Two notes for later readers:

- The chart's `externalTrafficPolicy` default is `Local`; we override to
  `Cluster` deliberately. Under the eBPF dataplane **both** policies preserve
  the client IP — the difference is load distribution: `Cluster` spreads across
  every endpoint cluster-wide, while `Local` balances **per node** (pfSense
  ECMP over `/32`s), which skews with uneven scheduling and can briefly
  blackhole during rollouts until the `/32` withdraws. Pinning traffic to
  backend-holding nodes is `Local`'s only remaining legitimate use. Academic on
  today's single node; the precedent is what matters.
- Upstream's `safe-upgrades` ValidatingAdmissionPolicy (ships in the CRD
  bundle) is kept — it refuses CRD downgrades and standard→experimental channel
  swaps.

**Next:** cert-manager (DNS-01 wildcard), then the HTTPS listener + wildcard
cert on this Gateway.

## 2026-08-30 — From-scratch `site.yml` run verified; the 1→2→4→3 sequence is closed

**Related:** [ADR-0028](decisions/0028-gitops-delivery-signed-oci-syncless-fluxinstance.md) ·
[ADR-0018](decisions/0018-calico-bgp-replaces-metallb.md) · `ansible/site.yml` ·
commit `5bf72b1` (#6)

This was the one part of the Flux-delivery milestone's DoD still outstanding —
it had been blocked on the macOS Local Network Privacy grant (see the 2026-08-29
TCC entry below). The grant landed and the full run — provision →
bootstrap-cluster → flux-bootstrap — completed clean. Verified against the live
cluster after the run, **not** inferred from a zero-exit:

| Evidence | |
|---|---|
| Fresh node | `snoop-a2o` **Ready**, `v1.36.2+k3s1`, ~7 min old — a genuine rebuild, no prior-run residue |
| Calico | every `tigerastatus` **Available**; all `calico-system` pods Running |
| BGP dataplane | session to the pfSense peer **Established**; `BGPPeer.peerIP` **resolved** (not `""`), so StrictPostBuildSubstitutions worked |
| #12890 workaround | `calico-kube-controllers-ipamconfigs-workaround` ClusterRole present, seeded at bootstrap |
| Flux | operator + `FluxInstance` **Ready**, Flux **v2.9.4** |
| **Step 3: OCI source** | Flux source is `OCIRepository/flux-system` (`oci://ghcr.io/nighlabs/homelab-infra/gitops`); **zero `GitRepository` exists** — sync-less confirmed |
| **Step 3: cosign verify** | `SourceVerified=True :: verified signature of revision latest@sha256:ff22…` — the artifact's keyless signature is checked and passing |
| Adoption, not collision | the seeded `OCIRepository` and `BGPPeer` both carry `kustomize.toolkit.fluxcd.io/name` labels — Flux drift-corrects the very objects Ansible seeded |
| All tiers | `crds`/`infrastructure`/`apps`/`flux-system` **Ready** at the same OCI digest |

The load-bearing row is `SourceVerified=True` on an OCI source with **no**
`GitRepository`: that is step 3's entire thesis — Flux pulling the
keyless-cosign-signed artifact and verifying it before applying — proven on a
clean provision. **Steps 4 and 3 are both done; the 1→2→4→3 sequence is
closed.**

⚠ **One hygiene fix rode in with this run** (`roles/flatcar_vm/tasks/main.yml`):
a leftover `vault_proxmox_ssh_user` → `bws.proxmox_ssh_user`, missed in the
2026-08-17 vault→BWS retirement. It lives inside an assert's `fail_msg`, so a
passing run never renders it — the clean run did **not** validate the fix, it's
correctness for the day that snippet-dir assert actually fires.

**Next milestone:** deliver the rest of the stack from Git (Gateway →
cert-manager → ceph-csi → ESO → …). ⚠ Do NOT fold "stop vendoring the Calico
CRDs" into it — `bootstrap-cluster.yml` primes from the vendored file, so that's
its own step (see [ADR-0020](decisions/0020-crd-tier-vendored-server-side-apply.md)).

## 2026-08-30 — Step 3 merged: sync-less FluxInstance, committed `OCIRepository` + root `Kustomization`

**Related:** [ADR-0028](decisions/0028-gitops-delivery-signed-oci-syncless-fluxinstance.md) ·
`gitops/deployment/homelab/source.yaml`, `sync.yaml` · commit `de2a588` (#4)

Step 3's shape was decided 2026-08-29, implemented on branch
`step3-oci-flux-source`, merged to `main` as #4, and verified live on the
from-scratch run above. What changed:

- The FluxInstance is now **sync-less** (`spec.sync` cannot express `verify`).
  Ansible seeds a committed `OCIRepository` (`source.yaml`, cosign `spec.verify` +
  `matchOIDCIdentity`) + root `Kustomization` (`sync.yaml`), both inside the path
  they reconcile so Flux adopts and drift-corrects them.
- The three tier entrypoints point at `OCIRepository/flux-system` with the
  `./gitops` prefix stripped from every path (`./crds`, `./infrastructure`,
  `./apps`; root sync path `./deployment/homelab`). ⚠ **The artifact root is
  `gitops/` itself**, so the prefix the GitRepository source required is gone.
  The failure this prevents — source Ready, Kustomization failing "kustomization
  path not found" — is the one already burned into this repo's history (Failure 2,
  2026-08-29), so keep the prefix off any new tier added under the OCI source.
- **Phase 2 of `flux-bootstrap.yml` is gone** along with its `when: not exists`
  guard — with no `spec.sync` there is nothing for a re-run to strip. The
  two-pass design described in the 2026-08-29 entry below is superseded.
- ⚠ **Two migration facts:** (1) the OCI artifact must be **rebuilt from `main`**
  before the play runs, since Flux pulls the artifact, not the branch; (2) the
  play now **REFUSES to convert a live sync-based FluxInstance in place** (that
  would cascade-prune Calico) — migration is by **re-provision**, per the
  disposable-cluster rule.

## 2026-08-30 — BWS organization id read from the Keychain

**Related:** [ADR-0027](decisions/0027-control-node-secrets-bws-runtime.md) ·
`ansible/BWS-SECRETS.md` · commit `24b15f3` (#5)

The org id now comes from a `BWS_ORG_ID` Keychain item by default, the same way
as the access token. `export BWS_ORG_ID=…` takes precedence over the Keychain
item; `-e bws_organization_id=…` beats both. Unlike the token, a *missing*
org-id Keychain item is not an error — it falls through to the env/`-e` path
(the id isn't secret, only environment-identifying).

⚠ **It is the ORGANIZATION uuid, not the project uuid.** Getting it wrong fails
as **`404 Resource not found` on `sync()`** *after* authentication succeeds —
which is the tell: auth working but the call 404ing means the org id, not the
token. A permissions problem would be `403`. Hit for real during the migration;
the module now says so in the error.

## 2026-08-29 — Step 4 verified: the gitops OCI artifact is built, signed, and public

**Related:** [ADR-0028](decisions/0028-gitops-delivery-signed-oci-syncless-fluxinstance.md) ·
`.github/workflows/gitops-artifact.yml` · commits `a0f4434`, `ea3bf7f`, `3b0f838`

`.github/workflows/gitops-artifact.yml` publishes and keyless-cosign-signs
`ghcr.io/nighlabs/homelab-infra/gitops`. Verified independently, not just "the
job went green": `cosign verify` against
`--certificate-identity-regexp='^https://github.com/nighlabs/homelab-infra/'` +
the GitHub OIDC issuer passes (claims validated, transparency-log entry
confirmed, cert chained to a trusted CA), and the pulled layer contains all 21
manifests and **zero markdown**. The package is **public** (anonymous pull
works), so **no image pull secret is needed** — one less bootstrap-tier secret
than expected.

- ⚠⚠ **The artifact root is `gitops/` itself — the prefix is gone.** Paths
  inside it are `deployment/homelab/…`, `infrastructure/…`, `crds/…`. Every tier
  path had to lose its `./gitops` prefix at step 3.
- ⚠ `--reproducible` stabilises the LAYER digest, not the manifest digest —
  `org.opencontainers.image.revision` embeds the commit SHA, so every build mints
  a new manifest digest and therefore a new OCIRepository revision. That is why
  the workflow negates `gitops/**/*.md` in its trigger `paths` rather than
  relying on the ignore list alone.
- `--ignore-paths` had to be fixed for the pinned flux v2.9.4 (`ea3bf7f`).

## 2026-08-29 — GitOps delivery decided: cosign-signed OCI artifact, sync-less FluxInstance

**Related:** [ADR-0028](decisions/0028-gitops-delivery-signed-oci-syncless-fluxinstance.md) ·
commit `dcb927b`

The decision, its alternatives (`spec.sync` — no `verify` field; patching the
generated source — reverted by the operator's inventory; GitHub attestations —
not a valid `verify.provider`; a long-lived cosign key — one more secret), and
its accepted consequences are in the ADR. The implementation was sequenced
**1→2→4→3**: (1) Calico BGP, (2) Flux bootstrap, (4) the artifact workflow,
(3) rewiring Flux to the artifact — step 4 before step 3 because Flux pulls the
artifact, not the branch, so the artifact has to exist before the source can be
pointed at it.

## 2026-08-29 — Flux bootstrap verified live: the adoption is proven

**Related:** [ADR-0008](decisions/0008-flux-via-flux-operator.md) ·
[ADR-0016](decisions/0016-calico-ansible-primes-flux-adopts.md) ·
`ansible/playbooks/flux-bootstrap.yml`, `playbooks/tasks/flux-bootstrap-cluster.yml` ·
commits `585adf8`, `483a4b8`, `532411b`

`playbooks/flux-bootstrap.yml` + `playbooks/tasks/flux-bootstrap-cluster.yml`,
wired into `site.yml` as the fourth import. Proven on a **rolled-back
`pre-flux-adoption` snapshot**, i.e. a genuine first bootstrap rather than a
re-run — the Flux CRDs were absent (`NotFound`, not merely empty) before the play
started, so phase 1 actually ran. `ok=25 changed=3 failed=0`.

| Evidence | |
|---|---|
| Adoption, not collision | helm `v1` **superseded** → `v2` **deployed**, message *"Helm upgrade succeeded"* — helm-controller UPGRADED the CLI-installed release |
| No diff war | `Installation.spec` **byte-identical** to the pre-run snapshot |
| No churn | **zero** pod restart deltas across all namespaces; no baseline pod deleted |
| Ownership moved | `BGPPeer` now carries `kustomize.toolkit.fluxcd.io/name=infrastructure` |
| All tiers | `crds`/`infrastructure`/`apps`/`flux-system` **Ready** at `d8d090d` |
| Substitution resolved | `peerIP=${bgp_peer_ip}`, `clusterASN=64601`, `lb=${lb_range}` — real values, not `""` |
| **Dataplane intact** | test Service got **`x.x.x.131`** and returned **`HTTP 200` in 8.7 ms** from off-segment, routed via pfSense BGP |

The last row is the one that matters: allocation proves Calico's LB IPAM and the
#12890 workaround survived the handover, and reachability proves the BGP session
and prefix lists did too. Flux running **v2.9.4**.

**The two first-run failures below were both caught BEFORE Git sync**, which is
the phase split earning its keep — a failed bootstrap left the cluster provably
untouched both times. Pins: **flux-operator chart `0.58.0`** (⚠ no leading `v`;
the OCI chart tags are bare semver while the GitHub release is `v0.58.0`)
installing **Flux `2.9.x`** — minor pin, patches automatic, exactly the k3s
sysupdate posture.

**The design in one line (as it stood that day): helm-install the operator,
apply ONE `FluxInstance`, let it generate the `flux-system` GitRepository +
Kustomization that the already-committed `gitops/deployment/<cluster>/`
entrypoints reference.** *(Superseded 2026-08-30 by the sync-less design — see
the step 3 entry above. Kept here as the record of what ran on this date.)*

**❌ Failure 1 — the gate assert was wrong, not the cluster.** The operator
already emits `--feature-gates=ObjectLevelWorkloadIdentity=false`, so appending
ours produced two `--feature-gates` arguments and the assert (`length == 1`)
failed the run. **The premise behind it — "a repeated flag overrides, last one
wins" — is FALSE.** `--feature-gates` is a component-base `MapStringBool`: the
first `Set()` clears defaults, later ones **MERGE**. kustomize-controller's own
startup log settles it, logging `loading feature gate` for *both*. So appending
is correct and version-proof, and the assert now folds every `--feature-gates`
argument into an effective map (last writer wins *per key*) and checks the
resulting value — exercised against six cases incl. one-combined-flag and
same-key-twice.

**❌ Failure 2 — FLUX READS THE REMOTE, NOT YOUR WORKING TREE.** With the gate
fixed, phase 2 landed and then sat for 10 minutes: `kustomization path not
found: .../gitops/deployment/homelab`. The rename to `homelab` and the new
`kustomization.yaml` were **committed nowhere** — `origin/main` still had
`snoop-a2o`. Every local check sailed past it, because `kubectl kustomize
gitops/deployment/homelab` proves the build works ON DISK and says nothing about
the branch Flux clones. ⚠ **The symptom is deliberately misleading: the
GitRepository goes READY** (the clone worked, the repo is fine) and only the
`flux-system` Kustomization fails. **A preflight now fetches the remote and
asserts the sync path exists there before anything is applied**, plus warns when
`gitops/` has uncommitted changes Flux cannot see. Ten minutes of retries became
an instant, named failure.

Three further things in the play were non-obvious and load-bearing at the time:
- **The FluxInstance was applied in TWO passes, phase 1 with NO `spec.sync`** —
  this is what made a failed first run harmless. *(Removed 2026-08-30 with the
  sync-less design; the phase split's benefit is now structural.)*
- **Phase 1 was `when: not exists`, and that was NOT an optimization.**
  `apply: true` prunes absent fields, so running it unconditionally would strip
  `spec.sync` from an established instance — deleting the `flux-system`
  Kustomization, whose `prune: true` cascades to all three tiers. *(Also gone
  with `spec.sync`.)*
- **`gitops/deployment/snoop-a2o/` was RENAMED to `homelab/`** — the cluster
  key, not a node name, which is what lets `flux_sync_path` derive as
  `gitops/deployment/{{ cluster_name }}`. ⚠ Renaming that directory without
  renaming the cluster key is Failure 2 all over again.

**The play needs NO credentials** — no BWS, no keychain prompt. Every value is a
committed constant or comes from the cluster via the kubeconfig.

**Two more bugs were found while writing it, both silent-wrong rather than
loud-broken, and both worth carrying forward:**
- A task-level `vars:` entry referencing `item` does **not** re-resolve per
  iteration under this ansible-core's lazy templating. The placeholder-scanner
  ran over all 18 files and produced an **empty list** — it would have asserted
  "nothing missing" against an empty topology Secret. Fixed by using the repo's
  existing single-expression Jinja-loop idiom (`k3s_tokens`, `cluster_bgp`).
- Keys inside **one** `set_fact` are not resolved in declaration order; an
  earlier key referencing a later sibling fails outright. Hence the kustomize
  patch is inlined rather than held in its own variable.

**Snapshot/teardown note, kept because it will be needed again:** rolling back a
Proxmox snapshot is the RIGHT way to get back to a pre-Flux cluster. Deleting the
FluxInstance is NOT — it prunes the generated `flux-system` Kustomization, whose
`prune: true` cascades to all three tiers, and `infrastructure` pruning its
inventory **uninstalls Calico**. ⚠ The mechanism is the **operator's own
inventory + a `fluxcd.controlplane.io/finalizer`**, NOT Kubernetes
ownerReferences — the generated `GitRepository`/`Kustomization` carry *no*
ownerReferences at all (verified 2026-08-29; both appear in the FluxInstance's
34-entry `status.inventory`). So `kubectl delete --cascade=orphan` does **not**
save you: it defeats GC, and GC is not what is doing the deleting. A rollback
with RAM also preserves the kubeconfig and the `cluster-topology` Secret, so
`bootstrap-cluster.yml` does not need re-running. (Commit `532411b` corrected an
earlier claim that ownerReferences were involved.)

Notes from the gitops side:
- **The operator is Ansible-owned and is NOT primed-for-adoption.** Nothing in
  `gitops/` manages the flux-operator, so unlike Calico there is no second
  writer and no HelmRelease for it. Self-management (a HelmRelease for the
  operator, reconciled by the Flux that operator installed) is a real pattern
  and a real footgun — an in-flight upgrade can delete the controller
  performing it. Adopt it deliberately or not at all; don't drift into it.
- **No pull secret** — the repo is public. If it ever goes private that
  changes, and a BWS secret + `secretRef` are the fix.
- `cluster-topology` is already seeded by `bootstrap-cluster.yml`; `sops-age`
  would be seeded only if SOPS is ever needed.

## 2026-08-29 — Proxmox API blocked on the control node: TCC, not routing

**Related:** `ansible/README.md` → Troubleshooting · commits `9461b93`, `8452ba8`

Proxmox-API plays were blocked on the control node — it was the macOS Local
Network Privacy (TCC) denial, already documented in README troubleshooting and
NOT a new problem. Python gets `[Errno 65] No route to host` on `<pve>:8006`
while Apple-signed binaries sail through (`nc` succeeds, `curl` returns **401**
— i.e. Proxmox is reachable and answering). Fix: grant **Zed** (`dev.zed.Zed`,
the shell's owning app) Local Network access, then fully ⌘Q and relaunch.
`flux-bootstrap.yml` and `bootstrap-cluster.yml` were unaffected — they reach
the DMZ, which is *routed* and therefore not gated.

⚠ **This was first misdiagnosed as "the management subnet isn't routable", and
the lesson is about the test, not the fix. LNP gates ON-LINK traffic only.** The
control node is `x.x.x.220/24` and PVE is `x.x.x.21` — same link, so gated. The
k3s node `x.x.x.50` is *routed* via the gateway, so reaching it from Python
exercises nothing and proves nothing. Reasoning "Python reached a LAN host,
therefore the grant is present" is vacuous unless that host is on-link. The only
valid test is **Python vs an Apple-signed binary against the same on-link host
and a port known to listen** — see the README section, which had it right the
whole time. It cost an hour and produced a confident wrong diagnosis. Resolved
2026-08-30 when the grant landed; kept as the diagnostic record because the
failure mode recurs after any move to a new shell app or a TCC reset.

## 2026-08-17 — Secrets migrated to Bitwarden Secrets Manager; `vault.yml` retired

**Related:** [ADR-0027](decisions/0027-control-node-secrets-bws-runtime.md) ·
`ansible/BWS-SECRETS.md`, `ansible/library/bws_secrets.py` · commits `716a2f9`,
`aa7834f`, `fb79e66`, `a6af03a`, `bafde26`

Ansible now reads BWS at run time (one bulk API call), secret zero is a macOS
Keychain item, and nothing secret remains in the repo directory. Manifest of
what exists in BWS: `ansible/BWS-SECRETS.md`.

Two contradicting statements were reconciled in the process — the design doc
said Ansible Vault was the root of trust, the root `CLAUDE.md` later said BWS
was and `vault.yml` a cache. The arrow had reversed and nothing recorded it,
which is precisely how the question got asked again months later.

New/changed: `library/bws_secrets.py` (bulk read) + `library/bws_secret.py`
(create, migration only), `playbooks/tasks/load-bws-secrets.yml` included once
per play, `vars.yml` on `{{ bws.* }}`, `bitwarden-sdk` pinned. The one-shot
port playbook (`port-vault-to-bws.yml`) has been deleted — it did its job.

⚠ **Things that will bite anyone repeating this:** the stock
`bitwarden.secrets.lookup` is UUID-per-call with no name lookup (hence the
custom module); BWS rate limits are undocumented; a BWS secret has NO fields,
so nothing may be stored as JSON; and `security` cannot see the Passwords app
(different keychain), with Keychain Access.app removed in macOS 26.

**Project/account layout:** `homelab-infra` is read by the control node only.
App secrets get a SEPARATE project read by ESO — sharing one would make a
cluster compromise reach the Proxmox token and SSH keys. ⚠ **Cluster-bound ≠
ESO-managed:** the BGP/topology values stay Ansible-seeded as
`cluster-topology` **permanently**, because ESO needs a LoadBalancer IP that
BGP produces.

**§7 item 14 (scoped kubeconfig for Flux) de-scoped as a category error.** The
item used to bundle "should Flux get a scoped ServiceAccount kubeconfig?" with
control-node kubeconfig hygiene and called the two questions "really one". They
were never one: an in-cluster Flux controller never uses a kubeconfig at all —
`spec.kubeConfig` on a Kustomization/HelmRelease exists solely for reconciling a
*remote* cluster; locally each controller authenticates with its own
ServiceAccount token. Nothing about the fetched admin kubeconfig changes what
Flux can do. **Do not re-raise it as a Flux blocker.** The control-node hygiene
half (a cluster-admin cert sitting in `ansible/.kube/`) remains open and cheap
to defer — the file is regenerated on every `bootstrap-cluster.yml` run.

## 2026-08-16 — Calico BGP migration complete and verified on a from-scratch rebuild

**Related:** [ADR-0018](decisions/0018-calico-bgp-replaces-metallb.md) ·
[ADR-0023](decisions/0023-rfc8212-real-policy-le32.md) ·
[ADR-0019](decisions/0019-k3s-1.36-calico-3.32.1-version-pair.md) ·
`gitops/infrastructure/calico-bgp/` · commits `9bbd90c`, `4e4291b`, `a082098`

Proven end-to-end on a **from-scratch rebuild** of `snoop-a2o` (VM destroyed
and reprovisioned, not an in-place change — so no VXLAN residue and the
first-boot path is what got tested). §7 items 6, 8 and 13 closed; item 15's
workaround confirmed working rather than merely applied.

| Evidence | |
|---|---|
| Dataplane | `bgp: Enabled`, `linuxDataplane: BPF`, pod pool **`Never / Never`** (no IPIP, no VXLAN) |
| Session | `Global_172_16_1_1 BGP master up **Established**`, stable |
| Allocation | test Service got `x.x.x.128` immediately (**#12890 workaround works**) |
| **Reachability** | **`HTTP 200` in 10 ms from the LAN segment, hop 1 = pfSense** |
| Export | BIRD exports **exactly** `${lb_range}`; pfSense shows `PfxRcd 1`, `Displayed 1 routes` |
| Pod CIDR containment | **absent from `show ip bgp`** — confirmed on BOTH sides independently |
| Reverse direction | `PfxSnt 0` — pfSense advertises nothing to the cluster |

**The two controls were each independently confirmed**, which is the point of
having them: Calico's BIRD says the pod CIDR is not exported, and pfSense says
it is not received. Either one alone would have been the device we were
guarding against misconfiguring (item 8).

**✅ BOTH advertisement modes exercised — `le 32` is verified, not assumed.**
A first pass only produced the `/24` block (`Cluster` policy), which would have
left the `le 32` prefix-list clause untested. So a second Service was run with
`externalTrafficPolicy: Local` alongside it:

| Service | Policy | Calico exports | pfSense `show ip bgp` |
|---|---|---|---|
| `.129` | `Cluster` | *(no own route — rides the block)* | `${lb_range}` |
| `.130` | `Local` | `x.x.x.130/32` | `x.x.x.130/32` ✅ **accepted** |

The `/32` was **accepted, not dropped** — proving `le 32` does real work. A bare
`permit <lb_range>` would have matched the exact `/24` only and sent that route
to `seq 20 deny any`. Both routes withdrew cleanly on teardown.

⚠ **This is deliberately the one check `curl` cannot make.** At one node the
`/32` is redundant for reachability — `.130` stays reachable via the block
either way — so a broken filter would be **invisible to any connectivity test**
and visible only in the routing table. At two nodes it stops being cosmetic:
the `/32` is what steers traffic to the node actually holding the backend, and
without it ECMP scatters across nodes that have no local pod and `Local` drops
it. Do not "simplify" `le 32` away.

**✅ Source IP preservation re-verified (item 17's whole justification).** Under
`externalTrafficPolicy: Cluster`, the pod logged the real off-cluster client
(`x.x.x.188`), **not** the node address (`x.x.x.50`). With kube-proxy that
SNAT would be unrecoverable at L7. This is why the runbook's §10 now says use
`Cluster`, reversing its original `Local` advice.

**#12890 workaround verified working and necessary.** On the rebuild the
`kubectl auth can-i get ipamconfigs --as=system:serviceaccount:calico-system:calico-kube-controllers`
assert returned `yes`, and LoadBalancer allocation succeeded immediately (no
`pending` phase). The ClusterRole is present as
`calico-kube-controllers-ipamconfigs-workaround`. Note this does NOT prove
upstream is still broken — that check is the removal criterion, i.e. remove the
workaround and see whether `can-i` still says `yes`.

**`assignIPs` left at `AllServices`** — right *only* because Calico is the sole
LB IPAM here; revisit the moment a second LoadBalancer IPAM provider is added
(see `infrastructure/calico-bgp/ippool-loadbalancer.yaml` header and ADR-0018).

**The BGP CRs live in `infrastructure/calico-bgp/`, not `calico/` — forced by
kustomize and verified rather than assumed.** `calico/kustomization.yaml` sets
`namespace: tigera-operator`, and the namespace transformer stamps a namespace
on every resource it can't prove is cluster-scoped (it ships schemas for core
kinds, not CRDs), so `BGPConfiguration`/`BGPPeer`/`BGPFilter`/`IPPool` all
emerged carrying `namespace: tigera-operator`. A JSON6902 `op: remove` on
`/metadata/namespace` errors with *"Unable to remove nonexistent key"* because
patches run before the namespace transformer. A sibling directory outside the
transformer's scope is the robust answer.

## 2026-08-16 — pfSense values decided, config generator written, paste landed

**Related:** [ADR-0026](decisions/0026-per-cluster-derivation-from-index.md) ·
[ADR-0022](decisions/0022-pfsense-frr-raw-config-explicit-neighbors.md) ·
`ansible/playbooks/render-frr-config.yml` · [`pfsense-frr-bgp-setup.md`](pfsense-frr-bgp-setup.md)

**§7 item 6 RESOLVED.** Cluster ASN `64601` (`bgp_asn_base + index`), pfSense AS
`64512`, LB range `<lb_range_base>.<index>.0/24`, peer IP = `dmz_network.gateway`
(no CARP on that interface — confirmed; if that ever changes, `bgp_peer_ip`
becomes its own variable). **Nodes did not move, so nothing was re-provisioned.**
Two new vault vars only (`vault_lb_range_base`, `vault_frr_master_password` —
since migrated to BWS as `lb_range_base`, `frr_master_password`); both ASNs are
cleartext.

`playbooks/render-frr-config.yml` renders the pfSense/FRR config and the
firewall-alias member list from `inventory/nodes.yml` + the secrets — verified
rendering correctly for one and two clusters, and its collision asserts
verified *firing*, not just passing (the item 18 lesson). pfSense CE has no
API, so delivery is still a manual paste, but the content is generated and
asserted. The paste landed with the BGP verification above.

Two real bugs were found in the runbook while doing this, both silent-failure
modes: the LB range must **not** live inside the DMZ subnet (pfSense's
connected route beats an equal-length BGP route on admin distance, and on-subnet
clients ARP for an address nothing answers — Calico does no L2 for LB IPs), and
the prefix list needs **`le 32`** or `Local`-policy Services blackhole.

**REVISED — explicit `neighbor` statements, not `bgp listen range`.** Dynamic
neighbors were the original second reason for raw config. They're incompatible
with giving two clusters distinct ASNs on a shared DMZ subnet: a listen range
maps one prefix to one peer group, and a peer group carries exactly one
`remote-as` **and** one set of prefix lists. Consequences: adding a k3s node
costs one pfSense paste (not per rebuild — node IPs derive from `node_number`);
the BGP neighbor list and the firewall alias are the same list, rendered from
the same node map, so they can't drift.

**Firewall:** the whole LB `/16` supernet was added to the "internal networks"
alias so LB reachability fails closed on isolated VLANs written as
`pass … to ! <HomeNets>` (runbook §6).

## 2026-08-16 — k3s join token, TLS SANs, and version are per-cluster

**Related:** [ADR-0026](decisions/0026-per-cluster-derivation-from-index.md) ·
`ansible/roles/flatcar_vm/tasks/preflight.yml`, `inventory/nodes.yml`

**The join token and TLS SANs are per-CLUSTER, not fleet-wide.** Both are now
maps keyed by the cluster name, resolved from `node.cluster`. The token is the
credential that admits a node to a cluster, so one shared value made a leak from
any cluster a leak for all of them — and k3s derives the datastore
bootstrap-data encryption key from it too. TLS SANs are per-cluster by
construction: a stable API name or VIP belongs to one cluster, and a shared list
puts cluster B's name in cluster A's cert.

**Migration was a no-op for a running node**: move the old `vault_k3s_token`
value under the cluster key and the rendered config is byte-identical, so
nothing was re-provisioned. There is deliberately **no fallback** to the old
variable — a loud assert beats a silent half-migration.

⚠ Those facts are set **unconditionally**, not under `when: k3s_enabled`.
`set_fact` persists across the role's per-node loop, so a `when` would leave a
non-k3s node holding the *previous* node's token — the same
stale-registered-value trap as item 18. **Verified on that exact case** (a bare
VM provisioned after two k3s nodes from different clusters resolves to `''`),
not just on the happy path.

**`k3s_version`/`k3s_minor` are per-cluster too.** `k3s_version_default` in
`group_vars` is the fleet default; a cluster overrides it with `k3s_version:` in
its `inventory/nodes.yml` block, so a minor bump can be staged on one cluster.
**`k3s_minor` is now DERIVED** from the effective version (`v1.36.2+k3s1` →
`v1.36`) instead of stated separately; an explicit override still wins, and
preflight asserts containment on both paths — verified firing on a deliberately
mismatched override. Why that assert matters: if the seeded sysext falls outside
the sysupdate `MatchPattern`, the node boots the *correct* k3s and then silently
never updates. `snoop-a2o` resolves to `v1.36.2+k3s1`/`v1.36` exactly as before.

⚠ **Calico was considered for the same treatment and deliberately left
fleet-wide** — `calico_version` is dual-owned with `gitops/` (the HelmRelease
chart version must match for clean adoption, and `crds/calico/crds.yaml` is
per-version), so per-cluster Calico forces a per-cluster gitops layout. Do that
when a second cluster exists, not before.

## 2026-08-03 — k3s v1.36.2 + Calico v3.32.1 applied; eBPF dataplane complete (both stages)

**Related:** [ADR-0019](decisions/0019-k3s-1.36-calico-3.32.1-version-pair.md) ·
[ADR-0024](decisions/0024-calico-ebpf-dataplane-no-kube-proxy.md) ·
[`calico-ebpf-single-node-trial.md`](calico-ebpf-single-node-trial.md) ·
commits `6312cf7`, `0f1ad01`, `f487044`

**Versions APPLIED: Calico `v3.32.1` + k3s `v1.36.2+k3s1`** (§7 items 15 + 16).
**They deliberately did NOT land with the encapsulation change**, contrary to
the original "one rebuild instead of two" plan: the BGP work was blocked on
pfSense values, while the version bump had no external dependency, so batching
them would have held a ready change hostage AND put two variables in one
rebuild. `values.yaml` therefore stayed `VXLANCrossSubnet` + `bgp: Disabled`
until 2026-08-16.

**The Calico eBPF migration is complete.** The cluster runs `linuxDataplane:
BPF` with **no kube-proxy at all**, all from committed config and verified on a
from-scratch rebuild. Source IP is preserved under `externalTrafficPolicy:
Cluster`, which **collapses the four-row matrix in the pfSense runbook §10 to
one row**.

**Result — `externalTrafficPolicy: Cluster` throughout, three requests each:**

| | Pod's observed `RemoteAddr` |
|---|---|
| Before (iptables/kube-proxy) | the **node's** address — SNAT |
| After (eBPF, Tunnel mode) | the **real off-cluster client** ✅ |

Environment: Flatcar `4593.2.4` / kernel `6.12.95-flatcar`, k3s `v1.36.2+k3s1`,
`tigera-operator-v3.32.1`, `bpfExternalServiceMode` left at default (Tunnel,
`DSR:false`). **Stage 1 re-verified on a from-scratch rebuild from committed
config**, so the result belongs to the repo rather than to hand-applied patches
— the hand-patches that set it up died with the previous node.

**Stage 2 removed kube-proxy entirely** (`disable-kube-proxy` in the k3s
config). ⚠ **The obvious verification is worthless here.** `kubectl -n
kube-system get ds kube-proxy` returning NotFound proves nothing on k3s — **k3s
embeds kube-proxy and never had a DaemonSet**. Combined with
[k3s#9561](https://github.com/k3s-io/k3s/issues/9561) (`disable-kube-proxy`
silently ignored from `config.yaml` while working as a CLI flag — fixed long
before 1.36, but silent when it bites), it is entirely possible to "verify"
stage 2, still be running kube-proxy, and still pass the source-IP test because
eBPF handles the packet first. What actually proved it, on the node:

| Check | Result |
|---|---|
| process named `*proxy*` in `/proc/*/comm` | none |
| `:10249` — kube-proxy's metrics port | not listening |
| residual `KUBE-SERVICES` iptables chains | **0** |
| `felix/kube-proxy.go` + `resync-kube-proxy-v4` in the reconcile loop | present — Calico's implementation is the live one |

⚠ **`:10256` IS listening, and that is correct.** It's kube-proxy's healthz
port, but the owner is Felix's `bpfKubeProxyHealthzPort` at its default —
Calico deliberately serves on the standard port so health checks expecting
kube-proxy keep working. This is the single most likely observation to make you
conclude, wrongly, that stage 2 failed.

Use `/proc/*/comm` rather than `ps | grep` — process *names* can't self-match,
whereas a grep pattern containing `kube-proxy` matches the shell running it.
(That produced a false positive first time through.)

`felixconfiguration.yaml` was deleted at stage 2, deliberately — it only
disabled `bpfKubeProxyIptablesCleanupEnabled` for coexistence; with kube-proxy
gone, leaving cleanup off would orphan its stale iptables rules. The 0-chain
count confirms Felix cleaned up. DSR remains NOT enabled.

Two things the bump dragged in, both resolved: v3.32 **removed the CRDs from
the chart** (new `gitops/crds/` tier, server-side applied — see the 2026-08-02
entry), and the PVE **snippet-dir permissions reset** on storage activation
(now self-repairing — below).

## 2026-08-03 — Ignition snippet destroyed after first boot (it holds the k3s join token)

**Related:** [ADR-0025](decisions/0025-destroy-ignition-snippet-after-first-boot.md) ·
`ansible/playbooks/tasks/destroy-ignition-snippet.yml` · commit `ee05242`

§7 item 21 raised and closed the same day. `provision-nodes.yml` now waits for
SSH on every node it provisioned, then detaches `cicustom` (API) and deletes
the `.ign` (SSH) — so the k3s join token no longer lives on shared snippet
storage past the one boot that reads it. Verified end-to-end on `snoop-a2o`
**including a full `qm reboot`**, which is the check that matters: the ordering
failure mode surfaces at *next start*, not at provision time.

- **Reboot evidence (`qm reboot 1050`, a full stop→start so PVE really
  regenerates the drive — a guest-side `reboot` would not test this):** `qm
  reboot` exits 0 (the ordering test itself — a stale `cicustom` dies exactly
  here), SSH answers in ~10 s, node **Ready**, all pods Running/Completed.
  Journal shows `ignition-subsequent.target — Subsequent (Not Ignition) boot
  complete` and `ignition-delete-config.service ... skipped
  (ConditionFirstBoot=true)` — Ignition provably did **not** re-run. `sr0` shows
  up labelled `cidata` but **mounted nowhere**.
- **Afterburn was the one real candidate, and it's clean.**
  `coreos-metadata-sshkeys@core.service` *does* run every boot and did rewrite
  `/home/core/.ssh/authorized_keys` — but its only source is
  `authorized_keys.d/ignition` (from the original Ignition run); no
  `coreos-metadata` source file appeared, matching the empty `sshkeys` in the
  dump. The `admin` user, whose keys we actually SSH with, is untouched.
- **Safe on a RUNNING VM — verified two ways in the PVE 9.2.3 source**, because
  "it lands in `[PENDING]`" would have made the ordering argument worthless:
  (1) every key of `$confdesc_cloudinit` — `cicustom` included — is in
  `$fast_plug_option`, so `vmconfig_hotplug_pending` applies the delete to the
  live config immediately; (2) even if deferred, `vm_start_nolock` applies
  pending changes and reloads the config before `apply_cloudinit_config`.
  Confirmed empirically: after the detach, `qm config --current 0` shows nothing
  pending.
- `ide2` deliberately stays (standard, comes back with every clone, and what PVE
  generates for it with `cicustom` gone carries nothing sensitive — `qm cloudinit
  dump 1050 user` shows no `sshkeys`, no `cipassword`).
- **Also landed:** the play asserts `node_filter` matched something (a typo used
  to provision nothing, silently — worse now that the same filter drives
  cleanup), and one node failing to boot no longer strands the *other* nodes'
  tokens.

## 2026-08-03 — Snippet-dir self-repair verified end-to-end — and its happy path found broken

**Related:** `ansible/roles/flatcar_vm/tasks/main.yml` · `ansible/README.md` →
"Proxmox SSH access" · commits `1a36365`, `0dd901a`

**§7 item 18 RESOLVED — the role now self-repairs.** `flatcar_vm` stats the
snippet dir, repairs group+setgid when it isn't writable, re-stats, then still
asserts. Repair needs root, so **two fixed-argument sudoers rules** were added
alongside `qm`, installed and verified on **all three PVE nodes**: positive
tests pass, and negative tests confirm the rules can't chmod another path or
chgrp another group. `pve-snippets` is **gid 1001 on all three** — worth having
checked, since the dir lives on shared CephFS which stores the numeric gid, so a
mismatched group id on one node would have failed only when Ansible happened to
target that node.

**The design premise changed, not just the config.** The README used to argue
`qm` was the *only* root command needed because the snippet write was handled
by owning the dir. Owning the dir turned out not to be durable, so that
rationale was rewritten rather than patched.

**✅ Repair path verified end-to-end** (third occurrence, this time
self-healed): `stat` → **repair `changed`** on both sudo commands → re-`stat` →
assert `ok` → upload `changed`, with no human involved. The resulting file is
`-rw-rw---- provisioner pve-snippets`, which simultaneously confirms the `0660`
join-token fix and that the setgid group inheritance works in practice.

**⚠ …but that verification covered only the REPAIR path, and the HAPPY path was
broken (found + fixed the same day, during item 21).** The re-stat reused
`register: snippet_dir`, and **a skipped task still registers** — as `{changed,
skipped, skip_reason}`, with no `stat` key. So whenever the dir needed *no*
repair, the skipped re-stat overwrote the good stat and the assert failed
`exists=n/a` against a perfectly healthy directory. **The polarity is what hid
it: it passed exactly when the dir was broken and failed exactly when it was
fine**, so the end-to-end check above — run on an occurrence — could only ever
see the passing case. Fixed by registering the re-stat as
`snippet_dir_repaired` and having the assert take `snippet_dir_repaired.stat |
default(snippet_dir.stat)`. Now verified on **both** paths. Lesson worth
keeping: *a fix verified only on the failure it was written for is
half-verified* — the branch where the problem is absent is a distinct path.

**The reset is cheaper to trigger than "a template rebuild" implies.** This
occurrence followed merely deleting the snippet. The storage root's mtime
changed a few minutes *before* the repair while `snippets/` changed at repair
time — and a parent's mtime only moves when an entry in it is created or
removed, so the content subdirectories were genuinely recreated. Assume **any**
storage-touching operation can do it; that's the case for self-repair over a
documented manual fix.

**Second fix, same class — security-relevant.** The upload was `mode: "0644"`,
and that `.ign` **embeds the k3s cluster join token**. It was world-readable,
protected only by the dir's `2770` — the exact state we just watched revert to
`0755`. Now `0660`, so exposure takes two independent regressions instead of
one.

## 2026-08-02 — Sequencing change: Calico BGP before Flux; the decisions batch

**Related:** [ADR-0018](decisions/0018-calico-bgp-replaces-metallb.md) ·
[ADR-0019](decisions/0019-k3s-1.36-calico-3.32.1-version-pair.md) ·
[ADR-0020](decisions/0020-crd-tier-vendored-server-side-apply.md) ·
[ADR-0021](decisions/0021-topology-blinding-postbuild-substitution.md) ·
[ADR-0022](decisions/0022-pfsense-frr-raw-config-explicit-neighbors.md) ·
[ADR-0023](decisions/0023-rfc8212-real-policy-le32.md) ·
[ADR-0024](decisions/0024-calico-ebpf-dataplane-no-kube-proxy.md) ·
commits `45625ef`, `2a413e5`, `9584ff1`, `3e55ffa`, `aaaa07c`

**The Calico BGP migration now comes BEFORE the Flux bootstrap.** Rationale: BGP
is not a late-tier LB feature here — it becomes the *dataplane* (§7 item 13
RESOLVED: Calico BGP owns both LB advertisement and pod routing, no MetalLB).
Calico's VXLAN implementation uses **no BGP at all**, so going no-encap takes
BGP from "not running" to "load-bearing for pod networking." Churning the CNI
was at its **cheapest right now** — one node, no workloads, nothing in `apps/`,
no PVCs, and Calico still *Ansible*-managed (helm revision 1), so re-priming is
an Ansible re-run rather than a fight with Flux. Every week that gets worse.

**Migration ordering — the risk window is node 2, not today.** With one node
the mesh has no peers to form, so flipping to no-encap is trivially safe. The
first moment mesh routing carries real traffic is when node 2 joins. So: flip
encapsulation now, establish and verify pfSense peering with only one node at
stake, and have **both proven before node 2 exists**. Note **changing an
existing IPPool's encapsulation is not a clean in-place edit** under the Tigera
operator; on an empty single-node cluster the honest path is to re-prime or
rebuild.

Decided the same day (each has its own ADR): Calico BGP replaces MetalLB for LB
advertisement, LB IPAM, and the pod dataplane; pin Calico `v3.32.1` with the
#12890 RBAC workaround pre-applied (an earlier draft recommended the `v3.31.x`
line — superseded); bump k3s to `v1.36.x` (we were on an EOL 1.32, two minors
below the oldest supported; re-provision, never sequential in-place upgrades;
don't chase 1.37, due 2026-08-26); the `gitops/crds/` tier; topology blinding
via `${var}` post-build substitution with the `StrictPostBuildSubstitutions`
gate; pfSense FRR managed as generated raw config; RFC 8212 satisfied by real
prefix lists rather than disabled; the eBPF single-node trial planned and
staged. The "secrets-ordering trap" (MetalLB's BGP password needed four steps
before ESO exists) was **resolved by stopping trying to move ESO earlier**:
anything needed before ESO is an Ansible-seeded Secret.

**⚠ The 3.32 CRD-removal gotcha — hit for real on the first bootstrap at the
new pin.** v3.32 **removed the CRDs from the tigera-operator chart** (its
`crds/` dir is empty; v3.29.1 shipped 5 files) — they moved to a separate
`crd.projectcalico.org.v1` chart. Symptom: the helm prime fails with *"no
matches for kind Installation / APIServer / Goldmane / Whisker in version
operator.tigera.io/v1 — ensure CRDs are installed first."* An
**install-contract change, not a bad pin**. **The obvious fix — a second
HelmRelease with `dependsOn` — does NOT work**: 3 of the 32 CRDs exceed the
262144-byte client-side apply limit (`installations` 1.46 MB, `gatewayapis`
466 KB, `istios` 284 KB), so they require server-side apply, which
helm-controller (and `helm install`) can't do. Resolved by the vendored
`gitops/crds/calico/crds.yaml` + a server-side-apply task in
`bootstrap-cluster.yml`. Also walked through v3.32's one-way gate
(AdminNetworkPolicy → ClusterNetworkPolicy) — verified a no-op, no policies
existed yet.

**eBPF preconditions verified live on `snoop-a2o`** (checked on the running
node, not inferred): kernel `6.12.95-flatcar` (needs ≥5.10), Flatcar 4593.2.4,
cgroup2 unified and writable, `/run` writable tmpfs, bpffs and debugfs already
mounted. ⚠ Do not apply Talos `cgroupV2Path` guidance to Flatcar — that is
[calico#7892](https://github.com/projectcalico/calico/issues/7892), Talos-specific.

**§7 item 19 raised — Flatcar OS update policy is unset by default.** There is
no `update-engine`/`locksmith` configuration anywhere in the Ignition
templates, so Flatcar's default auto-update-and-reboot is in force: nodes move
to new stable on their own schedule. Consequence for testing: eBPF behavior is
kernel-dependent, so **record OS + kernel with any trial result**. Related trap
— **the template is a pin by accident**: `flatcar_version: "current"` means a
rebuild fetches latest stable, but `flatcar_template`'s build is guarded on `qm
status <vmid>` failing, so `build-template.yml` **runs green and silently
skips** whenever vmid 9000 exists. See [ADR-0030](decisions/0030-flatcar-os-update-policy.md).

**§7 item 20 proposed — drop Helm for Calico and install the operator from
manifests.** Investigated while fixing the CRD split; `manifests/operator-crds.yaml`
is byte-for-byte identical to `helm template crd.projectcalico.org.v1` (40,019
lines each, `diff` clean). Deferred: the 1.36/3.32.1 rebuild was unverified and
landing this on top puts two variables in flight. See
[ADR-0029](decisions/0029-drop-helm-for-calico.md).

## 2026-08-02 — Snippet-dir permission trap found: it had silently blocked every worker node

**Related:** `ansible/README.md` → "Proxmox SSH access" · commit `cb08626`

Provisioning died on `Destination /mnt/pve/cephfs/snippets not writable`. Root
cause: the dir was `root:root 0755` instead of `drwxrws--- root pve-snippets` —
README step 4's `chgrp`/`chmod` half wasn't in effect, while the
`groupadd`/`usermod` half was (so `id` looked correct and the dir existed).

- **Why it hid for a month.** Ansible's `copy` checks the *directory* for
  writability **only when the destination file doesn't exist**; otherwise it
  checks the file. `snoop-a2o.ign` was already there from the §1 run, so the
  directory permission was never exercised. Deleting that file didn't create the
  bug — it removed the thing masking it.
- **⚠ It was a standing blocker for §6 step 2 (workers), not a one-off.** The
  destination is `{{ proxmox_snippet_dir }}/{{ hostname }}.ign` — **every new
  node writes a new filename**, so the first worker would have hit this
  regardless. §1's "verified end-to-end" never actually covered it.
- **⚠ It RECURS.** Observed 2026-08-02 and again 2026-08-03. PVE recreates
  storage content subdirectories as `root:root 0755` on **storage activation**,
  and *a template rebuild is enough to trigger it* (`qm destroy` + image import
  touch storage). The second occurrence was caught by the assert added after the
  first — which proved the mechanism but also proved that asserting only buys
  you a manual root `chgrp` every time it happens. The giveaway that it's this
  and not something else: the storage root and `snippets/` share an mtime.
  Self-repair followed on 2026-08-03 (above). The original `file:
  state=directory` check had passed happily against `root:root 0755` —
  *existence was never the thing in doubt.*

## 2026-08-01 — k3s sysext unattended patch update proven; Calico prime re-verified

**Related:** [ADR-0005](decisions/0005-flatcar-k3s-sysext-ignition-config-drive.md) ·
`ansible/roles/flatcar_vm/templates/k3s-sysupdate.conf.j2`

**§7 item 5 RESOLVED — k3s sysext + Flatcar works end-to-end, including
unattended patch updates.** All three legs proven on `snoop-a2o`:

- *Install + clean first boot:* proven at §2 on 2026-07-07 (after the
  initramfs-network fix).
- *Unattended patch update:* the node was **seeded at `v1.32.2+k3s1` and now
  runs `v1.32.3+k3s1`**, entirely on its own. `journalctl -u systemd-sysupdate`
  shows `systemd-sysupdate` selecting update `3+k3s1`, pulling
  `k3s-v1.32.3+k3s1-x86-64.raw` from `extensions.flatcar.org`, and installing
  it — 2026-07-12 18:14, ~3h after the 15:33 seed download. Both `.raw`s are
  retained in `/opt/extensions/k3s/` (under `InstancesMax=3`) and the
  `CurrentSymlink` `/etc/extensions/k3s.raw` was re-pointed to `.3`.
  `k3s --version` confirms the new binary took on the next boot.
- *Minor pin holds:* it moved within `v1.32` only, never across a minor — the
  whole point of the `k3s-<minor>` feature name / `MatchPattern`.
- **Cosmetic, worth a cleanup:** each run logs `Target specification lacks
  MatchPattern= expression. Assuming same value as in source specification.`
  Harmless (the assumption it makes is the one we want), but an explicit
  `MatchPattern=` in `[Target]` would silence it.
- **How to re-verify** after any change here: `ls -la /opt/extensions/k3s/`
  (instances) + `ls -la /etc/extensions/` (where `k3s.raw` points) + `sudo
  journalctl -u systemd-sysupdate | grep k3s`.

Practical consequence: `k3s_version` in `group_vars` is only the **seed** asset
for a fresh node, not what a long-running node runs. Expect a
provisioned-vs-running delta and don't treat it as drift.

**Calico prime re-verified:** node **Ready**, all
calico-system/calico-apiserver/tigera-operator pods Running, `tigera-operator`
helm release still at **revision 1** (primed once, never re-applied) and the
live `Installation` CR matching `values.yaml` exactly (`bgp: Disabled`, `cidr:
10.42.0.0/16`, `VXLANCrossSubnet`, `nodeAddressAutodetectionV4.kubernetes:
NodeInternalIP`) — the clean state Flux needs to adopt without a diff war.

## 2026-07-12 — Calico primed from Ansible; kubeconfig contexts; two questions raised

**Related:** [ADR-0016](decisions/0016-calico-ansible-primes-flux-adopts.md) ·
`ansible/playbooks/bootstrap-cluster.yml` · commit `b9deb9e`

**The Calico-prime half of §6 step 4 is done** in `playbooks/bootstrap-cluster.yml`
(wired into `site.yml` after `provision-nodes.yml`): it waits for SSH, polls the
k3s API `/readyz`, fetches `/etc/rancher/k3s/k3s.yaml` and rewrites it —
`server:` → the DMZ IP, and the entries renamed off k3s's `default` to the
cluster key from the node map (k3s names cluster+user+context ALL `default`, so
two clusters would silently clobber each other on any merge) — landing at
`ansible/.kube/<cluster>.config` (git-ignored) and *merged* (not overwritten)
into `~/.kube/config` via `kubernetes.core.kubeconfig`. Then `helm`-installs the
`tigera-operator` chart from `gitops/infrastructure/calico/values.yaml` and
waits for the node to go Ready. The play is per-cluster: it elects one bootstrap
primary per cluster in the node map.

**Flatcar gotcha (baked in): the node has NO Python**, so the tasks that run
*on* it use **`raw`** with `sudo` embedded — NOT `command`/`slurp`. The
Helm/`k8s_info` tasks avoid this entirely by running in a `hosts: localhost`
play against the cluster via kubeconfig.

**Raised — could Calico BGP absorb MetalLB?** Since we were already standing up
a BGP session to FRR for the LB range *and* Calico is the CNI, Calico's own BGP
could advertise LoadBalancer IPs directly — dropping MetalLB, and if the
dataplane also moves to BGP, removing VXLAN encapsulation (no ~50-byte encap
tax). Costs noted: couples pod networking to the pfSense BGP fabric, and leans
on Calico's newer LoadBalancer IPAM. **Decision at the time — crawl before
walk:** ship Calico VXLAN + `bgp: Disabled` with MetalLB first. *(Superseded
2026-08-02 — MetalLB was never written.)*

**Raised — §7 item 14, cluster-admin kubeconfig persists on the control node.**
*(Flux half de-scoped 2026-08-17 as a category error; hygiene half still open.)*

## 2026-07-08 — Calico bootstrap pattern decided: Ansible installs once, Flux adopts

**Related:** [ADR-0016](decisions/0016-calico-ansible-primes-flux-adopts.md)

The chicken-and-egg is real: Flux's own pods need a CNI, but Calico (the CNI)
is meant to be Flux-managed. Resolved by having **Ansible install Calico once**
during bootstrap, then letting **Flux adopt** the same release — *not* by baking
a k3s autoload manifest (`/var/lib/rancher/k3s/server/manifests/`), because
k3s's AddonManager continuously re-applies autoloaded manifests (Flux would
fight it) and deleting the manifest to "stop" autoload makes AddonManager
*prune* Calico. Mechanism: one pinned definition in `gitops/`, primed identically
by Ansible so Flux's first reconcile matches desired state.

## 2026-07-07 — k3s all-in-one server installed via the Flatcar k3s sysext (§2 done)

**Related:** [ADR-0005](decisions/0005-flatcar-k3s-sysext-ignition-config-drive.md) ·
`ansible/roles/flatcar_vm/` · commit `2d4dab8` (#2)

The `flatcar_vm` role bakes k3s into a node's Ignition when its node-map `role`
is a k3s role. A from-scratch rebuild comes up as a running k3s server with no
manual steps — same immutable-provisioning property §1 proved — though the
~50 MB sysext image is pulled once on **first boot**, so k3s is up ~30–60 s
after boot rather than instantly. Scope: server up, API serving, node
registered, secrets-encryption on, datastore on the data disk, auto-update
machinery wired. The node stays **NotReady** until Calico arrives — expected.

**What was added:** `k3s_version`/`k3s_minor` (seed asset, Renovate marker),
`k3s_cluster_cidr`/`k3s_service_cidr` (pinned), `k3s_token`/`k3s_tls_sans`
(vaulted at the time); `preflight.yml` derives `k3s_enabled`/`k3s_role`/`k3s_taint`
(all-in-one gets **no** CP taint); `templates/k3s-config.yaml.j2` and
`templates/k3s-sysupdate.conf.j2`, rendered to `files/` and pulled into
`butane.yaml.j2` via `contents.local:`; `butane.yaml.j2` gained its first `{% if
%}` block + `storage.links` and `systemd` sections.

**Findings baked into the implementation (were unknowns — design §7 item 5):**
- **Ignition can't fetch the sysext in this env — the image is downloaded on
  first boot instead.** The first attempt used `storage.files` with
  `contents.source:` (a remote fetch), which **boot-looped**: Ignition's files
  stage runs in the **initramfs**, which has **no network** here — no DHCP (hard
  guardrail) and the static `eth0` config only activates *after* the pivot. So
  the remote fetch hangs pre-pivot, Ignition never completes, and Flatcar
  reboots into it forever (symptom: console dead-ends in the initramfs disk
  stage, no shell, never reaches `Welcome to Flatcar`). Fix: a
  `k3s-sysext-download.service` oneshot (`After=network-online.target`) pulls
  the `.raw` from the **real root**, symlinks it into `/etc/extensions/`,
  re-merges systemd-sysext, then starts k3s. `Condition`-guarded on the `.raw`
  path so it runs only on first boot / rebuild. **Rule for this repo: never put
  a remote `contents.source:` in Ignition — the initramfs has no network.** We
  also do **not** let Ignition create `/etc/extensions/k3s.raw` (a dangling
  symlink at the early sysext merge could break the docker/containerd sysexts).
- **The k3s sysext ships NO auto-enable drop-in** (unlike `kubernetes.sysext`).
  The `k3s.service` unit lives *inside* the sysext, so it's absent at
  Ignition-provision time → enabled with a **`storage.links` wants/ symlink**,
  NOT `systemd.units[].enabled` (which would try to enable a not-yet-existing
  unit and fail).
- **sysupdate feature name embeds the minor** (`k3s-<minor>`): the transfer
  conf lives in `/etc/sysupdate.k3s-<minor>.d/`, `MatchPattern=k3s-<minor>.@v-%a.raw`,
  and the update is driven by `systemd-sysupdate -C k3s-<minor> update`. The
  name must match across all three. Mirrors the sysext-bakery.
- **Auto-update needs an explicit trigger**: the base `systemd-sysupdate.service`
  only updates the OS, so a drop-in runs the `-C k3s-<minor> update` as
  `ExecStartPre` and flags `/run/reboot-required` if the active `.raw` changed
  (the new binary applies on next boot). *(Pull-through proven 2026-08-01.)*
- **k3s datastore on the data disk — via the default path, NOT a `data-dir`
  override.** vdb is mounted at **`/var/lib/rancher`** (k3s's default data-dir
  root), so the kine/SQLite datastore + embedded containerd + image cache live
  on vdb while k3s runs stock. `k3s.service` gets an
  `After=systemd-sysext.service` + `RequiresMountsFor=/var/lib/rancher`
  drop-in. **Why not `data-dir: <custom>`:** the first cut did that
  (`/var/lib/data/rancher/k3s`) and `k3s secrets-encrypt` (+ `etcd-snapshot`,
  the uninstall script, community tooling) broke — they assume the default path
  and need `--data-dir` under an override. Mounting the disk *at* the default
  sidesteps all of it.

## 2026-07-07 — Flatcar VM shell provisioned end-to-end (§1 done)

**Related:** [ADR-0005](decisions/0005-flatcar-k3s-sysext-ignition-config-drive.md) ·
[ADR-0017](decisions/0017-static-addressing-no-dhcp.md) ·
[ADR-0007](decisions/0007-ansible-not-terraform.md) · commits `65199cb`, `c7f63d2` (#1)

Just the VM: powered-on Flatcar, correctly networked, persistent data disk
separate from the OS disk, SSH-reachable with key auth — surviving an unattended
`sudo reboot` and a from-scratch rebuild. **The full §1.4 definition of done
passed on `snoop-a2o`:**

- Static addresses from the node map on both `eth0` (DMZ) and `eth1` (Ceph
  public), each on its own subnet/VLAN — via `ip a`; no DHCP lease anywhere.
- Each interface's MAC matches what Ansible pinned via `proxmox_kvm`
  `net0`/`net1` — via `ip link show` — so `[Match] MACAddress=` is provably
  doing the binding rather than luck of interface-naming order.
- `eth1` negotiated MTU **8996**, not 1500.
- `eth1` has **no default route** — `ip route show dev eth1` shows only the
  connected Ceph public subnet.
- DNS resolves over `eth0` using the statically-configured resolvers.
- `hostname` matches the node map — via `hostnamectl`.
- `ssh <user>@<eth0-ip>` works with key auth, no password prompt possible.
- Data disk present, formatted, mounted — via `df -h` / `mount`.
- `sudo reboot` with no console attached comes back in the same state.
- Deleting the VM and re-running the play reproduces an identical result —
  same MAC, same static IP, same hostname (the real test of "rebuildable").

**This verification resolved §7 items 0–4 as originally posed:** (0) `eth1` on
the tagged Ceph-public VLAN comes up with the exact static address, no default
route, and MTU genuinely 8996; (1) the `storage.disks`/`storage.filesystems`
stanza formats and mounts the second virtio disk on first boot and survives a
delete-and-recreate; (2) MAC pinning via `proxmox_kvm` sticks, and
`load-node-map.yml` asserts hostname/`node_number` uniqueness in place of the
IP-collision protection DHCP used to give for free; (3) the proxmoxve image's
OEM consumes raw Ignition JSON from the `cicustom` config drive cleanly; (4)
`cicustom` is settable through the API path used by the role — no `qm`
fallback needed for it.

Implementation facts that came out of this step and still hold: addressing is
static, defined in Ignition's own `systemd-networkd` units (a different
mechanism from cloud-init's `network-data` path the design doc warned about);
`inventory/nodes.yml` is the source of truth, with everything host-shaped
derived from `node_number`; MACs are pinned at VM creation so `[Match]
MACAddress=` is deterministic regardless of guest interface naming; `eth1` gets
no `Gateway=`; DNS and hostname come from Ignition since DHCP is out of the
loop; `MTUBytes=8996` is set explicitly in both the Proxmox `net1` definition
and the networkd unit.
