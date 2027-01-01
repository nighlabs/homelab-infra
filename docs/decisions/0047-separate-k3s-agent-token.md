# ADR-0047: Workers join with a separate k3s agent token; the server token stays on servers

- **Date:** 2027-01-01
- **Status:** Accepted, verified on `nc-prod` (rebuilt 2027-01-01, `../worklog.md`)
- **Supersedes / related:** extends [ADR-0026](0026-per-cluster-derivation-from-index.md) (per-cluster tokens)

## Context

Servers and workers were given the same k3s token. k3s treats its holder as a full
cluster administrator, and the token stays on each node's disk. Root on any worker
was therefore enough to take over the cluster.

## Decision

- **Each cluster with workers has two tokens:** `k3s_token_<cluster>` (server) and
  `k3s_agent_token_<cluster>` (agent). The agent token joins workers only.
- **Workers are given only the agent token.** Servers hold both.
- **Preflight fails** if a cluster with workers has no agent token, or if the two
  values match. A cluster without workers needs no agent token.

## Alternatives rejected

- **Expiring bootstrap tokens** (`k3s token create`). Only an expired token would be
  left on the worker, but Ansible would have to create one for every provision, and
  a worker that lost its client certificate could not rejoin without a new one.
- **Removing the token from workers after they join.** The agent parses its token on
  every start and retries forever if it is empty.

## Consequences

- Ignition applies only on first boot, so an existing cluster gets this by being
  rebuilt, control plane included.
- Before the first worker is added to a running single-node cluster, its server
  needs `agent-token` as well.
- This does not make workers harmless. Root on a worker can still read the service
  account tokens of pods running there, and the control plane's taint keeps most
  pods on workers, Flux's controllers and the tigera-operator included.

## Evidence

- [k3s token documentation](https://docs.k3s.io/cli/token): the server token gives
  full administrator access, and the agent token defaults to it.
- k3s `v1.36.8+k3s1` source: a joined agent authenticates with its kubelet client
  certificate and falls back to the token (`pkg/agent/config/config.go`); an empty
  token is a parse error (`pkg/clientaccess/token.go`).
- On `nc-prod`, all three workers joined with the agent token, and the server token is
  in no worker's config.
