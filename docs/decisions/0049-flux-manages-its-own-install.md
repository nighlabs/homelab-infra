# ADR-0049: Flux manages its own install after Ansible primes it

- **Date:** 2027-01-01
- **Status:** Accepted, live on both clusters since 2027-01-01 (`../worklog.md`)
- **Supersedes / related:** supersedes the "operator is Ansible-owned" consequence of [ADR-0008](0008-flux-via-flux-operator.md) and [ADR-0028](0028-gitops-delivery-signed-oci-syncless-fluxinstance.md); everything else in both stands. Same handover as [ADR-0016](0016-calico-ansible-primes-flux-adopts.md). Changes what a merged Flux bump does in [ADR-0041](0041-renovate-for-pins-dependabot-for-python.md), and where [ADR-0048](0048-privileged-controllers-on-the-control-plane.md)'s Flux placement is set. Code: `gitops/flux/`, `ansible/playbooks/tasks/flux-bootstrap-cluster.yml`.

## Context

The flux-operator and the `FluxInstance` were the only parts of the cluster that a
merge did not change. Renovate opened a PR, and after merging it someone had to
remember to run `flux-bootstrap.yml` against each cluster. Nothing showed when they
hadn't. Flux patches install themselves, but only within the pinned minor, and
upstream supports the last three minors. A forgotten minor ends with a Flux that
looks healthy and no longer gets fixes.

ADR-0008 and ADR-0028 kept it this way because an upgrade in flight could delete the
controller performing it. They left self-management open as a deliberate choice.
Upstream's own reference repository (`controlplaneio-fluxcd/d2-fleet`) has Flux manage
both objects, and its install guide recommends upgrading the operator through Flux.

## Decision

- **Ansible installs Flux once, and Flux adopts it.** The operator's chart source and
  HelmRelease, and the `FluxInstance`, live in `gitops/flux/`. Ansible reads the chart
  version and values from those files, so each version is pinned in one place.
- **Ansible leaves them alone after adoption.** `flux-bootstrap.yml` skips both once
  the `FluxInstance` carries Flux's ownership label. It reads the working tree, which
  can be newer than what a `stable` cluster runs, and a Flux minor can't be undone.
- **`-e flux_force_prime=true` is the recovery path**, for when Flux is too broken to
  apply its own fix. It overwrites fields helm-controller owns, which needs Helm 4.
- **They get their own tier, `flux`, with `prune: false` and no dependencies either
  way.** A mistake in Git can't uninstall Flux, and a stuck Flux upgrade doesn't block
  the other tiers.

| Part | How it updates |
|---|---|
| Flux patches (`2.9.x`) | the operator, automatically |
| flux-operator | weekly Renovate bundle → testnode → promote |
| Flux minor | dashboard tick → PR → testnode → promote |

## Alternatives rejected

- **Keep it in Ansible.** Relies on someone remembering a step that nothing reports as
  missing.
- **Pin an exact Flux version, so patches go through testnode too.** Flux is
  cluster-admin, so a security fix shouldn't wait for a PR, a merge and a promotion. A
  bad patch stops deployments, not running workloads.
- **Let the operator upgrade itself from a version range, as upstream's guide shows.**
  It is 0.x and releases a minor every week or two, straight to both clusters.
- **Put them in the `infrastructure` tier.** It prunes, and everything after it waits
  on it.

## Consequences

- Both clusters can take a Flux patch at about the same time, without testnode first.
  Git shows `2.9.x`; the running version is in the `FluxInstance` status.
- Flux patches come straight from upstream registries, not through our signed artifact.
- ⚠ **A Flux minor is one-way.** Promoting an older artifact does not roll it back: the
  operator refuses to downgrade.
- ⚠ **Bootstrap a `stable` cluster from the promoted commit**, as for Calico. A newer
  working tree could prime a Flux minor that the artifact then tries to downgrade.
- An upgrade that changes Flux's controllers restarts them while the `flux` tier is
  waiting, so it can briefly show not Ready.
- Being out of date is still possible, but it now shows up as an open PR, a dashboard
  entry or a `stable` tag behind `latest`, like every other component.

## Evidence

Worklog 2027-01-01: adopted on both running clusters with only the operator pod
restarting, a from-scratch testnode build that ends with Flux managing itself, and a
recovery run with the operator and helm-controller stopped. Flux then upgraded the
operator from 0.58.0 to 0.65.0 on both clusters, from a Renovate PR, and Flux
itself from 2.9.6 to 2.10.2 the same way.
