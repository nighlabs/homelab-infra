# ADR-0042: Every client reaches apps through Cloudflare; no split DNS; direct access only by named exception

- **Date:** 2026-12-30
- **Status:** Accepted — not yet implemented (the tunnel is not deployed)
- **Supersedes / related:** partially supersedes [ADR-0013](0013-ingress-certs-dns-external-access.md): its split-horizon DNS, the rule that local access must not depend on the WAN, and its choice of Tailscale for remote access (now **Open**). Its ingress, certificate and source-IP decisions stand. Related: [ADR-0018](0018-calico-bgp-replaces-metallb.md) (the LoadBalancer range), [ADR-0035](0035-site-scope-multiple-proxmox-clusters.md) (one DNS zone per cluster). Design: `../architecture.md` §4.7–§4.9.

## Context

ADR-0013 planned two answers for every hostname: Cloudflare for outside
clients, the Gateway's LoadBalancer IP for the home network. The reason was to
keep local access working when the internet is down.

The apps being moved into the cluster have never worked that way. Their names
exist only in Cloudflare, and home clients already go through it. An outage has
not been a problem in practice: during one, the work is repairing the
connection, and the tools for that (router, hypervisor, DNS filter, `kubectl`)
are reached by local address and never depended on Cloudflare.

Split DNS also has a cost beyond upkeep. It only works if the home network can
reach the Gateway, so it requires opening the cluster to every home device.

## Decision

**One public path: Cloudflare Tunnel → cluster.** Home and remote clients use
the same names, the same route and the same Cloudflare Access rules.

- **No split DNS**, and no internal copy of a cluster's zone.
- **The home network gets no general access to the LoadBalancer range.**
  pfSense allows it only for administration and named exceptions.
- **Tunnel traffic goes to the shared Gateway.** An app whose domain is outside
  its cluster's zone may be sent straight to its Service instead. That avoids a
  second certificate and a token for another zone.
- **Admin tools have no public hostname.** They are reached from the
  home network or over a VPN, through firewall rules that admit only
  administration.
- **Which VPN is open: WireGuard or Tailscale.** Nothing here depends on the
  answer. WireGuard would end on the router, with no third party and nothing
  running in the cluster. Tailscale handles keys and NAT traversal itself, but
  its iPhone client has broken iMessage here. Test that on the actual phone
  before choosing it.
- **An exception is one DNS record and one firewall rule**, for a stated reason.
  Expected candidates: WebRTC media, which does not pass through the tunnel's
  HTTP hostnames, and LiteLLM if Cloudflare's response timeout or the privacy of
  prompts becomes a real problem. LiteLLM starts behind Cloudflare.

## Alternatives rejected

- **Split DNS for everything (ADR-0013).** Two answers per name to keep
  correct, a rebinding exception, and home devices admitted to the cluster, for
  outage tolerance nobody needs.
- **Split DNS for a few names from the start.** The same moving parts before any
  app has shown it needs them.
- **A VPN for all home access.** Every device would need the client.

## Consequences

- **Apps are unavailable at home during an internet or Cloudflare outage.**
  Accepted deliberately.
- Cloudflare decrypts this web traffic, including traffic from home, and its
  upload-size and response-time limits apply everywhere.
- The Gateway sees `cloudflared` as the client for all public traffic, so
  recovering the real address (ADR-0013, `RewriteClientIP`) is required, not
  optional.
- Moving an app between hosts is one hostname change in Cloudflare, and undoing
  it is the same change back.
- cert-manager keeps checking DNS-01 against public resolvers. Split DNS was one
  reason; the router's DNS redirect is the other, and it remains.
- Reversible: adding split DNS later needs an internal resolver and a firewall
  rule, and no change to the apps.
