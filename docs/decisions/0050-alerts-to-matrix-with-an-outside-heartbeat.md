# ADR-0050: Alerts go to Matrix, and an outside service notices silence

- **Date:** 2027-01-01
- **Status:** **Proposed.** Nothing is built.
- **Supersedes / related:** a small first step ahead of [ADR-0014](0014-observability-managed-backend.md), which still decides metrics, logs and the alerts built on them. Related: [ADR-0030](0030-flatcar-os-update-policy.md) (kured's reboots), [ADR-0038](0038-three-vaults-platform-secrets-seed-and-sync.md) (where the tokens live), [ADR-0051](0051-daily-image-scan-for-urgent-cves.md) (uses the same room).

## Context

Nothing reports a failure today. On 2027-01-01 a merged change stopped testnode's
`infrastructure` tier from applying, and it was found only because someone was looking.

The owner already reads Matrix, on a self-hosted server that will move onto `nc-prod`. After
that, a serious `nc-prod` fault can silence its own alerts. A matrix.org room would not help:
it is read through the same home server.

## Decision

**Two paths, so that no single failure silences both.**

| Problem | Matrix message | Outside email or push |
|---|---|---|
| A Flux apply fails | at once, with the error | if it lasts about 30 minutes |
| kured reboots a node | yes | no |
| Matrix is down | no | yes, after about 5 minutes |
| A cluster or the whole site is offline | not reliably | yes |

- **Flux to Matrix.** notification-controller already runs. Each cluster gets a `matrix`
  `Provider` and an `Alert` for errors only. kured posts to the same room.
- **A heartbeat that means "Flux is healthy", not "the cluster is on".** A small CronJob pings
  the outside service only when every Flux Kustomization is Ready. A failed apply, a dead
  cluster and a power cut all look the same: the pings stop.
- **The outside service also checks the Matrix server** over the internet. It must not deliver
  through Matrix, or to a mailbox hosted at home.
- **Better Stack is the candidate.** Its free plan is reported to include 10 website checks and
  10 heartbeats; this needs about 3. Confirm on its pricing page first.

### Needed from the owner

- A bot account and its access token, stored in 1Password.
- A room **without encryption**: Flux sends plain messages. They carry resource names and error
  text. The server address and room ID stay out of this repo.
- A Better Stack account, with each heartbeat URL in 1Password. Anyone holding the URL can fake a ping.

## Alternatives rejected

- **GitHub Issues.** Flux cannot open them, and repeated errors would pile up with nothing
  closing them.
- **Signal.** Flux has no support; it needs a self-hosted bridge.
- **healthchecks.io alone.** Good at missed pings, but it cannot check the Matrix server.
- **UptimeRobot.** Heartbeats appear to need a paid plan.
- **Uptime Kuma at home.** It goes down with the thing it watches.
- **Prometheus and Alertmanager now.** More to run than there is to watch. ADR-0014 covers it.

## Before this is accepted

1. Break an apply on testnode on purpose: the Matrix message arrives, then the outside alert.
2. Stop the Matrix server: the outside alert arrives.
3. Let kured reboot a node: no outside alert.
