# ADR-0041: Renovate bumps the cluster, Ansible and Actions pins; Dependabot keeps Python; clusters are upgraded by promoting one artifact

- **Date:** 2026-12-30
- **Status:** Accepted — both halves are live: Renovate bumps the pins, and `.github/workflows/gitops-promote.yml` moves `stable`, which `nc-prod` follows. Since [ADR-0049](0049-flux-manages-its-own-install.md), merging a flux-operator or Flux bump does change the clusters, like any other.
- **Supersedes / related:** implements the "Dependency currency — Renovate" line in [`../architecture.md`](../architecture.md), which had no record of its own. [ADR-0016](0016-calico-ansible-primes-flux-adopts.md) (why Calico has two pins), [ADR-0019](0019-k3s-1.36-calico-3.32.1-version-pair.md) (k3s and Calico minors move as a pair), [ADR-0020](0020-crd-tier-vendored-server-side-apply.md) (vendored CRDs), [ADR-0028](0028-gitops-delivery-signed-oci-syncless-fluxinstance.md) (the mutable `latest` tag). Code: `.github/renovate.json5`, `.github/workflows/vendor-autofix.yml`, `scripts/vendor.sh`.

## Context

Docs and comments said Renovate bumps the pins, but it was never configured.
By 2026-12-30 five components had published advisories against the running
version, and nothing had announced them.

## Decision

**Renovate** (hosted app) opens PRs for the Flux charts, the Ansible pins, the
vendored ceph-csi version and GitHub Actions. **Dependabot** keeps Python
security alerts. Each owns separate files, so there are no duplicate PRs.

- **Only marked pins are tracked**: a `# renovate:` comment directly above.
- **Every pin follows GitHub releases, not its chart registry.** GHCR and Quay
  publish no release dates, and `minimumReleaseAge` holds an undated update
  forever. This is why the built-in `flux` manager is off.
- **One weekly bundle** (Monday) of all patches, plus Actions and flux-operator
  minors, which cannot change a running cluster by being merged. Other minors
  and majors get their own PR.
- **Calico, k3s and Flux minors need a tick on the dashboard first.** Calico
  and k3s are a tested pair; a Flux minor cannot be downgraded.
- **3-day wait** on every release.
- **No automerge.** Merging to `main` is deploying.
- **`vendor-autofix`** runs `scripts/vendor.sh` on Renovate's branches and
  commits the result through the GitHub API, which signs it.

### More than one cluster: one PR, then promote

All clusters read one shared tree, so a PR per cluster would not stage anything.
What differs per cluster is **which tag its `source.yaml` follows**:

| Cluster | `ref.tag` | Moves when |
|---|---|---|
| test | `latest` | every merge to `main`, as today |
| others | `stable` | someone runs the promote workflow |

Promote is a manually started workflow that points `stable` at the digest
`latest` has now (`flux tag artifact …@sha256:… --tag stable`). Nothing is
rebuilt, so the other clusters get the exact bytes that were tested, and the
cosign signature still verifies because it is on the digest. `stable` is fixed
text in Git, so it avoids the self-reference ADR-0028 describes.

Two limits:
- **Promotion moves everything merged so far**, not one chosen upgrade.
- **Ansible reads the working tree, not the artifact.** Bootstrapping a `stable`
  cluster from a newer `main` could prime a newer Calico than Flux then applies.
  Bootstrap from the promoted commit.

k3s is separate: it is already per cluster (`k3s_version` in `nodes.yml`), and a
marker there gives that cluster its own Renovate PR.

## Alternatives rejected

- **Dependabot alone.** It cannot read Flux resources (dependabot-core #12482,
  open) or the Ansible variables.
- **Renovate for Python too.** Duplicates the Dependabot alerts that work today.
- **Self-hosted Renovate.** Could run `vendor.sh` itself, but needs a long-lived
  write token to store and rotate.
- **One PR per component.** Easier to trace, but too noisy.
- **Version pins per cluster.** Forks the HelmReleases and 3 MB of Calico CRDs.
- **Starting `vendor-check` by `workflow_dispatch` after an auto-fix.** Tested:
  it passes, but GitHub does not count it towards the PR, which stays blocked.

## Consequences

- **Security fixes wait too**: up to 3 days plus the weekly schedule. Renovate
  cannot tell that a chart bump is a security fix. For an urgent one, tick it on
  the dashboard or bump the pin by hand and run `scripts/vendor.sh`.
- The hosted app has write access to the repo. It cannot merge past the ruleset.
- On an auto-fixed PR, `vendor-check` is reported by the auto-fix job. GitHub
  also shows a held `pull_request` run; it is optional.
- A bad bundle is reverted as a whole. Split it if that ever hurts.

## Evidence

Renovate 45.60.1 dry run against deliberately old pins found every one, bundled
as intended, and held back flux-operator 0.66.0 (released that day). On a test
PR (#36), `vendor-autofix` regenerated the Calico and Gateway API CRDs, its
commit was signed, and the PR became mergeable; the commit before it failed
`vendor-check`.
