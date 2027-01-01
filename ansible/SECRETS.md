# Secrets — what to create in 1Password

The complete list of values this repo reads at run time. There is **no
`vault.yml`**; `playbooks/tasks/load-secrets.yml` fetches all of these into the
`secrets` fact, and `inventory/group_vars/all/vars.yml` indexes it. Nothing else
in the repo reads the store (ADR-0033).

Why 1Password, why the `op` CLI rather than the SDK, and what was rejected:
`docs/decisions/0034-secrets-store-1password.md`.

> **Blinding rule:** this file is committed. Formats below are illustrative and
> deliberately fake. Do not paste real values back into it.

### Scope, and why the filename is vendor-neutral when the contents are not

**This file covers the CONTROL-NODE half only** — what a human creates in the
store, and what Ansible reads out of it. It stops at the vault boundary.

**ESO's half is deliberately not here.** Its `ClusterSecretStore`s name a
provider, a vault and an auth Secret, and all three are 1Password-specific; that
configuration lives with the manifests it belongs to, in `gitops/`, documented
in `gitops/CLAUDE.md`. Only three things about ESO appear below, and all are
genuinely control-node concerns: **which vaults** ESO is granted (§1.3–1.4,
because a service account's grant is immutable, so it is made once and cannot
be widened), **the platform vault items** the control node also reads to seed
(§2b), and **the item holding the token the control node seeds** (§2).
Anything more would put a Flux-managed resource's schema in an Ansible doc,
where it would rot the first time the provider's CRD changed.

The **name** is what is vendor-neutral, and only the name. Contents that
describe a real store cannot be — you cannot document "create a service account
and grant it a vault" without naming whose service accounts those are. The point
of dropping `BWS-` from the filename is that the *next* store change is a rewrite
of this file's body rather than a rename plus a sweep of every link into it,
which is exactly the cost this migration is paying right now. Same reasoning as
naming the fact `secrets` rather than `bws` (ADR-0033).

---

## 1. One-time setup

### 1.1 Install the CLI

```sh
brew install 1password-cli      # macOS
op --version                    # must be >= 2.18.0
```

⚠ **>= 2.18.0 is a hard floor**, asserted by the load task. Below it `op`
ignores `OP_SERVICE_ACCOUNT_TOKEN` and falls back to an interactive session,
which inside a playbook simply hangs rather than failing.

`op` is an external binary prerequisite like `butane` and `helm` — see
`README.md`, "Control-node prerequisites". It is a static Go binary with no
libssl/glibc requirement, which is part of why it is used instead of the Python
SDK.

### 1.2 Authenticate — two modes, and the default needs no secret at all

`op` picks its mode from whatever credential is present. The load task supplies
a token only if one exists, so on a workstation the answer is "none".

| | Mode 1 — **desktop app** (default here) | Mode 2 — **service account** |
|---|---|---|
| Setup | 1Password app → Settings → Developer → **Integrate with 1Password CLI** | a token, from `-e`, `$OP_SERVICE_ACCOUNT_TOKEN`, or the Keychain (§1.5) |
| Unlock | Touch ID, then a session timeout | none — non-interactive |
| Scope | **everything you own**, read *and* write | read-only, named vaults only |
| Use it for | running plays by hand on your Mac | CI, a Linux control node, **ESO in-cluster** |

**Mode 1 is the default, and it is the interesting one: secret zero does not
relocate, it ceases to exist.** There is no token on disk, in a keychain, or in
the repo — nothing to leak, nothing to rotate, and nothing lost to 1Password's
"the token is shown exactly once" rule. It also sidesteps every Keychain
footgun in §1.5, and prompts *less* than the Keychain does (a session, versus
one authorization dialog per play).

```sh
# after enabling the integration in the app:
op vault list        # should list your vaults, unlocking with Touch ID
```

⚠ **The trade, stated plainly.** Mode 1 authenticates as *you*, so a playbook —
or anything that can invoke `op` while your session is unlocked — has read and
write access to every vault you own, where a service-account token is read-only
on its named vaults. What buys it back is that the operator at the keyboard
already has that access: the token was never a boundary against *them*, only
against a stolen laptop with an unlocked keychain, and Touch ID plus a session
timeout is the better answer to that threat than a keychain item that reads
silently forever. ADR-0032 originally argued for making mode 2 mandatory;
ADR-0034 overrules that **for the control node only**, and records why.

⚠ **There is no way to narrow mode 1 to one vault — this was checked.** `op`'s
only scoping flag is `--account`; there is no vault-scope flag, and `--vault` on
a command is a *selector* (which vault to look in), not a permission boundary.
The app integration authenticates as you, so access is account-wide by
construction. **A service account is the only vault-scoped credential 1Password
offers** (§1.4), and taking one means accepting a stored token again — the trade
in the paragraph above, not a free upgrade.

⚠ **A second 1Password account does NOT scope it either**, which is the
tempting-but-wrong answer: 1Password documents that the app integration lets the
CLI *"access any 1Password account you've added to the app"*. `op signin` and
`--account` choose which account a command **runs against** — selectors, exactly
like `--vault` — so during an authorized session `op --account personal …` still
works. It would only scope if the homelab account were the **sole** account in
that app install, i.e. a separate machine or a separate macOS user running the
plays. That is a lot of machinery for a boundary the operator already crosses.

⚠ **It does not apply to ESO.** A pod has no desktop app, so ESO must use a
scoped service account regardless (§1.4). The consumer split therefore still
does the work it was designed for, on the side that actually needed it — a
compromised cluster still cannot reach the Proxmox token, nor another
cluster's app secrets.

⚠ **A locked app is indistinguishable from a missing one** from the CLI's side:
both surface as `No accounts configured for use with 1Password CLI`. Unlock it
before blaming the config.

### 1.3 Create the vaults

Split **by who reads them** — ADR-0027's consumer split, kept — with **one
vault per cluster** on every side ESO can see (ADR-0038):

| Vault | Read by | Holds |
|---|---|---|
| `homelab-infra` | the **control node** only (one vault, fleet-wide) | everything in §2: Proxmox credentials, topology, SSH keys, k3s join tokens, the FRR password, **and every cluster's ESO service-account token**. Never needed in-cluster |
| `homelab-platform-<cluster>`, e.g. `homelab-platform-testnode` | the control node **and that cluster's ESO** | §2b: bootstrap secrets that keep rotating (the Cloudflare DNS-01 token, the two cephx keys). Ansible seeds them and ESO keeps them current, **from these same fields** |
| `homelab-apps-<cluster>`, e.g. `homelab-apps-testnode` | **that cluster's ESO** only | application secrets for that cluster only |

⚠ **A platform secret lives in exactly one place.** If it were left on
`control-node` as well, Ansible and ESO would read different copies and a
rotation would only half happen. The load task refuses that state.

**Vault names are `homelab-` + scope + (cluster).** Every vault shares the
prefix, so they group together in 1Password and are obvious at a glance; what
follows the prefix states the scope:

    homelab-infra                fleet-wide
    homelab-platform-<cluster>   exactly one cluster: the platform controllers' secrets
    homelab-apps-<cluster>       exactly one cluster: app secrets

⚠ **`homelab-` is the ESTATE, not a cluster.** It comes from the repo
(`ghcr.io/nighlabs/homelab-infra`, and ADR-0027's Bitwarden project name before
that) and covers Proxmox, Ceph, the network, k3s and — later — the Mac tier.
**No cluster is called `homelab`**, so nothing in a vault name repeats itself:
`homelab-apps-testnode`, `homelab-apps-edge`. ⚠ Keep it that way — naming a
cluster after the estate is what made the earlier `homelab-infra` /
`homelab-apps` pair read as one thing when they sit on different axes.

⚠ **Deliberately not `k8s-`.** `homelab-infra` holds the Proxmox API token, SSH
keys, Ceph credentials and the pfSense/FRR password — mostly not Kubernetes —
and [ADR-0001](../docs/decisions/0001-native-inference-on-the-mac.md) keeps the
Mac inference tier out of Kubernetes entirely, so its secrets will land in that
same vault. A `k8s-` prefix would claim a scope the vault does not have, which
is the failure mode this whole section exists to avoid.

⚠ **Also not `<cluster>-apps`.** That gave `homelab-infra` + `homelab-apps`,
which read as a matched pair while sitting on different axes — and at cluster #2
(`homelab-infra`, `homelab-apps`, `edge-apps`) it invites reading the infra
vault as cluster `testnode`'s, which it is not.

**Create all three**, per cluster for the last two:

```sh
op vault create homelab-infra
op vault create homelab-platform-testnode
op vault create homelab-apps-testnode
```

⚠ Create the apps vault even while it is empty. The ESO service account's
grant names it and cannot be widened later (§1.4), and an app secret that shows
up early then has a **correct home on day one** instead of drifting into
`control-node`.

**Why the infra vault is fleet-wide but the platform and apps vaults are per-cluster.** The
control node provisions every cluster, so a per-cluster split there would only
fragment one Proxmox credential across vaults that the same actor reads anyway —
no boundary gained. Per-cluster values already live in this vault as
**cluster-suffixed fields** (`k3s_token_<cluster>`), which is ADR-0026's
convention and needs no second vault.

ESO is the opposite case: each cluster runs its own, holding its own token in
its own Kubernetes Secret. ⚠ **This is the same argument that makes k3s join
tokens per-cluster (ADR-0026): a compromised cluster must not take the fleet
with it.** A `ClusterSecretStore` names exactly one vault and cannot reach a
second, so cluster A's ESO structurally cannot read cluster B's platform or app
secrets.

⚠ **This is a change in shape from ADR-0027, and the reason is worth knowing.**
That record specified *one* apps project — but BWS capped the free tier at **3
projects and 3 machine accounts**, which is also why its migration write account
had to be deleted to leave ESO a slot. A single shared apps project was what the
budget allowed, not what the blast-radius argument wanted. 1Password allows
**100 service accounts and unlimited vaults**, so the constraint is gone and the
per-cluster shape is simply affordable now.

⚠ **Every one must be a vault you created.** A service account can never read
a built-in Personal, Private or Employee vault, nor the default Shared vault.

The consumers have very different exposure: the control node authenticates as
you, at a keyboard, while ESO's token lives in a Kubernetes Secret readable by
anything with cluster-admin or a pod exec in that namespace. One vault for both
would mean a cluster compromise hands over the Proxmox API token, SSH keys and
k3s join token — **cluster compromise escalating to hypervisor compromise** via
credentials ESO never needed.

⚠ **`eso_op_service_account_token_<cluster>` belongs in `homelab-infra`, not in
any apps vault.** It is read by the control node, which seeds it into that
cluster. Filing it with the app secrets would let ESO read and rotate the
credential gating its own access — the same principle as secret zero: *the
thing that grants access cannot live behind the access it grants.* The
cluster suffix follows ADR-0026, exactly like `k3s_token_<cluster>`.

### 1.4 Service accounts — only where a desktop app cannot reach

**Skip this entirely if you run plays by hand on a Mac.** Mode 1 covers that,
and a service account you do not need is a credential you have to manage.

Create one for: **ESO** (mandatory — a pod has no desktop app), CI, or an
unattended/Linux control node.

```sh
# ESO — ONE PER CLUSTER, granted EXACTLY that cluster's platform + apps vaults.
# It must never reach homelab-infra, and never another cluster's vault.
# bootstrap-cluster.yml asserts this grant before it seeds the token.
op service-account create eso-testnode \
  --vault homelab-platform-testnode:read_items \
  --vault homelab-apps-testnode:read_items

# only if you also need unattended runs of these plays:
op service-account create homelab-control-node \
  --vault homelab-infra:read_items \
  --expires-in 180d
```

⚠ **One ESO service account per cluster, not one shared.** A shared token in
two clusters' Secrets means either cluster's compromise exposes both vaults,
which throws away the per-cluster split for nothing — the accounts are free
(100 of them) and the grant is the whole point.

⚠ **Service-account permissions and vault access are IMMUTABLE.** They cannot
be edited after creation; a different grant means a *new* service account and a
new token. Consequences worth reading twice:

- **Grant every vault it will ever need, at creation.** ⚠ A control-node
  account needs `homelab-infra` **and every `homelab-platform-<cluster>`**,
  because `bootstrap-cluster.yml` seeds the platform secrets from there
  (ADR-0038). It never needs an apps vault. An ESO account gets exactly its
  cluster's platform + apps vaults and never more.
- ⚠ **Defaulting to mode 1 removes this trap from the control-node side
  altogether**, which is a real argument for it: with no control-node service
  account, the only immutable grant in play is ESO's, and that one is
  unambiguous (`homelab-platform-testnode` + `homelab-apps-testnode`, read-only).
- **`read_items` only.** Nothing in the run-time path writes. The one thing that
  does write — the migration in §4 — runs as *you*, not as any service account.
- **The token is displayed exactly once** and 1Password cannot show it again.
  Store it in the same sitting (§1.5). Losing it means a new service account,
  which means re-making the grant decision above.

Budget is not a constraint here: 100 service accounts and unlimited vaults,
against BWS's 3 projects / 3 machine accounts — the squeeze that forced deleting
the old migration write account is gone.

### 1.5 Storing a service-account token in the Keychain (mode 2 only)

**Not needed for mode 1.** This is for running these plays unattended on a Mac;
on CI or Linux, export `OP_SERVICE_ACCOUNT_TOKEN` instead and skip the rest.

```sh
security add-generic-password -a "$USER" -s OP_SERVICE_ACCOUNT_TOKEN -U -w
# -w MUST be last: with no value after it, security prompts (keeping the token
# out of shell history). Put -w mid-args and it swallows the next flag as its
# value instead of prompting.
security find-generic-password -w -s OP_SERVICE_ACCOUNT_TOKEN -a "$USER"   # verify
```

⚠ **Not the Passwords app, and not Keychain Access.** Those are different
stores: Passwords.app manages the *synced iCloud Keychain*, while the `security`
CLI reads the *local* `login.keychain-db`. Items created by one are invisible to
the other, and macOS nudging you toward Passwords is irrelevant here. (Keychain
Access.app was **removed in macOS 26**. Verified on 26.6.1: the `security` round
trip works.)

**Silent read, or prompt on every read — your choice.** As written above,
`security` trusts itself for items it created, so reads are silent. To require
authorization instead, create the item with an EMPTY trusted-application list:

```sh
security add-generic-password -a "$USER" -s OP_SERVICE_ACCOUNT_TOKEN -U -T "" -w
```

⚠ **That dialog asks for your login password — there is no Touch ID.** It is the
legacy SecurityAgent keychain-ACL prompt, and `security` has no biometry option
(its help lists only `-A` and `-T`).

⚠ **Cost: one prompt per PLAY, not per run.** The load task is included once per
play, so `render-frr-config.yml` prompts once, `bootstrap-cluster.yml` twice and
a full `site.yml` **four times**. In the dialog click **Allow**, not *Always
Allow* — the latter adds the caller to the ACL and permanently defeats the point.

**Want Touch ID?** That is mode 1 (§1.2) — delete this Keychain item and it is
what you get. If you specifically want Touch ID *and* a scoped read-only token,
store the token in a personal 1Password item and export it from your shell
profile; the precedence chain below already prefers the environment, so it needs
no repo change.

**Precedence**, highest first: `-e op_service_account_token=…` → the
`OP_SERVICE_ACCOUNT_TOKEN` environment variable (CI, Linux control nodes) → the
Keychain item.

⚠ **`OP_CONNECT_HOST` / `OP_CONNECT_TOKEN` beat all three.** 1Password gives
Connect precedence over service accounts, so a stray pair left over from another
project silently redirects every read. The load task refuses to run if they are
set, rather than authenticate as something you did not choose.

---

## 2. The item and its fields

**Two items** in the `homelab-infra` vault: `control-node` (below) and
`eso-service-accounts` (end of this section), both category **Secure Note**.
Values are custom **fields**, grouped into purpose **sections**. The platform
vault's items are in §2b.

⚠ **Field labels ARE the secret names.** `group_vars/all/vars.yml` indexes
`secrets` by them, so they must match the first column exactly, and must be
**unique across every item** the account reads — not merely within one item.
1Password will happily let two items each carry a `base_domain`; the load task
refuses, because otherwise one silently wins and a value you never see is in
play.

⚠ The long opaque ones (`proxmox_api_token_secret`, `k3s_token_<cluster>`) fail
confusingly and late if truncated — paste, don't retype. Better still, don't
type any of them: §4 renders the whole item from the old store.

🔑 = a credential, and the field type must be **concealed**. The rest is
topology — still not for Git, but a different tier (root `CLAUDE.md`).

### Section: Proxmox

| Field label | Type | Format / example |
|---|---|---|
| `proxmox_api_host` | text | hostname or IP of the PVE API |
| `proxmox_api_user` | text | `ansible@pve` |
| `proxmox_api_token_id` | text | the token's ID part — ⚠ **not** a credential despite the name |
| **`proxmox_api_token_secret`** 🔑 | concealed | the token's secret part |
| `proxmox_node` | text | PVE node name, as PVE knows it |
| `proxmox_ssh_addr` | text | address the `pve` inventory alias connects to |
| `proxmox_ssh_user` | text | `provisioner` (or `root`) |
| `proxmox_vm_storage` | text | e.g. `local-lvm` |
| `proxmox_snippet_storage` | text | e.g. `cephfs` |
| `proxmox_snippet_dir` | text | e.g. `/mnt/pve/cephfs/snippets` |

### Section: Networks

| Field label | Type | Format / example |
|---|---|---|
| `dmz_subnet_base` | text | **first three octets only** — `10.0.1`, no trailing dot |
| `dmz_vlan` | text | integer as a string — `2` (cast with `\| int` on use) |
| `dmz_bridge` | text | `vmbr0` |
| `dmz_gateway` | text | full address — `10.0.1.1`. Also the BGP peer IP |
| `ceph_subnet_base` | text | first three octets only |
| `ceph_vlan` | text | integer as a string |
| `ceph_bridge` | text | `vmbr1` |
| `lb_range_base` | text | **first two octets only** — LB range is `<base>.<cluster index>.0/24` |
| `dns_servers` | text | **one per line** (see §3) |

### Section: Access

| Field label | Type | Format / example |
|---|---|---|
| `ssh_authorized_keys` | text | **one key per line** (see §3) |
| **`frr_master_password`** 🔑 | concealed | pfSense FRR daemon password |

### Section: Edge: gone from this item

`base_domain` and `cloudflare_api_token` both live in the cluster's platform
vault, together on its `cert-manager` item (§2b). Delete the section from
`control-node` once they are moved.

### Section: Storage (ceph-csi against the existing Proxmox Ceph)

| Field label | Type | Format / example |
|---|---|---|
| `ceph_fs_name` | text | PVE's **existing** CephFS name, from `ceph fs ls` — we join it, we don't create it |
| `ceph_mons` | text | Mon addresses, **one per line** (see §3) — `10.0.2.21:6789` |
| `ceph_fsid` | text | 36-char cluster uuid from `ceph fsid`; doubles as ceph-csi's `clusterID` |

The two cephx **keys** are not on this item. They live in the cluster's
platform vault (§2b).

**Only `ceph_fs_name` is needed up front.** The other two, and the keys, are
*produced* by `docs/proxmox-ceph-k8s-setup.md` §4.6, which prints them under
exactly these names. `render-ceph-setup.yml` checks for them softly and says which are
missing, so a first run is possible before they exist.

> ⚠ `ceph_mons` must be **public-network** addresses. The Ceph cluster
> (replication) network is untagged on the same bond as the public VLAN, so an
> address from it looks plausible and routes nowhere from a k3s node. Read them
> off `ceph mon dump`; the render asserts they're inside `ceph_subnet_base`.

`ceph_mons`, `ceph_fsid` and the pool/group names reach gitops/ as
placeholders via `cluster-topology`.

### Section: Clusters — one set per cluster in `inventory/nodes.yml`

Named `<prefix>_<cluster>`, shown here for `nc-prod`.

| Field label | Type | Required? |
|---|---|---|
| **`k3s_token_nc-prod`** 🔑 | concealed | **yes** for any cluster with k3s nodes |
| **`k3s_agent_token_nc-prod`** 🔑 | concealed | **yes** for any cluster with workers; must differ from `k3s_token_*` |
| `k3s_tls_sans_nc-prod` | text | optional — omit the field entirely if no extra SANs |

Adding a cluster `edge` means adding `k3s_token_edge`, plus `k3s_agent_token_edge`
if it has workers. `vars.yml` assembles the maps from the `clusters` keys.

Generate each token separately with `openssl rand -hex 32`. Workers hold only the
agent token; the server token is effectively cluster-admin
([ADR-0047](../docs/decisions/0047-separate-k3s-agent-token.md)).

⚠ **Omit an optional field rather than leaving it empty.** The load task drops
empty values so that absent and empty read the same, because `k3s_tls_sans_*` is
detected *by absence* — an empty string would satisfy a presence check while
contributing nothing. A misnamed one is caught loudly by the preflight assert
(ADR-0033); an empty one would not be.

### Item `eso-service-accounts` (same vault, its own item)

One concealed field **per cluster**, `eso_op_service_account_token_<cluster>` 🔑.
That is the same cluster-suffixed naming as `k3s_token_<cluster>` (ADR-0026).
It is listed in `op_items` in `vars.yml`, so every play reads it (one call).
`bootstrap-cluster.yml` seeds it into `external-secrets/onepassword-service-account`
after asserting that the token sees exactly that cluster's platform and apps
vaults (§1.4).

Its own item, not fields on `control-node`, so the credentials gating cluster
access stay visibly and separately rotatable rather than having their history
coupled to everything else. ⚠ It lives here and **not** in either vault it
grants: the thing that grants access cannot live behind the access it grants.

## 2b. The platform vault: `homelab-platform-<cluster>`

Two items per cluster, category **Secure Note**, with the same layout in every
cluster's vault. ⚠ **Labels are PLAIN here**, with no `_<cluster>` suffix.
ESO's remote refs read them as `<item>/<label>`, and the load task adds the
suffix itself when it reads them (`cloudflare_api_token` →
`cloudflare_api_token_testnode`). Put the fields **outside any section** (see
the note below the table).

| Item | Field label | Type | Format / example |
|---|---|---|---|
| `cert-manager` | `base_domain` | text | the cluster's apex zone, bare: `example.net`, no wildcard, no trailing dot. Reaches gitops/ as `${base_domain}` via `cluster-topology`, not via ESO |
| `cert-manager` | **`cloudflare_api_token`** 🔑 | concealed | Cloudflare API token with **Zone > DNS > Edit** *and* **Zone > Zone > Read** (cert-manager looks the zone id up by name), zone resources scoped to that one zone. ⚠ An **account-owned** token works but returns `Invalid API Token` from `/user/tokens/verify`; verify with `GET /zones` instead |
| `ceph-csi` | **`ceph_k8s_rbd_key`** 🔑 | concealed | cephx key for this cluster's RBD user, `client.k8s-<cluster>-rbd`. Printed by the keys script |
| `ceph-csi` | **`ceph_k8s_cephfs_key`** 🔑 | concealed | cephx key for this cluster's CephFS user, `client.k8s-<cluster>-cephfs` |

⚠ **A value lives in the vault that matches its SCOPE, whatever delivers it
to the cluster** (ADR-0038). That is why `base_domain` is here although ESO
never reads it (it reaches the cluster through `cluster-topology`):

- **`base_domain` + `cloudflare_api_token` are one scope, the DNS zone.** A
  zone-scoped token cannot solve DNS-01 for another zone, so if one forks the
  other **must** fork with it (ADR-0035). One item makes that structural.
  Each cluster has its own zone and its own token, so a test cluster cannot
  issue for, or edit, another cluster's zone.
- **`ceph_fs_name`, `ceph_mons`, `ceph_fsid` stay on `control-node`.** They
  describe the Proxmox Ceph, which every k8s cluster on that site shares, so a
  per-cluster vault would hold one copy per cluster. `render-ceph-setup.yml`
  also needs `ceph_fs_name` on a first run, before any platform item exists.
  The cephx *keys* are here because they belong to the cephx users, which
  are per-cluster (ADR-0044).

**No sections here** is a precaution, not a requirement. 1Password's reference
syntax makes the section optional when a label is unique in its item, but
ESO's SDK lookup of a sectioned field is unverified, and one- or two-field
items gain nothing from sections.

Read by `bootstrap-cluster.yml`, which **creates** the `cert-manager/cloudflare-api-token`
and `ceph-csi/ceph-csi-{rbd,cephfs}` Secrets, and by that cluster's ESO, which
**keeps them current** (`creationPolicy: Merge`, refresh 24h). To rotate, edit
the field here, then force a sync (`gitops/CLAUDE.md`, "ESO + 1Password").
There is no need to re-run Ansible, though doing so is harmless because both
read the same field.

⚠ **Never copy these keys between clusters.** Each cluster has its own cephx
users (ADR-0044); create them with `docs/proxmox-ceph-k8s-setup.md`.

---

## 3. Multi-line values

Three fields hold lists: `dns_servers`, `ssh_authorized_keys`, `ceph_mons`.
**Put one entry per line** in the field — no commas, no JSON, no quoting. Blank
lines and stray whitespace are stripped.

```
ssh-ed25519 AAAA...  chris@laptop
ssh-ed25519 AAAA...  chris@desktop
```

1Password has no list field type — fields are `text` / `password` / `email` /
`url` / `date` / `monthYear` / `phone` / `otp` / `file`, every one a single
scalar — so JSON here would reintroduce exactly the hand-authoring problem that
grouping avoided, for no gain.

⚠ **The obvious alternative, and why not.** With no array type the only other
shape is *N* discrete fields (`ceph_mon_1`, `ceph_mon_2`, …), scanned by prefix
off `secret_names`. That is more 1Password-native and needs no parsing, so it is
a fair question — but it loses on three counts:

- **Consistency:** four values share the one-per-line convention
  (`dns_servers`, `ssh_authorized_keys`, `k3s_tls_sans_*`, `ceph_mons`).
  Converting one splits the convention; converting all four is churn.
- **The runbook pastes into it.** `ceph-k8s-<cluster>-keys.sh` prints `ceph_mons` as a
  one-per-line block for direct paste (`docs/proxmox-ceph-k8s-setup.md` §4.6).
  Numbered fields would mean splitting that output by hand — the transcription
  the rendered script exists to eliminate.
- **The count becomes implicit.** Delete `ceph_mon_2` and you are left with
  `_1` and `_3`: it still works, it reads as broken, and nothing states "this
  is the whole list". One field per *concept* is the thing you actually edit.

The parse is barely a format:
`.splitlines() | map('trim') | reject('equalto', '')` absorbs trailing newlines
and stray whitespace.

⚠ **This is the one place the old BWS reasoning is INVERTED rather than
carried over.** Under Bitwarden, one-secret-per-value was forced: a BWS secret
has no fields — Name + Value + Notes, where Value is a single opaque string — so
grouping meant hand-authoring JSON into a textarea with no validation, where a
missing comma surfaced as an Ansible failure much later. **1Password items have
first-class fields with a label and a type, each independently editable in a
real form.** That premise is void, so grouping is now the *correct* shape, not a
compromise — and it is also what keeps the API call count at one per item
(ADR-0034).

---

## 4. Verify

```sh
cd ansible
uv run ansible-playbook playbooks/render-frr-config.yml -v
```

`render-frr-config.yml` is the safest first run — it only reads inventory and
writes two local files, touching neither Proxmox nor any node.

At `-v` the load step prints **names and a count, never values**:

```
Loaded N secret(s) from 1Password vault(s) homelab-infra (2 item(s), 2 API call(s)): base_domain, ceph_bridge, ...
```

That list is the thing to read when a `{{ secrets.x }}` comes back undefined —
it tells you whether the field is missing from 1Password or just misspelled here.

### Rate limits

The daily cap is **per account, shared across every service account** — not per
token. On Individual/Families that is **1,000 requests / 24h** (Teams 5,000,
Business 50,000), plus 1,000 reads/hour per token.

This repo's Ansible usage is nowhere near it: one `op item get` per item per
play, so ~4 calls for a full `site.yml`. ⚠ **ESO is the one that would bite** —
roughly `N_externalsecrets × (24h / refreshInterval)`, about 480/day at the
default `1h` with 20 `ExternalSecret`s, and an invalid token can burn a *daily*
quota at retry cadence in minutes. Read ADR-0034's rate-limit section before
that milestone; it is a subscription-tier question, not an engineering one.

If the cap ever does bite here, pin `op_vault` and `op_items` to UUIDs rather
than titles — resolving a title costs an extra lookup per call, and passing ids
is 1Password's own advice for staying under the limit.

---

## 5. Common failures

| Symptom | Cause |
|---|---|
| `The 1Password CLI (op) is not on PATH` | `brew install 1password-cli` |
| `op X is too old` | Service accounts need >= 2.18.0. Below it, `op` ignores the token and hangs waiting for an interactive session |
| `No 1Password service account token` | Keychain item missing — or present but unreadable (locked keychain, dismissed authorization dialog). ⚠ Check with `security find-generic-password` before creating a second item; the lookup masks the difference so the missing-item case can report at all |
| `OP_CONNECT_HOST/OP_CONNECT_TOKEN are set` | Connect takes precedence over service accounts. `unset` them |
| `isn't a vault in this account` | Wrong `op_vault`, or no grant — ⚠ grants are immutable, so a missing one needs a new service account. `op vault list` shows what the token can see. Also: service accounts can never read built-in Personal/Private/Employee or default Shared vaults |
| `isn't an item` | Wrong title in `op_items`. `op item list --vault homelab-infra` |
| `(429) Too Many Requests` | Daily cap is per **account**, shared across service accounts, and does not reset on the hour. See §5 |
| `Duplicate field label(s)` | The same label exists on two items in scope; the load task refuses rather than picking a winner |
| `'secrets' is undefined` | A play that didn't include `tasks/load-secrets.yml` |
| `'dict object' has no attribute 'x'` | Field missing or mislabelled — compare against the `-v` list above |
| A secret silently absent | The field exists but its **value is empty**. Empty values are dropped deliberately, so that absent and empty read alike (see §2, Clusters) |
