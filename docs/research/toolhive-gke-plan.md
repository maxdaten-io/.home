# ToolHive MCP gateway on GKE: implementation plan

Plan, 2026-12-19. Follows the recommendation in
[central-mcp-setup.md](central-mcp-setup.md) (addendum, variant A). Nothing
here is deployed; every step that touches `gitops` or `betrieb.systems` goes
through those repos' own workflows (their CLAUDE.md / AGENTS.md, convco,
pre-push validation, Flux).

This public version leaves out infrastructure identifiers and platform
security details, and shows placeholders instead.

ToolHive facts are from `stacklok/toolhive` at tag **v0.81.0** (2026-12-17);
paths below are relative to that repo. Platform facts are from
`maxdaten-io/gitops` and `maxdaten-io/betrieb.systems` as checked out today.

## Goal

One public MCP endpoint, `https://mcp.betrieb.systems/mcp`, that Claude Code,
Codex and Antigravity reach with OAuth (DCR/CIMD), sign in with Google, and
get one curated tool set from. Dangerous Picnic tools are blocked server-side,
for every harness at once. Picnic credentials and session never leave the
cluster.

## Scope

| Server | Where | Why |
|---|---|---|
| picnic | `MCPServer` in the cluster | credentials + 2FA session belong server-side; tool policy matters (money) |
| exa | `MCPServerEntry` → `https://mcp.exa.ai/mcp`, API key injected from a Secret | removes the plaintext key from both `.claude.json` files |
| context7 | `MCPServerEntry` → `https://mcp.context7.com/mcp` | free tier needs no key; one URL for all harnesses |
| terraform, nixos | **stay local** (stdio from Nix) | no secrets, nothing to govern; each costs 2 pods (quota, below) |
| devenv | **stays local** per project | must run in the project root |

Phase 2 (optional): terraform and nixos as `MCPServer`s once the quota is
raised.

## Constraints found

1. **betrieb.systems is a tenant**, not the cluster owner. Its Flux
   Kustomizations target one namespace on a shared
   cluster; operators (external-secrets, cert-manager,
   cloud-sql-proxy-operator) live in `gitops/k8s/01-platform/main/`. The
   ToolHive CRDs (cluster-scoped) and operator therefore go into **gitops**;
   the MCP resources into **betrieb.systems**.

1. **ResourceQuota** on the tenant namespace (pods, services, ConfigMaps,
   Secrets, CPU and memory requests), shared with the existing workloads.
   ToolHive per resource (`docs/operator/mcpserver-workloads.md`,
   `controllers/*`):

   | Resource | Pods | Services | ConfigMaps | Secrets |
   |---|---|---|---|---|
   | MCPServer (stdio) | 2 (proxy Deployment + server StatefulSet) | 1 | 1 | 0 |
   | MCPServerEntry | 0 | 0 | 0 | 0 |
   | VirtualMCPServer | 1 | 1 | 1 | 1 (`<n>-hmac-secret`) |

   Phase 1 = picnic + vMCP + Redis for auth storage = **4 pods, 3 services,
   2 ConfigMaps, 2 PVCs** (+1 surge pod per rollout). Fits. Adding terraform
   and nixos as two-pod `MCPServer`s would add 4 pods and very likely hit the
   pod quota.

1. **Namespace is `autopilot-spot`** (`cloud.google.com/default-compute-class`).
   Pods get preempted. With the auth server's `storage: memory`, every vMCP
   restart drops DCR registrations and refresh tokens → harnesses must sign
   in again. This plan therefore uses `storage: redis` backed by a small
   Valkey StatefulSet with AOF on a PVC (step 4, `redis.yaml`).

1. **Default-deny ingress** on the namespace; the load balancer and the vMCP →
   picnic proxy path have to be allowed.

1. **Gateway** `platform-gateway` listener `https-betrieb-systems` is
   `*.betrieb.systems` with a wildcard cert: `mcp.betrieb.systems` needs only
   an HTTPRoute and a DNS record.

## ToolHive facts this plan relies on (v0.81.0)

- Charts: `oci://ghcr.io/stacklok/toolhive/toolhive-operator-crds` and
  `oci://ghcr.io/stacklok/toolhive/toolhive-operator`, version 0.81.0
  (`deploy/charts/*/Chart.yaml`).
- Operator can be namespace-scoped: `operator.rbac.scope: namespace`,
  `operator.rbac.allowedNamespaces: [...]`; requires
  `operator.features.storageVersionMigrator: false`
  (`deploy/charts/operator/values.yaml`, `templates/validate-features.yaml`).
- **No aggregated ClusterRoles** ship; tenant `admin` cannot `kubectl` the CRs
  until gitops adds one.
- All CRDs serve `v1beta1` (storage); `v1alpha1` is deprecated.
- **`npx://` / `uvx://` images do not work on Kubernetes**
  (`pkg/container/images/image.go:33` returns a no-op manager). Build the
  picnic image: `thv build --tag <img> npx://mcp-picnic@1.16.3`, or
  `thv build --dry-run -o Dockerfile …` and build in CI (`docs/cli/thv_build.md`).
- `MCPServer.spec.volumes` is hostPath only; **a PVC goes through
  `podTemplateSpec`** (container named `mcp`).
- `MCPServer.spec.resources` sizes the **proxy-runner**; the server container
  is sized in `podTemplateSpec`. Set both, or Autopilot defaults eat the CPU
  quota (inference).
- `secrets: [{name, key, targetEnvName}]` injects via `secretKeyRef`. Use it,
  not `env:`: the proxy-runner Role can read pods (literal env values) in the
  namespace.
- `permissionProfile` has no effect in the operator: **no egress control** from
  ToolHive.
- Default MCP container security: non-root uid 1000, read-only root FS, drop
  ALL, RuntimeDefault seccomp (`pkg/container/kubernetes/security.go`).
  Node images need writable `HOME`/cache: mount an `emptyDir`.
- vMCP: Service `vmcp-<name>`, port **4483**; MCP at `/mcp`; auth server on
  the same port under `/oauth/*` and `/.well-known/*`; upstream callback
  `{resourceUrl}/oauth/callback`.
- Embedded auth server (`spec.authServerConfig`): `issuer`,
  `upstreamProviders[{type: oidc, oidcConfig{issuerUrl, clientId, clientSecretRef, redirectUri, scopes}}]`, `signingKeySecretRefs` (PEM,
  ES256 default), `hmacSecretRefs` (≥ 32 bytes), `storage{type: memory|redis}`,
  `cimd{enabled}`. Public-client DCR is always on. No redirect-URI allowlist
  field. Without the key refs, keys are ephemeral.
- Incoming auth: `type: oidc` + `oidcConfigRef` to an inline `MCPOIDCConfig`
  whose issuer equals the auth server's issuer.
- Cedar: `Action::"call_tool"`, `Tool::"<name>"`, parent `Backend::"<workload>"`;
  default deny, so permit first, then forbid. Principal attributes
  `claim_<claim>`, `thv_client_id`, `thv_scopes`. A `call_tool` forbid also
  hides the tool from `tools/list` (`docs/authz.md`).
- `config.aggregation.conflictResolution: prefix` renames every tool
  (`mcp-picnic_picnic_clear_cart`); `priority` keeps native names.
- Remote API keys: `MCPServerEntry.spec.headerForward.addHeadersFromSecret`.
- No upstream example combines embedded auth with Cedar; closest:
  `examples/operator/virtual-mcps/vmcp_production_full.yaml`,
  `vmcp_with_oidcconfig_ref.yaml`, `mcp-servers/mcpserver_with_pod_template.yaml`.

## Steps

### 0. Spike (half a day, before any platform PR)

Run on a kind cluster (`docs/kind/deploying-toolhive-operator.md`) or in the
tenant namespace with a throwaway name. Exit criteria, all must pass:

1. Claude Code: `claude mcp add --transport http hub <url>/mcp`, `/mcp` sign-in
   completes via DCR, tools list.
1. Codex: `[mcp_servers.hub] url = …`, `codex mcp login hub` completes.
1. Antigravity: `serverUrl` entry, OAuth completes with its hosted callback
   `https://antigravity.google/oauth-callback` (no redirect allowlist exists,
   so this should pass; verify).
1. A forbidden Picnic tool is absent from `tools/list` and refused on call.
1. Cedar sees `claim_email` from the Google id_token (unverified in code).
1. picnic pod keeps `session.json` across a pod delete (PVC via
   `podTemplateSpec`).
1. A Picnic login from a GCP egress IP doesn't trigger account lockout (2FA
   once, then session reuse).
1. With `storage: redis` on Valkey: delete the vMCP and Valkey pods, and all
   three harnesses keep working without signing in again.

If 3 or 5 fail, fall back to the Cloudflare variant in
`central-mcp-setup.md`; nothing below would have been merged yet.

#### Spike results (2026-12-20, kind, ToolHive 0.81.0)

Run on a local kind cluster (k8s 1.37) in the private colima VM, operator
namespace-scoped exactly as in step 1. Manifests, the stand-in Picnic server
and the scripted OAuth client are in [`toolhive-spike/`](https://github.com/maxdaten-io/.home/tree/0694b26fbaab64d992e2c3b33585866f001f9c4e/docs/research/toolhive-spike).
Stand-ins: a mock OIDC upstream (`navikt/mock-oauth2-server` 8.1.0, TLS with a
spike CA) instead of Google, and a fake Picnic MCP server with the same tool
names instead of the real one (see finding 1). The client is a stdlib Python
script that does what a harness does: DCR, PKCE, consent, upstream login,
token exchange, refresh, MCP calls.

| # | Criterion | Result |
|---|---|---|
| 1–3 | Harness sign-in | **Protocol level: pass.** 401 carries `resource_metadata` (RFC 9728); AS metadata has `registration_endpoint`, S256, `token_endpoint_auth_methods_supported: [none]`, `client_id_metadata_document_supported: true`. DCR + authorize reach the consent page for `https://antigravity.google/oauth-callback`, `http://localhost:<port>/callback` and `http://127.0.0.1:<port>/…`. **Not run with the real harnesses** (needs a browser and a resolvable upstream). |
| 4 | Forbidden Picnic tools | **Pass.** All 10 hidden from `tools/list` (4 of 14 fake tools visible plus Context7's 2) and `tools/call` returns 403 "call denied by authorization policy". |
| 5 | `claim_email` in Cedar | **Pass.** The access token carries `email`; `principal.claim_email == "owner@…"` permits the owner; another identity logs in but sees 0 tools and every call is 403. |
| 6 | Picnic state on PVC | **Pass** (fake server). PVC mounted via `podTemplateSpec`; the session file survives deleting the server pod. Restricted security context (uid 1000, read-only root, drop ALL) and the `mcp` container requests are applied. |
| 7 | Picnic from a GCP IP | **Not testable locally.** |
| 8 | Redis persistence | **Pass.** 48 keys survive a Valkey restart (AOF + RDB on the PVC); after deleting both the vMCP and Valkey pods, the old access token and the refresh token still work, no new login. |

Findings that change the plan:

1. **mcp-picnic logs in eagerly at startup and exits if that fails**
   ("Fatal error running server … AuthService.login"). Wrong credentials, a
   Picnic outage or a 2FA prompt crash-loop the pod. Criterion 7 matters more
   than assumed; the PVC with a valid session from first login is essential.
1. **`resource` must match exactly.** With `resourceUrl: https://host`, a
   client sending `resource=https://host/mcp` gets `invalid_target`, and vice
   versa. Set `audience` and `resourceUrl` to **`https://mcp.betrieb.systems/mcp`**
   (the URL harnesses connect to); ToolHive then serves the metadata at the
   RFC 9728 path `/.well-known/oauth-protected-resource/mcp`. Changing it later
   invalidates issued tokens.
1. **Audit is off by default.** `config.audit.enabled: true` emits one JSON
   line per tool call (`subjects.user` = email, `target.name` = tool,
   `outcome` success/denied, `backend_name`). No client id in the event.
1. **Consent page.** The embedded AS shows its own approval page before the
   upstream login, once per client (approvals remembered up to 30 days). Its
   POST requires a same-origin `Origin` header and the browser's cookie;
   harnesses open a real browser, so this is fine.
1. **DCR is open.** Any redirect URI registers (an arbitrary `https://` too)
   and any upstream identity gets a token. Cedar on `claim_email` is the
   real gate; keep the permit narrow.
1. **Upstream `issuerUrl` must be `https://`** (CRD pattern); private CAs via
   `caBundleRef`, cluster-internal IdPs need `allowPrivateIPs`. Irrelevant for
   Google, relevant for any self-hosted IdP.
1. **Operator chart defaults**: requests 10m / 64Mi, limits 500m / 128Mi
   (lower than the cost table assumed). vMCP default limits 500m / 512Mi.
1. Not tested: per-client Cedar rules on `thv_client_id` (impractical anyway:
   DCR client ids are random per registration), CIMD, real Google login, the
   Valkey image on GKE Autopilot.

Remaining before the platform PR: criterion 7 (real Picnic login from GKE,
one-off pod with the real image and credentials) and one real-harness login
per client against a public test hostname.

#### Spike round 2 (2026-12-20): open points resolved on kind

Files: [`toolhive-spike/`](https://github.com/maxdaten-io/.home/tree/0694b26fbaab64d992e2c3b33585866f001f9c4e/docs/research/toolhive-spike) (`t1.py`, `t4.py`, `t5.py`,
`hub-bots.yaml`, `fake-http.*`).

| # | Question | Result |
|---|---|---|
| T1 | Do open sessions see newly added servers? | **Yes.** Same session went from 6 to 9 tools within 20 s of adding an `MCPServerEntry`; the vMCP pushed `notifications/tools/list_changed` on the GET SSE stream and advertises `tools.listChanged: true`. Running harnesses need no reconnect. |
| T2 | Does disabling a user at the IdP end hub access? | **No (split revocation confirmed).** With the upstream IdP scaled to 0, refresh at the hub still succeeds and MCP calls work. Hub access lasts until the refresh token expires (30 d) unless revoked at the hub. The audit stream also records auth-server events (`auth_server.token.refresh`, `upstream_login.complete`, `user.create`). |
| T3 | Roles from a `groups` claim in Cedar? | **Yes.** `principal.claim_groups.contains("owner")` works with a JSON array from the upstream id_token: owner 9 tools, family 2 (only the permitted ones listed), no group 0. This is the Zitadel pattern once an Action flattens roles into `groups`. |
| T4 | Bots with their own identity? | **Yes, via a second `VirtualMCPServer` on the same `MCPGroup`** (`hub-bots`): `incomingAuth` OIDC against an external issuer with an explicit `jwksUrl` (no discovery needed), Cedar on `claim_sub` (SPIFFE-style). `n8n-bot` sees 1 tool, another bot 0, a human hub token gets 401; audit logs the SPIFFE ID as user. Costs 1 pod. |
| T5 | Token exchange (bot token → hub token)? | **Not by default.** All attempts `invalid_grant`; the CRD has `tokenExchange` / `trustedIssuers` settings (untested). T4 makes it unnecessary. |
| T6 | `MCPServerEntry` to an in-cluster `http://` URL (one pod per server)? | **Yes, with `allowPrivateEndpoint: true`**; without it the entry fails ("matches blocked internal hostname cluster.local"). Verified with a one-pod HTTP server. mcp-picnic's HTTP mode (v1.16.3 source): `ENABLE_HTTP_SERVER=true` (or `--enable-http`), `HTTP_PORT`, `HTTP_HOST` (default `localhost`, set `0.0.0.0`), endpoint `/mcp`, `/health`; it still logs in eagerly at start. So Picnic can be a plain Deployment + entry: 1 pod instead of 2. |
| T7 | vMCP health path for the HealthCheckPolicy? | `/health` and `/readyz` return 200 without auth (container probes use them). |
| T8 | Agent Registry labels on generated Deployments? | `MCPServer`: yes, `resourceOverrides.proxyDeployment.labels/annotations` land on the proxy Deployment. `VirtualMCPServer`: only pod-template metadata, no Deployment labels, so the hub needs manual registration. |

Bots (see [agent-platform.md](agent-platform.md)): a second `VirtualMCPServer`
validating projected Kubernetes ServiceAccount tokens works (verified on kind
with the API server's `/openid/v1/jwks`, `jwksAuthTokenPath`, Cedar on
`claim_sub`). Two traps: a `caBundleRef` ConfigMap name with dots
(`kube-root-ca.crt`) produces an invalid volume name, so copy the CA to a
dot-free ConfigMap; and without `conflictResolution: priority` the vMCP
renames tools to `<backend>_<tool>` (the default is `prefix`).

Also found: a refresh must send the same `resource` as the login
(`…/mcp`), else `invalid_target`. Harnesses do; hand-written clients must.

### 1. Platform: `maxdaten-io/gitops`

New `k8s/01-platform/main/toolhive/` (pattern: `external-secrets/`), added to
`k8s/01-platform/main/kustomization.yaml`:

- `namespace.yaml`: `toolhive-system`.
- `release.yaml`: two `OCIRepository` + `HelmRelease` pairs.
  - CRDs: chart `toolhive-operator-crds` 0.81.0, `crds.install: true`,
    `crds.keep: true`. Install first (`dependsOn`).

  - Operator: chart `toolhive-operator` 0.81.0, values:

    ```yaml
    operator:
      rbac:
        scope: namespace
        allowedNamespaces: ["<tenant-namespace>"]
      features:
        storageVersionMigrator: false
      env:
        - name: TOOLHIVE_SKIP_UPDATE_CHECK
          value: "true"
    ```
- `clusterrole-aggregate.yaml`: ClusterRole `toolhive-tenant-admin`, label
  `rbac.authorization.k8s.io/aggregate-to-admin: "true"`, full verbs on
  `toolhive.stacklok.dev/*` resources, so project owners can inspect and fix
  CRs with `kubectl`.
- Pin exact chart versions (not ranges like external-secrets' `0.12.x`):
  ToolHive ships every few days and its APIs still move.
- Quota: unchanged for phase 1. Phase 2 needs a bigger `pods` value for this
  project (new size or override in the ResourceSet template).

Validation: the repo's pre-push `kustomize-validate` (`krmc validate`), then
Flux reconcile; `kubectl get crd | grep toolhive`, operator pod Ready.

### 2. Picnic image: `maxdaten-io/betrieb.systems`

- `tools/mcp-picnic/` (local tooling convention) holds the Dockerfile from
  `thv build --dry-run -o Dockerfile npx://mcp-picnic@1.16.3`, or a minimal
  `node:<lts>-alpine` image installing `mcp-picnic@1.16.3` with `npm ci`
  against a committed lockfile (pins the dependency tree, unlike `npx -y`).
- CI: a workflow next to `.github/workflows/publish-manifests.yaml` builds and
  pushes `${artifactRegistryUrl}/mcp-picnic:1.16.3` on tag. Pinned tag, never
  `latest` (AGENTS.md).

### 3. Secrets

GCP Secret Manager entries in `k8s/gcp/secrets.yaml` (Crossplane `Secret`
resources, values set out of band), mapped by a new
`k8s/app/secrets/mcp-external-secret.yaml`:

| Secret Manager | k8s Secret / key | Source |
|---|---|---|
| `mcp-picnic-username`, `mcp-picnic-password` | `picnic-creds` / `username`, `password` | Keychain item `mcp-picnic` |
| `mcp-exa-api-key` | `exa` / `api-key` | **new** Exa key |
| `mcp-google-oauth-client-secret` | `google-oauth` / `client-secret` | step 5 |
| `mcp-as-signing-key`, `mcp-as-hmac` | `vmcp-as-keys` / `signing.pem`, `hmac` | `openssl ecparam -name prime256v1 -genkey -noout \| openssl pkcs8 -topk8 -nocrypt`; `openssl rand -base64 48` |
| `mcp-auth-redis-password` | `mcp-auth-redis` / `password` | `openssl rand -base64 32` |

Redis keeps the token and client records; the persisted signing and HMAC keys
keep those tokens verifiable after a restart. Both are needed. That adds 5
Secrets plus vMCP's own `hmac-secret`; check the Secret quota against
current usage.

### 4. Tenant manifests: `betrieb.systems/k8s/app/mcp/`

Own `kustomization.yaml` with explicit resources (AGENTS.md), added to
`k8s/app/kustomization.yaml`. No namespaces in manifests (Flux injects).
`apiVersion: toolhive.stacklok.dev/v1beta1` for all ToolHive kinds.

```yaml
# pvc.yaml
apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: picnic-state}
spec:
  accessModes: [ReadWriteOnce]
  resources: {requests: {storage: 1Gi}}
---
# group.yaml
kind: MCPGroup
metadata: {name: tools}
spec: {description: "central MCP hub"}
---
# picnic.yaml
kind: MCPServer
metadata: {name: mcp-picnic}
spec:
  groupRef: {name: tools}
  image: ${artifactRegistryUrl}/mcp-picnic:1.16.3
  transport: stdio
  proxyMode: streamable-http
  secrets:
    - {name: picnic-creds, key: username, targetEnvName: PICNIC_USERNAME}
    - {name: picnic-creds, key: password, targetEnvName: PICNIC_PASSWORD}
  env:
    - {name: PICNIC_COUNTRY_CODE, value: DE}
    - {name: PICNIC_SESSION_FILE, value: /data/session.json}
    - {name: PICNIC_DEVICE_FILE, value: /data/device.json}
    - {name: HOME, value: /tmp}
  resources: # proxy-runner
    requests: {cpu: 50m, memory: 64Mi}
    limits: {memory: 128Mi}
  podTemplateSpec:
    spec:
      volumes:
        - {name: data, persistentVolumeClaim: {claimName: picnic-state}}
        - {name: tmp, emptyDir: {}}
      containers:
        - name: mcp
          volumeMounts:
            - {name: data, mountPath: /data}
            - {name: tmp, mountPath: /tmp}
          resources:
            requests: {cpu: 100m, memory: 192Mi}
            limits: {memory: 384Mi}
---
# remotes.yaml
kind: MCPServerEntry
metadata: {name: exa}
spec:
  groupRef: {name: tools}
  remoteUrl: https://mcp.exa.ai/mcp
  transport: streamable-http
  headerForward:
    addHeadersFromSecret:
      - {headerName: x-api-key, valueSecretRef: {name: exa, key: api-key}}
---
kind: MCPServerEntry
metadata: {name: context7}
spec:
  groupRef: {name: tools}
  remoteUrl: https://mcp.context7.com/mcp
  transport: streamable-http
---
# auth.yaml
kind: MCPOIDCConfig
metadata: {name: hub-issuer}
spec:
  type: inline
  inline: {issuer: https://mcp.betrieb.systems}
---
# vmcp.yaml
kind: VirtualMCPServer
metadata: {name: hub} # Service vmcp-hub:4483
spec:
  groupRef: {name: tools}
  serviceType: ClusterIP
  config:
    audit:
      enabled: true # off by default; one JSON line per tool call
    aggregation:
      conflictResolution: priority # keep native tool names (picnic_*)
      conflictResolutionConfig:
        priorityOrder: [mcp-picnic, exa, context7]
  authServerConfig:
    issuer: https://mcp.betrieb.systems
    signingKeySecretRefs: [{name: vmcp-as-keys, key: signing.pem}]
    hmacSecretRefs: [{name: vmcp-as-keys, key: hmac}]
    storage:
      type: redis
      redis:
        addr: mcp-auth-redis:6379
        aclUserConfig:
          passwordSecretRef: {name: mcp-auth-redis, key: password}
    cimd: {enabled: true}
    primaryUpstreamProvider: google
    upstreamProviders:
      - name: google
        type: oidc
        oidcConfig:
          issuerUrl: https://accounts.google.com
          clientId: <client-id>.apps.googleusercontent.com
          clientSecretRef: {name: google-oauth, key: client-secret}
          redirectUri: https://mcp.betrieb.systems/oauth/callback
          scopes: [openid, email, profile]
  incomingAuth:
    type: oidc
    oidcConfigRef:
      name: hub-issuer
      audience: https://mcp.betrieb.systems/mcp # spike: must equal the client's `resource`
      resourceUrl: https://mcp.betrieb.systems/mcp
    authzConfig:
      type: inline
      inline:
        policies:
          - |
            permit(principal, action, resource)
            when { principal has claim_email && principal.claim_email == "<owner-email>" };
          - |
            forbid(principal, action == Action::"call_tool", resource in Backend::"mcp-picnic")
            when { [Tool::"picnic_clear_cart", Tool::"picnic_add_recipe_to_cart",
                    Tool::"picnic_remove_recipe_from_cart", Tool::"picnic_set_delivery_slot",
                    Tool::"picnic_cancel_delivery", Tool::"picnic_rate_delivery",
                    Tool::"picnic_send_delivery_invoice_email", Tool::"picnic_get_payment_profile",
                    Tool::"picnic_get_wallet_transactions",
                    Tool::"picnic_get_wallet_transaction_details"].contains(resource) };
  outgoingAuth: {source: discovered}
  podTemplateSpec:
    spec:
      containers:
        - name: vmcp
          resources:
            requests: {cpu: 100m, memory: 128Mi}
---
# httproute.yaml
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata: {name: mcp}
spec:
  parentRefs:
    - {name: platform-gateway, namespace: gateway, sectionName: https-betrieb-systems}
  hostnames: [mcp.betrieb.systems]
  rules:
    - backendRefs: [{name: vmcp-hub, port: 4483}]
---
# redis.yaml — auth server storage (see "Auth storage: Redis" below)
apiVersion: v1
kind: Service
metadata: {name: mcp-auth-redis}
spec:
  selector: {app: mcp-auth-redis}
  ports: [{name: redis, port: 6379}]
---
apiVersion: apps/v1
kind: StatefulSet
metadata: {name: mcp-auth-redis}
spec:
  serviceName: mcp-auth-redis
  replicas: 1
  selector: {matchLabels: {app: mcp-auth-redis}}
  template:
    metadata: {labels: {app: mcp-auth-redis}}
    spec:
      securityContext:
        runAsNonRoot: true
        runAsUser: 999
        fsGroup: 999
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: valkey
          image: valkey/valkey:<pinned 8.x tag>
          # Flags instead of a config file: no ConfigMap (quota).
          args:
            - valkey-server
            - --dir
            - /data
            - --appendonly
            - "yes"
            - --appendfsync
            - everysec
            - --maxmemory
            - 64mb
            - --maxmemory-policy
            - noeviction
            - --requirepass
            - $(REDIS_PASSWORD)
          env:
            - name: REDIS_PASSWORD
              valueFrom: {secretKeyRef: {name: mcp-auth-redis, key: password}}
          ports: [{containerPort: 6379, name: redis}]
          readinessProbe:
            exec:
              command:
                - sh
                - -c
                - valkey-cli -a "$REDIS_PASSWORD" --no-auth-warning ping | grep -q PONG
          resources:
            requests: {cpu: 50m, memory: 128Mi}
            limits: {memory: 128Mi}
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: [ALL]}
          volumeMounts: [{name: data, mountPath: /data}]
  volumeClaimTemplates:
    - metadata: {name: data}
      spec:
        accessModes: [ReadWriteOnce]
        resources: {requests: {storage: 1Gi}}
```

Plus, following the n8n/paperless pattern:

- `healthcheckpolicy.yaml` for `vmcp-hub`, path `/health` (verified; the
  LB otherwise probes `/`, which needs auth).
- A `GCPBackendPolicy` with a longer `timeoutSec`: the global external ALB
  defaults to 30 s, which cuts streamable-HTTP SSE responses (verify actual
  behaviour in the spike).
- DNS: `k8s/gcp/dns-records.yaml` CNAME `mcp.betrieb.systems.` →
  the platform gateway (same target as the other apps).

Verified in the spike: `claim_email` availability, the Cedar
`.contains(resource)` form, the `/mcp` resource, Redis storage, the PVC via
`podTemplateSpec`. Still unverified: the Exa header name (`x-api-key` per
Exa docs).

#### Auth storage: Redis

Source: `spec.authServerConfig.storage.redis` in
`deploy/charts/operator-crds/files/crds/toolhive.stacklok.dev_virtualmcpservers.yaml`
and `docs/arch/11-auth-server-storage.md` (v0.81.0).

- Modes: standalone (`addr`), cluster (`clusterMode: true`, needs `addr`) or
  Sentinel (`sentinelConfig`); exactly one of `addr`/`sentinelConfig`.
  Standalone is enough for one vMCP replica.
- `aclUserConfig.passwordSecretRef` is required; `usernameSecretRef` is
  optional (the default user with `requirepass` works). `tls.caCertSecretRef`
  is optional and not needed inside the namespace. Timeouts default to 5 s dial,
  3 s read/write.
- Keys are prefixed `thv:auth:{namespace:name}:` per auth server, so one Redis
  can serve several gateways later.
- Stored: DCR clients (24 h until first use, then 30 days renewed on each token
  exchange), refresh tokens (30 days), access tokens (1 h), authorization codes,
  consent records, users and provider identities (no expiry).
- ToolHive's own guidance: without AOF "recent writes can be lost" on restart;
  use `noeviction` with headroom, since evicting tombstones weakens refresh-token
  reuse detection. With `noeviction` a full Redis makes token issuance fail
  (HTTP 500) rather than lose data. 64 MB is far more than one user needs.

Why it fixes spot restarts: Redis is preempted too, but the AOF on the PVC
survives; the pod comes back in the same zone (GKE pins the RWO volume's
zone), replays the AOF, and registrations and refresh tokens are intact. The
outage is the restart time, not a re-login in every harness.

Caveats:

- NetworkPolicies are additive, so keeping other pods in the same namespace
  away from Valkey needs a namespace of its own for the hub (decided in
  [ADR-0002](../adr/0002-mcp-hub-betrieb-systems.html)).
- Valkey compatibility with ToolHive's go-redis client and Lua scripts is
  expected (Valkey tracks Redis 7.2) but untested; fallback image `redis:7.2`
  (last BSD-licensed release). Add to the spike.
- Memorystore (standalone mode) would also work, but costs tens of dollars a
  month (not priced here) and needs private service access on the shared VPC.

### 5. Google OAuth client

In the tenant project: OAuth consent screen (External,
**Testing** mode with only the owner as test user: no verification needed, but
refresh tokens expire after 7 days in Testing mode, so either accept weekly
re-login upstream, use the **Internal** user type if the project sits under
the Workspace org, or push it to production as an unverified
app; check current Google docs before choosing), Web client with
redirect URI `https://mcp.betrieb.systems/oauth/callback`. Client ID goes into
`vmcp.yaml`, secret into Secret Manager (step 3). Console-only step; not in
Crossplane today.

### 6. Clients

Rendered from Nix in `.home` (see the migration sketch in
`central-mcp-setup.md`), one entry each:

| Harness | Entry | Sign-in |
|---|---|---|
| Claude Code (both profiles, or private only) | user-scope `hub = { type = "http"; url = "https://mcp.betrieb.systems/mcp"; }`, or `claude mcp add --web hub <url>` to make it a claude.ai connector (needs `disableClaudeAiConnectors = false`) | `/mcp` |
| Codex | `[mcp_servers.hub] url = "https://mcp.betrieb.systems/mcp"` | `codex mcp login hub` |
| Antigravity | `~/.gemini/config/mcp_config.json`: `"hub": { "serverUrl": "https://mcp.betrieb.systems/mcp" }` | automatic |

Then remove `picnic` from `.home/devenv.nix` and `exa` from both `.claude.json`
files, and revoke the old Exa key. Client-side deny rules become optional
defence in depth; the names stay `picnic_*` under the new server name
(`mcp__hub__picnic_clear_cart`).

### 7. Rollback

Each repo change is one revertable commit. Clients keep the old local entries
until step 6 is verified, so reverting gitops/betrieb.systems only removes the
hub. The CRD chart uses `crds.keep: true`; delete CRDs by hand if ToolHive is
abandoned.

## Adding an MCP server later

Every backend is one resource in the `tools` group, committed to
`betrieb.systems/k8s/app/mcp/` and reconciled by Flux. The vMCP discovers
group members on its own (`outgoingAuth.source: discovered`): in the spike,
applying a new `MCPServerEntry` raised the hub from 2 to 3 backends within
30 s **without restarting the vMCP pod**, and a new MCP session listed the
new tools. Clients need no change; the endpoint stays
`https://mcp.betrieb.systems/mcp`. Already-open sessions are notified
(`notifications/tools/list_changed`, spike round 2), so running harnesses see
the new tools without reconnecting.

Pick the kind by where the server runs:

| Server | Resource | Pods | Example |
|---|---|---|---|
| Remote, no secret | `MCPServerEntry` | 0 | Context7, DeepWiki |
| Remote, API key | `MCPServerEntry` + `headerForward.addHeadersFromSecret` | 0 | Exa |
| In-cluster HTTP server (own Deployment) | `MCPServerEntry` with `remoteUrl: http://<svc>.<ns>.svc.cluster.local:<port>/mcp` and `allowPrivateEndpoint: true` | 1 (the server) | mcp-picnic in HTTP mode |
| Container image, stdio | `MCPServer` (`transport: stdio`) | 2 (proxy + server) | terraform-mcp-server, mcp-nixos |
| Container image, own HTTP mode | `MCPServer` (`transport: streamable-http`, `mcpPort`) | 2 | most Go/Python servers |
| npm / PyPI package | build an image first (`thv build npx://pkg@ver` or a Dockerfile; `npx://`/`uvx://` do not run on Kubernetes), then `MCPServer` | 2 | mcp-picnic |

```yaml
# remote, verified in the spike
apiVersion: toolhive.stacklok.dev/v1beta1
kind: MCPServerEntry
metadata: {name: deepwiki}
spec:
  groupRef: {name: tools}
  remoteUrl: https://mcp.deepwiki.com/mcp
  transport: streamable-http
---
# container, stdio (sketch; image tag to pin)
apiVersion: toolhive.stacklok.dev/v1beta1
kind: MCPServer
metadata: {name: terraform}
spec:
  groupRef: {name: tools}
  image: hashicorp/terraform-mcp-server:<pinned tag>
  transport: stdio
  resources: {requests: {cpu: 20m, memory: 64Mi}} # proxy-runner
  podTemplateSpec:
    spec:
      containers:
        - name: mcp
          resources: {requests: {cpu: 50m, memory: 128Mi}}
```

Checklist per new server:

1. **Policy first.** The current Cedar policy permits the owner everything
   and forbids only the ten Picnic tools, so a new backend is fully usable
   the moment it joins the group. Add `forbid` rules for its dangerous tools
   in the same commit (`resource in Backend::"<name>"`, `Tool::"<tool>"`), or
   switch to an allowlist per backend if that default is too open.
1. **Names.** With `conflictResolution: priority`, tools keep their native
   names; append the server to `priorityOrder`. Clashing names resolve to the
   first backend in that list.
1. **Secrets** via Secret Manager → ExternalSecret → `secrets:` (MCPServer)
   or `valueSecretRef` (MCPServerEntry), never literal `env`.
1. **Quota.** `MCPServer` costs 2 pods and 1–3 Services; `MCPServerEntry`
   costs nothing. Set requests on both containers (cost trap, see Costs).
1. **Egress.** ToolHive does not restrict outbound traffic; add a
   NetworkPolicy if the server should reach only its API.

## Costs

Monthly, incremental. The cluster, its management fee, the shared
`platform-gateway` load balancer, the wildcard cert and the DNS zone already
exist; one more HTTPRoute on that Gateway adds no forwarding rule.

Autopilot bills general-purpose pods per second on their **requests**. Spot
rates from the [GKE pricing page][gke-price] (fetched 2026-12-19; the page's
default-region table, europe-north1 not rendered, assume +10–15 %):
**$0.0133 per vCPU-hour, $0.0014767 per GiB-hour**; spot prices can change up
to once every 30 days, always 60–91 % below regular.

| Item | Requests / size | $/month |
|---|---|---|
| picnic proxy-runner | 50m / 64Mi | 0.55 |
| picnic server | 100m / 192Mi | 1.17 |
| vMCP | 100m / 128Mi | 1.11 |
| Valkey (auth storage) | 50m / 128Mi | 0.62 |
| ToolHive operator (platform namespace) | 10m / 64Mi (chart default, seen in the spike) | 0.16 |
| **Compute subtotal** | 0.31 vCPU / 0.56 GiB | **≈ 3.61** |
| Ephemeral storage (Autopilot default 1 GiB per container) | | ≈ 0.5 |
| PVCs: picnic state + Redis data, 1 Gi each, pd-balanced | | ≈ 0.20–2.00 (if a 10 GiB minimum applies) |
| Secret Manager: 7 new secrets | $0.06 per active version beyond 6 free per billing account ([pricing][sm-price]) | ≈ 0.42 |
| Load balancer, DNS, TLS | existing | 0 |
| Artifact Registry (picnic image, ~0.1–0.2 GB; 0.5 GB free) | | ≈ 0 |
| Cloud Logging (50 GiB/month free per project) | | 0 |
| Google OAuth client | | 0 |
| **Total phase 1** | | **≈ $4.5–6.5** |

Variants:

| Change | Δ $/month |
|---|---|
| One pod per server (picnic serves HTTP itself, registered as `MCPServerEntry`; in-cluster `http://` URL support unverified) | −0.55 |
| Phase 2: terraform + nixos in the cluster | +2.4 (two-pod `MCPServer`s) / +1.2 (one pod each) |
| vMCP on regular instead of spot capacity | +2.6 |
| No Redis (`storage: memory`) | −0.7, but re-login after every vMCP restart |

Cost traps:

- **Missing requests.** Autopilot then applies its default 0.5 vCPU / 2 GiB per
  pod ([resource requests][ap-requests]): ≈ $7/month per pod on spot instead of
  ≈ $1, and four such pods fill the tenant's CPU quota. Set requests on the
  proxy (`spec.resources`), the `mcp` container (`podTemplateSpec`), vMCP,
  Valkey and the operator.
- **No bursting.** Clusters without Autopilot bursting enforce 250m / 512 MiB
  minimum per pod (≈ $3 each): phase 1 would be ≈ $15. The cluster is likely
  recent enough for bursting; not checked.

For comparison: Cloudflare portals $0 (plus the picnic pods), Obot Community
≈ $10–15 (Postgres and KMS on top), GCP Agent Gateway for GKE ≥ $18 (regional
LB, gateway fee undocumented), Apigee $1,460–3,431.

## Risks

| Risk | Impact | Mitigation |
|---|---|---|
| Spot preemption | brief outage while vMCP/Redis restart | Redis AOF on PVC keeps DCR clients and refresh tokens; persisted signing/HMAC keys keep tokens valid; vMCP on regular capacity if outages annoy (+2.6 $/month) |
| ToolHive churn | breaking CRD changes; v1alpha1 already deprecated | exact chart pins, bump deliberately, read release notes |
| Public endpoint with Picnic + Exa | account takeover = cart/order access | Cedar permit only the owner email; Google sign-in; forbids for money-moving tools; audit logs via stdout → Cloud Logging |
| Picnic from GCP IP | lockout or repeated 2FA | spike criterion 7; fallback: keep picnic local, hub serves Exa/Context7 only |
| Quota | rollouts blocked by the pod quota | phase 1 stays at 4 pods; check live usage first |
| LB timeouts | long tool calls cut at 30 s | `GCPBackendPolicy` timeout; verify in spike |

## Order of work

1. Spike (step 0). Stop here if Antigravity OAuth, Cedar claims or Picnic
   from GCP fail.
1. gitops: CRDs + operator + aggregate ClusterRole (step 1).
1. betrieb.systems: image (2), secrets (3), manifests (4), DNS; Google OAuth
   client (5) in parallel.
1. Verify the spike criteria against production.
1. `.home`: client entries (6); then remove the old local definitions.
