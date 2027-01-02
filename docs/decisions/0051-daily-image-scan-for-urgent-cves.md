# ADR-0051: A daily scan of running images, reporting only urgent CVEs

- **Date:** 2027-01-01
- **Status:** **Proposed.** Nothing is built.
- **Supersedes / related:** [ADR-0041](0041-renovate-for-pins-dependabot-for-python.md) (routine updates), [ADR-0050](0050-alerts-to-matrix-with-an-outside-heartbeat.md) (the Matrix room this posts to).

## Context

Nothing says that an update is urgent. GitHub's alerts cover code dependencies, not the 28
container images on `nc-prod`. Renovate offers a fix as a routine update: three days after
release, on a Monday, with nothing marking it as security.

The example is NGINX2Shell (CVE-2026-123007 and CVE-2026-123633, November 2026), fixed in nginx
1.31.9. The gateway runs 1.31.11, so it is safe, but no alert here would have said otherwise.

## Decision

**A daily CronJob in each cluster scans the images that are actually running with Grype, and
posts to Matrix only when something is urgent.**

Urgent means either:

- the CVE is on CISA's known-exploited list (KEV), or
- it is critical **and** a fixed version exists.

Everything else waits for Renovate. Each finding is reported once, not every day.

- **Least access.** The job may list pods and nothing else. It pulls images from their
  registries; it needs no host access and no container runtime socket.
- **It reports and never updates.** To act: tick the update on the Renovate dashboard, merge,
  test on testnode, promote.
- **Docker hosts** outside the clusters can be scanned from a list of their images until those
  apps move.
- **Announcements as well.** A scanner only knows what its database knows. Follow security
  announcements for nginx, k3s, Calico, cert-manager, Flux and Matrix.

What it misses: Flatcar and k3s themselves, which are not container images and update on their
own (ADR-0030), and flaws in how something is configured.

## Alternatives rejected

- **Trivy.** Equally able, and it can also find misconfigurations and secrets. Its releases and
  GitHub Actions were compromised in March 2026, and Grype marks known-exploited CVEs itself,
  which is the filter this depends on.
- **Trivy Operator.** Continuous scanning with reports stored in the cluster. More to run, and
  built for browsing every finding rather than hearing about the few that matter.
- **Scanning in GitHub Actions.** The repo is public, so the logs would publish what is
  unpatched. It also sees what Git says, not what is running.
- **Reporting every CVE.** Most have no fix or are not reachable. A noisy room gets ignored.

## Before this is accepted

1. Scan an old nginx image and confirm NGINX2Shell is reported.
2. Scan today's images and confirm the urgent list is short enough to read.
3. Pin the scanner image by digest, since it is trusted to tell us what to trust.
