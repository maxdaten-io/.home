# Identity provider for betrieb.systems

Research, 2026-12-20. Vendor pricing pages and docs read that day; app
behaviour from the apps' docs or source. Nothing is
set up yet. Unverified points are marked.

**Question:** which hosted identity provider (free tier preferred) should
become central user management for betrieb.systems: the ToolHive MCP hub
([plan](toolhive-gke-plan.md)), n8n, Paperless-ngx, Mealie, and later apps,
for a handful of users (owner, family, maybe a few clients)?

**Short answer:** Zitadel Cloud (free), with Google Workspace and
Gmail added as identity providers inside it. Stytch if access by
email is enough and a free custom domain matters; Auth0 if a stable
`auth.betrieb.systems` issuer from day one matters most. n8n cannot use any
of them without an Enterprise licence.

## What the IdP has to provide

ToolHive's embedded authorization server already does MCP client
registration (DCR/CIMD) itself; it only needs an upstream OIDC provider with
an `https` issuer (CRD pattern `^https://`, see the plan's spike results).
So MCP support at the IdP is a bonus, not a requirement. What matters:

- generic OIDC provider for arbitrary self-hosted apps (not only an SDK for
  one's own frontend);
- MFA and passkeys on the free tier;
- groups or roles claims in the ID token, for app-side role mapping;
- custom domain, ideally `auth.betrieb.systems`;
- EU hosting and a way out.

## App constraints

| App | OIDC | Group/role mapping | Gotchas |
|---|---|---|---|
| ToolHive v0.81.0 | any OIDC IdP with `https` issuer | Cedar: `principal in THVGroup::"x"` or `principal.claim_groups.contains("x")`; `groupClaimName` / `roleClaimName`, defaults `groups`, `roles`, `cognito:groups` | groups/roles come from **one** token (upstream access token if it carries a list, else the id_token); don't put `groups` in `multi_valued_claims` (space-splits strings); guard claims with `has`, a type mismatch is a Cedar error and denies |
| Paperless-ngx 3.x | free, via django-allauth: `PAPERLESS_APPS=allauth.socialaccount.providers.openid_connect`, `PAPERLESS_SOCIALACCOUNT_PROVIDERS` | `PAPERLESS_SOCIAL_ACCOUNT_SYNC_GROUPS=true`, claim `groups` by default; groups must already exist in Paperless; `_SYNC_SUPERUSER_GROUP` / `_SYNC_STAFF_GROUP` grant and revoke on every login | `PAPERLESS_DISABLE_REGULAR_LOGIN` does not block `/admin/` or local credentials on the API: block `/admin/` at the proxy. Superuser sync can lock you out (`manage.py createsuperuser`) |
| Mealie | free: `OIDC_AUTH_ENABLED`, `OIDC_CONFIGURATION_URL`, `OIDC_CLIENT_ID`, `OIDC_CLIENT_SECRET` (required), `ALLOW_PASSWORD_LOGIN=false` | `OIDC_USER_GROUP` / `OIDC_ADMIN_GROUP` via `OIDC_GROUPS_CLAIM` (default `groups`), optional | needs `email_verified=true` since v3.21.0; links accounts by email; redirect URI `https://host/login`; set forwarded-allow-ips behind a proxy |
| n8n CE | **no**: OIDC is Enterprise, SAML Business+ (`N8N_SSO_OIDC_*`) | Enterprise only | its MCP endpoints (instance MCP, MCP Server Trigger) authenticate against n8n's own OAuth or API keys, never an external IdP |

Sources: [n8n SSO][n8n-sso], [n8n OIDC env][n8n-env], [n8n MCP][n8n-mcp],
Paperless `docs/configuration.md` and `docs/advanced_usage.md`,
[Mealie OIDC][mealie-oidc], ToolHive `docs/authz.md` at v0.81.0.

For n8n either keep local login (it is an admin tool), or put
**oauth2-proxy** (v7.15.6) in front in reverse-proxy mode: HTTPRoute → oauth2-proxy
Service → `--upstream=http://n8n…`, with `/webhook*` routed to n8n directly so
webhooks stay public. Set `--reverse-proxy` and `--trusted-proxy-ip` to the
load balancer ranges, or forwarded headers can be spoofed. GKE Gateway has no
forward-auth, and oauth2-proxy documents no Gateway API integration, so it is
one proxy per app (or one with path-based upstreams). IAP via
`GCPBackendPolicy` is the Google-native alternative, but with external
identities IAM cannot authorize by group (Identity Platform pricing not
checked).

## Hosted IdPs

| | Zitadel Cloud | Auth0 | WorkOS AuthKit | Stytch |
|---|---|---|---|---|
| Free tier | 100 daily active users, 1 instance, 1 admin | 25k MAU | 1M MAU | 10k MAU + AI agents, "no feature gating" (SSO, SCIM, RBAC, sessions) |
| Passkeys / MFA free | ✓ / ✓ | passkeys ✓, no TOTP | ✓ / ✓ | ✓ (part of the full feature set) |
| Login UI | hosted | hosted | hosted | **self-hosted**: a page with Stytch's `IdentityProvider` component (small web app, e.g. Cloud Run or the cluster) |
| Roles / groups in ID token | project roles claim, Zitadel-specific map format | custom claims via Actions; role management not on free | RBAC ✓ | **no**: fixed standard claims only; RBAC as custom scopes in the access token |
| Custom domain | Pro, $100/mo | free (card check) | $99/mo | supported (`https://login.yourdomain` becomes the issuer); free tier unverified, the $99 add-on is branding and email |
| Default issuer | `*.zitadel.cloud` | `*.auth0.com` | WorkOS domain | `https://…customers.stytch.com` |
| Logs on free | audit 1 day | 1 day | audit retention paid | ? |
| MCP (bonus) | DCR (v4, open mode) | DCR + CIMD | DCR + CIMD, best docs | DCR (toggle, dedupes public clients) + CIMD (beta) |
| Organisations | ✓ | ✓ | ✓ (B2B) | ✓ B2B: unlimited orgs, 5 SSO/SCIM connections free |
| EU residency | ✓ (Swiss vendor; region choice on free disputed) | EU tenant | unverified | unverified |
| Paid entry | $100/mo | $35/mo, then $240 | pay as you go | pay as you go, no cliffs |
| Way out | **open source**, self-host the same software | strong lock-in | proprietary | proprietary; Twilio since Nov 2025 |

Others, briefly: Kinde (free custom domain and MFA, but generic-OIDC and MCP
paths thin or beta, 5 roles); Logto (MFA and RBAC paid add-ons, third-party
OIDC apps paid); Clerk (built around its frontend SDK, MFA on Pro); Descope
(1 federated OIDC app on free); Cloudflare Access (no user store of its own,
opaque tokens); Entra External ID (custom domain needs Azure Front Door, no
DCR found); Ory Network ($770/yr, custom domains paid); FusionAuth (no free
hosted tier); hosted Keycloak (Cloud-IAM freemium has no backups or exports;
Phase Two trial only). Self-hosted, not researched further: Authentik,
Pocket ID (passkey-only, one container), Kanidm.

Sources: pricing pages of [Zitadel][zitadel-price], [Auth0][auth0-price],
[WorkOS][workos-price], [Stytch][stytch-price], [Kinde][kinde-price],
[Logto][logto-price], [Clerk][clerk-price], [Descope][descope-price],
[Ory][ory-price], [Cloud-IAM][cloudiam-price]; [Zitadel DCR][zitadel-dcr],
[Auth0 CIMD][auth0-cimd], [WorkOS MCP][workos-mcp],
[Stytch client types][stytch-clients], [Stytch custom domains][stytch-domain],
[Stytch ID token][stytch-idtoken], [Stytch IdentityProvider UI][stytch-idp-ui],
[Arcade on Stytch claims][arcade-stytch], [Cloudflare managed OAuth][cf-oauth].

## Google Workspace alone

Already owned and already ToolHive's planned upstream (`https://accounts.google.com`,
MFA and passkeys from the Google account). As central user management it
falls short: no groups claim in the ID token (Directory API with domain-wide
delegation or SAML attributes instead; from secondary sources, Google's
claim list not checked), no login for people without a Google account, any
Google account can sign in to an External client (per-app allowlists), no
custom issuer, one OAuth client per app in the console. Family could become
free Cloud Identity users in the Workspace org (50 by default), i.e. managed
accounts. Best used as an identity provider *inside* the chosen IdP.

## Recommendation

1. **Zitadel Cloud (free).** A real central IdP: organisations for family
   and clients, project roles, free MFA and passkeys, hosted login, EU, and
   the same open-source software as the exit. Add Google Workspace and Gmail
   as identity providers (3 allowed on free).
   - The catch is the domain: free instances live on `*.zitadel.cloud`, a
     custom domain is $100/mo. Passkeys bind to the domain, so moving later
     means re-registering them (logging in via Google avoids that), and the
     issuer changes: ToolHive treats a new issuer as new users, the apps need
     reconfiguring.
   - The roles claim is a map (`urn:zitadel:iam:org:project:roles`), not a
     list. A Zitadel Action should flatten it into a `groups` array for
     ToolHive, Paperless and Mealie (unverified end to end).
1. **Stytch (free)** if access control by email is enough or roles live in
   each app: most generous free tier, organisations with SSO connections,
   strong MCP support, custom domain likely free. Costs: you run the login
   page, and no groups for Paperless or Mealie mapping.
1. **Auth0 (free)** if a stable `auth.betrieb.systems` issuer and hosted UI
   from day one matter most: free custom domain, roles via Actions; no TOTP,
   lock-in, steep paid steps.

## Who issues MCP tokens

Two ways to connect the IdP to the MCP hub:

- **IdP as upstream of ToolHive's embedded authorization server (current
  plan).** Harnesses register at and get tokens from ToolHive
  (`iss=https://mcp.betrieb.systems`, 1 h access, 30 d refresh in Redis); the
  IdP only authenticates the person at login. Open DCR stays at the hub (capped,
  unused clients expire after 24 h, tokens only reach the hub, Cedar applies).
  The IdP sees one confidential client: ToolHive. Cost: two issuers, so
  revocation and session policy are split: in the spike, refresh at the hub kept working with the IdP down, so a user disabled at the IdP keeps hub access until the refresh token expires (30 d) unless revoked at the hub.
- **IdP as the only issuer** behind a validating gateway
  ([agentgateway](central-mcp-setup.md#agentgateway-open-source-linux-foundation),
  or ToolHive without `authServerConfig`). One issuer, one revocation point,
  IdP roles directly in the token. The catch is registration: MCP clients use
  Dynamic Client Registration, an unauthenticated `POST /register` that
  anyone can call. Open DCR on the central IdP lets anyone create client
  records there, and a consent-phishing link (attacker-registered client
  named like a harness, redirect to the attacker) yields a token from the
  issuer every app trusts, possibly in one click if the IdP session is live.
  agentgateway's `clientId` mode avoids this by answering registration with
  one pre-registered client; CIMD (client id = URL of the client's published
  metadata, allow-listable by domain) would too, but Zitadel has CIMD only on
  its roadmap.

**Update 2026-12-20 (MCP spec 2026-07-28):** DCR is deprecated in favour of
CIMD, and the `resource` parameter (RFC 8707) is mandatory. Verified in
Zitadel v4.22.1 source: DCR is GA (v4.17.0, open mode opt-in), CIMD exists
only as open PRs (#12316, #12860), `resource` is silently ignored on
authorize/token and rejected on token exchange (#12710 open), no RFC 9207
`iss`, no RFC 8414 endpoint (OIDC discovery only). The roadmap's
"AI-native identity" item targets the next platform generation (production
2027). So MCP clients should not talk to Zitadel directly: keep ToolHive's
authorization server in front (it advertises CIMD) and use Zitadel only as
upstream login. See [agent-platform.md](agent-platform.md#agentic-identity).

Default: keep ToolHive's authorization server with the IdP upstream; revisit
the single-issuer variant when the IdP supports CIMD or if agentgateway's
`clientId` mode is spiked.

## Rollout sketch (Zitadel)

1. Instance and project `betrieb.systems`; roles `owner`, `family`,
   `client`; Google Workspace and Gmail as identity providers; an Action that
   adds a flat `groups` claim.
1. **ToolHive:** switch `upstreamProviders` from Google to Zitadel; Cedar
   from the email check to `principal.claim_groups.contains("owner")` (with a
   `has` guard). Add this to the ToolHive spike first, with the mock IdP
   replaced by a Zitadel dev instance.
1. **Mealie** (OIDC, `OIDC_ADMIN_GROUP=owner`), then **Paperless** (group
   sync; create the groups first; block `/admin/`).
1. **n8n:** keep local login, or oauth2-proxy with `/webhook*` bypassed.

None of this adds pods except an optional oauth2-proxy (or, with Stytch, the
login page).

## Open points

- Zitadel: data region choice on free (pricing page vs a help article).
- Stytch: custom domain on free; data residency; whether ToolHive can use
  custom scopes from the access token for Cedar.
- Auth0: full DCR and dynamic CIMD on free.
- Google: exact OIDC claim list.
- n8n: version in use vs current docs (SSO licensing read from current docs).

[arcade-stytch]: https://docs.arcade.dev/en/operate/identity/user-sources/stytch
[auth0-cimd]: https://auth0.com/docs/get-started/auth0-overview/create-applications/cimd-overview
[auth0-price]: https://auth0.com/pricing
[cf-oauth]: https://developers.cloudflare.com/cloudflare-one/access-controls/applications/http-apps/managed-oauth/
[clerk-price]: https://clerk.com/pricing
[cloudiam-price]: https://www.cloud-iam.com/pricing
[descope-price]: https://www.descope.com/pricing
[kinde-price]: https://kinde.com/pricing/
[logto-price]: https://logto.io/pricing
[mealie-oidc]: https://mealie.io/documentation/getting-started/authentication/oidc-v2/
[n8n-env]: https://docs.n8n.io/hosting/configuration/environment-variables/sso/
[n8n-mcp]: https://docs.n8n.io/connect/connect-to-n8n-mcp-server
[n8n-sso]: https://docs.n8n.io/deploy/host-n8n/configure-n8n/security/configure-sso
[ory-price]: https://www.ory.com/pricing
[stytch-clients]: https://stytch.com/docs/connected-apps/oauth-learn-more/client-types
[stytch-domain]: https://stytch.com/docs/connected-apps/resources/custom-domains
[stytch-idp-ui]: https://stytch.com/docs/api-reference/consumer/frontend-sdks/vanilla-js/prebuilt-ui/identity-provider/configuration
[stytch-idtoken]: https://stytch.com/docs/api-reference/consumer/api/connected-apps/tokens/connected-app-id-token-object
[stytch-price]: https://stytch.com/pricing
[workos-mcp]: https://workos.com/docs/authkit/mcp
[workos-price]: https://workos.com/pricing
[zitadel-dcr]: https://zitadel.com/docs/guides/integrate/dynamic-client-registration
[zitadel-price]: https://zitadel.com/pricing
