# ADR-0048: Controllers that can take over the cluster stay off the workers

- **Date:** 2027-01-01
- **Status:** Accepted, verified on both clusters (rebuilt 2027-01-01, `../worklog.md`). Flux's placement now comes from `gitops/flux/`, not Ansible ([ADR-0049](0049-flux-manages-its-own-install.md))
- **Supersedes / related:** extends [ADR-0047](0047-separate-k3s-agent-token.md)

## Context

Root on a worker can read the service-account token of any pod there. ADR-0047 took
the k3s server token off the workers, but the control plane's taint had sent every
controller to them, and several of those tokens can take over the cluster:

| Controller | How |
|---|---|
| flux-operator, kustomize-controller, helm-controller | bound to `cluster-admin` |
| tigera-operator | creates pods and deployments anywhere |
| cert-manager | creates pods anywhere |
| NGINX Gateway Fabric controller, ceph-csi operator | create deployments anywhere |
| External Secrets | creates a token for any service account |
| ceph-csi driver pods, including the node plugins on every worker | create a token for any service account |

The last row can't be fixed by moving pods: node plugins must run where volumes are
mounted.

## Decision

- **Every controller above except the ceph-csi driver pods runs only on the control
  plane**, by node selector plus a toleration for its taint. So do the other pods of
  the Flux, cert-manager and External Secrets releases. Workloads stay off it.
- **The ceph-csi driver pods lose the permission instead.** They can no longer create
  tokens, and can read Secrets only in their own namespace. ceph-csi creates tokens
  only for Vault-backed encryption, and the StorageClasses name Secrets only in
  `ceph-csi` (checked in the v3.18.2 source).
- **An admission policy stops service accounts changing the control-plane label.**
  Kubernetes blocks a kubelet from doing it, but Calico's node pods may patch
  `nodes/status`, which can change labels too. Root on a worker could otherwise label
  its own node and attract these controllers.
- **The `nc-prod` control plane gets 6 GB**, up from 4 GB. It used 1.9 GB before this,
  and these pods add roughly 0.9 GB when idle.

## Alternatives rejected

- **Only move pods.** The ceph-csi node plugins would still give every worker the same
  way in.
- **Narrow every controller's permissions.** Flux needs nearly all of them, and the
  rest would mean maintaining patches against each chart.

## Consequences

- If the control plane is down, certificates, secret syncing and gateway changes stop
  until it returns. They need the API server anyway. Traffic keeps flowing, because the
  nginx pods stay on the workers.
- Using ceph-csi encryption with a key service would need some of these permissions back.
- The ceph-csi patches address rules by position. A version bump that reorders them
  fails the build instead of patching the wrong rule.
- A worker still holds the credentials of whatever runs on it, including the cephx keys.
- Flux's placement is set by Ansible, so an existing cluster gets it by re-running
  `flux-bootstrap.yml`. The rest arrives through Flux.
