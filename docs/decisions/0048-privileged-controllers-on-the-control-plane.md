# ADR-0048: Flux and the tigera-operator run on the control plane, not on workers

- **Date:** 2027-01-01
- **Status:** Accepted — not yet applied
- **Supersedes / related:** extends [ADR-0047](0047-separate-k3s-agent-token.md)

## Context

The control plane's taint sent every controller to the workers. Root on a worker can
read the service-account token of any pod there, and some of those tokens can take
over the cluster. ADR-0047 removed the server token from workers, but not these.

On `nc-prod`, the only service accounts bound to `cluster-admin` are the
flux-operator, kustomize-controller and helm-controller. The tigera-operator can read
every Secret and create pods in any namespace, which is enough to get there.

## Decision

- **The flux-operator, all four Flux controllers and the tigera-operator run only on
  the control plane.** They select its label; Flux also tolerates its taint.
- **Workloads stay off it.** This is for controllers that are useless without the API
  server anyway, so sharing its fate costs no availability.

## Alternatives rejected

- **Move every controller that can read Secrets.** ceph-csi's node pods must run where
  volumes are mounted, and the control plane is small.
- **Give Flux narrower permissions.** It installs CRDs, RBAC and controllers, so it
  needs nearly all of them.

## Consequences

- Workers still hold powerful tokens. cert-manager can read every Secret and create
  pods anywhere, so it is the next candidate. External Secrets, ceph-csi and NGINX
  Gateway Fabric can read every Secret.
- The control plane (4 GB) used 1.9 GB before this, and idle Flux uses about 365 MB.
  Flux's limits add up to 3 GB, more than is free, so give it 6 GB before real
  workloads arrive.
- Flux's placement is set by Ansible, so an existing cluster gets it by re-running
  `flux-bootstrap.yml`. The tigera-operator's arrives through Flux.
