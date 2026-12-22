# Central MCP server setup

Research, 2026-12-19. Claude Code 2.1.353, devenv 2.4.0, Home Manager master
`3c830b3` (our lock `6249d088` is one commit behind), nixpkgs
`27.05.20261216.23bf328`, mcp-servers-nix `7760cae`.

**Question:** how to define MCP servers once and have them in every project,
for both Claude accounts (and ideally Codex), instead of per-repo `.mcp.json`.
**Concrete pain:** Picnic exists only in `.home`'s `.mcp.json`, so a session in
`betrieb.systems` cannot use it.

## Current state

| Server | Where defined | Accounts | Notes |
|---|---|---|---|
| `devenv` | each repo's `devenv.nix` → `claude.code.mcpServers` → `.mcp.json` (store symlink) | both | must run per project (`DEVENV_ROOT`) |
| `picnic` | `.home/devenv.nix` → `.mcp.json`; launcher `scripts/picnic-mcp` reads Keychain | both, but only in `.home` | 10 tool denies live in `.home/.claude/settings.json` (devenv `permissions.rules`) |
| `terraform-mcp-server` | user scope, hand-added to **both** `.claude.json` files; binary from `modules/home/base.nix` | both | not declarative |
| `nixos` | user scope, both files; `nix run github:utensils/mcp-nixos` | both | unpinned flake ref |
| `exa` | user scope, both files; `nix-shell -p nodejs_latest --run "npx -y exa-mcp-server"` | both | `EXA_API_KEY` sat in plaintext in both `.claude.json` files (since revoked) |
| `context7` | plugin `context7@claude-plugins-official` (http) | both, enabled by hand | not in `claudeSettings.enabledPlugins` |
| `n8n` | `betrieb.systems/.mcp.json` (http) | — | project-specific, stays |
| Codex | `~/.codex/config.toml` (mode 600, written by the ChatGPT/Codex app; holds app-managed `node_repl`, `computer-use`) | — | none of ours |

Two gotchas found on the way:

- **`.claude.json` location follows `CLAUDE_CONFIG_DIR`.** Unset → `~/.claude.json`;
  set → `$CLAUDE_CONFIG_DIR/.claude.json` ([mcp-quickstart, "Find your
  configuration on disk"][cc-quick]). So the private account's user-scope
  servers live in `~/.claude.json`, but the documented override
  `env CLAUDE_CONFIG_DIR=$HOME/.claude claude` (global CLAUDE.md) reads
  `~/.claude/.claude.json`, which exists and has **no** `mcpServers`. Anything
  that writes user scope for the private account must pick one of the two and
  the CLAUDE.md hint should say so.
- `settings.json` cannot hold `mcpServers` at all ([settings reference][cc-settings]).
  User-scope servers only live in `.claude.json`, which is Claude's mutable state
  file (trust, history, OAuth state), not a config file.

## Options

### 1. Claude Code user scope (`~/.claude.json`), managed from Nix

How: `claude mcp add[-json] -s user <name> …` writes top-level `mcpServers` in
`.claude.json` ([mcp, installation scopes][cc-mcp]). Precedence on a name clash:
local > project > user > plugin > connectors; the whole entry wins, no field
merge. `claude mcp add-json [-s local|user|project] <name> <json|->` and
`claude mcp remove [-s scope] <name>` (confirmed via `--help`).

Declarative: Home Manager upstream never touches `.claude.json` (HM
`modules/programs/claude-code/options.nix` L45). Our
`modules/home/claude-code-settings.nix` already has `claude.profiles` with a
`configDir` per account and an activation script; a `mcpServers` option per
profile fits that shape. Two ways to write it:

- jq deep-merge into `.claude.json` (same as `claudeSettings`). Risk: Claude
  rewrites that file constantly; a running session could race the merge.
  Untested.
- **Preferred:** activation runs `claude mcp add-json -s user` (and `remove`)
  with `CLAUDE_CONFIG_DIR` set per profile, only when `jq` shows the stored
  entry differs. Uses Claude's own writer and locking; the existing
  `claudePlugins` activation already shells out to `claude` the same way.

| Criterion | |
|---|---|
| Per-project opt-out | `/mcp` → disable writes `projects[path].disabledMcpServers` (not declarative). Declarative: `permissions.deny: ["mcp__picnic"]` in a project's `.claude/settings.json` hides all its tools ([permissions, MCP][cc-perm]); the process likely still starts (unverified). `enabledMcpjsonServers`/`disabledMcpjsonServers` only cover `.mcp.json` servers. |
| Per-project opt-in | No. User scope is on everywhere (trusted folders only: untrusted folders don't start user stdio servers, per `claude mcp get --help`). |
| Secrets | Keychain launcher scripts as `command`, exactly like `scripts/picnic-mcp`. Nothing secret in Nix or `.claude.json`. |
| Permissions | Native names `mcp__picnic__picnic_clear_cart` unchanged. Deny rules go in each profile's `settings.json` (lists merge across scopes, so a user deny applies in every project). |
| Both accounts | Yes, per profile: picnic in `private` only, terraform/nixos/exa in both. |
| Codex | Not by itself, but the same Nix attrset can be rendered to `[mcp_servers.*]` (see 2). |
| Pinning | As good as the `command`: Nix store paths for packaged servers. |
| Maintenance | Small: ~40 lines in the profiles module. |

### 2. Home Manager `programs.claude-code` / `programs.mcp` / `programs.codex`

From HM master `3c830b3`:

- `programs.mcp.servers` (freeform submodule: `command`, `args`, `env`
  (str or `{ file = …; }`), `url`, `headers`, `enabled`) writes
  `$XDG_CONFIG_HOME/mcp/mcp.json`. Consumers via `enableMcpIntegration`:
  claude-code, codex, opencode, vscode, zed-editor, crush, github-copilot-cli,
  warp-terminal, antigravity-cli (`modules/programs/mcp.nix`).
- `programs.claude-code.mcpServers` / `enableMcpIntegration` do **not** write
  `.claude.json`. HM builds a synthetic plugin named `hm` and links it at
  `${configDir}/skills/claude-code-home-manager` (Claude ≥ 2.1.157) or wraps
  `--plugin-dir` for older versions. Tools become
  `mcp__plugin_hm_<server>__<tool>`.
- One `configDir` per module instance; a non-default one exports
  `CLAUDE_CONFIG_DIR` in `home.sessionVariables`, which fights our wrapper's
  account switch. `settings.json` is a read-only store file unless
  `mutableSettings = true`. That is why we wrote `claude-code-settings.nix` in
  the first place.
- `programs.codex.enableMcpIntegration` merges into `settings.mcp_servers`.
  Default `config.toml` is a store symlink, which would collide with the
  app-written file; `mutableSettings = true` jq-merges instead and keeps the
  app's keys (`modules/programs/codex/default.nix` L187–199).
- Secrets: `env.X.file` reads a file at launch. Options warn about values in
  the store; there is no command/Keychain source, so you'd still use the
  launcher script as `command`.

Verdict: don't adopt `programs.claude-code` (single account, collides with
the profiles module, renames tools). **`programs.codex` with
`mutableSettings = true` is the cheapest Codex path**, fed from the same
attrset (unverified against the live app-managed file; test with
`backupFileExtension` set).

### 3. Own Claude Code plugin bundling MCP servers

How: a plugin with `.mcp.json` (or `mcpServers` in `plugin.json`) in
`maxdaten-io/claude-plugins`; enabling the plugin starts its servers
([plugins reference, mcpServers][cc-plugref]). `${CLAUDE_PLUGIN_ROOT}`,
`${CLAUDE_PLUGIN_DATA}` (survives updates; good home for Picnic's
session/device files) and `${VAR:-default}` expand in `command`/`args`/`env`.
`userConfig` with `sensitive: true` stores values **in the macOS Keychain**,
referenced as `${user_config.KEY}`; `claude plugin install --config k=v` sets
them non-interactively ([settings, pluginConfigs][cc-settings]).

| Criterion | |
|---|---|
| Per-project opt-in/out | **Best of all options.** `enabledPlugins` merges user < project < local, so a plugin off at user level can be switched on in a project's `.claude/settings.json` or `settings.local.json`, and vice versa ([plugins, loading][cc-loading]). |
| Secrets | Keychain natively via `userConfig`, or keep the launcher script. |
| Permissions | Tools become `mcp__plugin_<plugin>_<server>__<tool>`; the ten Picnic denies must be rewritten (glob `mcp__plugin_personal_picnic__picnic_clear_cart`, etc.). |
| Both accounts | Install per `CLAUDE_CONFIG_DIR`; the `claudePlugins` activation already installs enabled plugins per profile. |
| Codex | No. Codex has its own plugin system; not evaluated. |
| Pinning | Plugin repo is pinned by marketplace commit; the server inside is whatever the script runs (`npx -y pkg@version` today). |
| Maintenance | Medium: a plugin, a marketplace release per change, plus the Nix side for binaries. `maxdaten-io/claude-plugins` is public, so the server set is public (fine: no secrets). |

### 4. Nix packaging (natsukium/mcp-servers-nix, nixpkgs)

nixpkgs has `terraform-mcp-server` 1.4.1, `context7-mcp` 4.9.4, `mcp-nixos`
3.0.2, `github-mcp-server` 1.14.0, `mcp-proxy` 0.13.0; **no** exa and **no**
picnic package (only the `python-picnic-api2` library).
mcp-servers-nix ([repo][msn]) adds `lib.mkConfig`, `flakeModule`,
`homeManagerModules.default` (→ `programs.mcp.servers`) and
`devenvModules.default` (→ `claude.code.mcpServers`), flavors `claude`,
`claude-code`, `vscode`, `codex`, `opencode`, `zed`, and secret handling via
`envFile` or `passwordCommand` (`{ VAR = [ cmd args ]; }`, wrapped at launch;
`security find-generic-password …` should work there, undocumented). It packages
context7 4.9.15, terraform and nixos (from nixpkgs); not exa or picnic.

This is a **packaging layer, not a distribution answer**: it still needs one of
options 1–3/6 to get the servers into Claude. Worth it for pinning; pulling in
the flake for three servers that nixpkgs already has is not. Use nixpkgs
attrs directly; package `mcp-picnic` and `exa-mcp-server` with
`buildNpmPackage` locally (or keep `npx -y name@version` in the launcher; the
version is pinned already, the dependency tree isn't).

### 5. MCP gateways / aggregators

| Tool | State (2026-12) | Fit |
|---|---|---|
| 1MCP (`1mcp-app/agent`) | v0.41.0, active, Apache-2.0 | only real candidate: tags/presets, `disabledTools`, `.1mcprc`, project templates (`{{project.path}}`). Needs `1mcp serve` daemon; telemetry on by default; not in nixpkgs. Tools renamed `<server>_1mcp_<tool>`. |
| MetaMCP | archived | no |
| Docker MCP Gateway | repo archived 2026-11, still in Docker Desktop | containers + Docker secret store; Keychain launcher and `devenv mcp` don't fit |
| sparfenyuk/mcp-proxy, supergateway, TBXark/mcp-proxy | active | transport bridges, one route per server: no aggregation gain |
| IBM ContextForge, microsoft/mcp-gateway, MCPJungle | active | team/k8s scale; MCPJungle's `server__tool` naming is risky for permission parsing |

Sources: project READMEs on GitHub (`1mcp-app/agent`, `metatool-ai/metamcp`,
`docker/mcp-gateway`, `sparfenyuk/mcp-proxy`, `TBXark/mcp-proxy`,
`supercorp-ai/supergateway`, `IBM/mcp-context-forge`, `mcpjungle/MCPJungle`).

Why not: a launchd daemon, an extra hop, one collapsed `mcp__1mcp__…` prefix
(every deny rewritten), and a single endpoint shared by both accounts would
leak private Picnic into the work account unless filtered per client. The
problem gateways solve, too many tools in context, is already solved: Claude
Code defers MCP tools behind tool search by default ([mcp, tool search][cc-mcp]),
and Codex filters per server with `enabled_tools`/`disabled_tools`
([Codex MCP][codex-mcp]). Revisit only if the server count grows past ~10 or
more clients (Zed, opencode) join.

### 6. devenv `claude.code` with a shared import

`claude.code.mcpServers` (stdio|http, `command`, `args`, `env`, `url`,
`headers`) and `permissions.rules.<Tool>.{allow,ask,deny}` render
`.mcp.json` and `.claude/settings.json` as store symlinks
(`src/modules/integrations/claude.nix`, `files.nix` @ v2.4.0). A shared module
can be pulled into every repo with `devenv.yaml` `inputs.<x>` + `imports:`
(devenv 1.9 blog); a leading `/` in `imports` means the git root, so cross-repo
sharing needs an input. mcp-servers-nix's `devenvModules.default` plugs into
the same option. devenv 2.4.0 has an `opencode.mcp` integration but **no Codex
integration**.

Per-project opt-in is natural (import or don't), tool names stay native,
denies come along. But it only works in devenv repos, needs an input + lock
bump in every repo for each change, project-scope servers need approval per
folder, and it writes the private Picnic server into repos that may be shared.
Good for project-bound servers (`devenv`, `n8n`); wrong layer for personal ones.

## Comparison

| | 1 User scope via profiles | 2 HM `programs.*` | 3 Own plugin | 4 Nix packaging | 5 Gateway (1MCP) | 6 devenv import |
|---|---|---|---|---|---|---|
| Defined once | ✓ (Nix) | ✓ | ✓ (plugin repo) | n/a (packaging) | ✓ (gateway config) | ✓ (shared module) |
| Per-project opt-in | ✗ (always on) | ✗ | **✓ `enabledPlugins`** | n/a | ✓ presets/`.1mcprc` | ✓ import |
| Per-project opt-out | `/mcp` or project deny rule | same | ✓ `enabledPlugins: false` | n/a | ✓ | ✓ |
| Keychain secrets | launcher script | launcher script | **native `userConfig` sensitive** or launcher | `passwordCommand` | launcher script | launcher script |
| Tool names / denies | **native, unchanged** | `mcp__plugin_hm_*` | `mcp__plugin_<p>_*` | n/a | `mcp__1mcp__<s>_1mcp_*` | native |
| Both accounts | ✓ per profile | ✗ (one configDir) | ✓ (install per profile) | n/a | shared endpoint, needs filter | ✓ (project-bound) |
| Codex | via same attrset → 2 | ✓ `programs.codex` | ✗ | ✓ `codex` flavor | ✓ (HTTP) | ✗ |
| Pinning | Nix store paths | Nix | marketplace commit + script | **✓** | daemon + npm | lock per repo |
| Non-devenv repos | ✓ | ✓ | ✓ | n/a | ✓ | ✗ |
| Maintenance | low | low, but fights profiles | medium | low–medium | high (daemon) | high (N repos) |

## Recommendation

**Personal servers go into user scope, written from Nix by the existing
`claude.profiles` module. Project-bound servers stay in each repo's devenv. Codex
gets the same attrset through `programs.codex` (mutable). No gateway, no HM
`programs.claude-code`.**

Reasons: it fixes the Picnic pain with the least moving parts, keeps native
tool names (the ten Picnic denies move, not change), works in non-devenv repos,
handles the two accounts with the profile split we already have, and removes
the plaintext `EXA_API_KEY`. What it gives up is declarative per-project
*opt-in*; for Picnic that's acceptable (tools are deferred, the denies keep it
safe, and a project can opt out with a deny rule). If per-project opt-in turns
out to matter, move only Picnic into a plugin (option 3) later; the launcher
script carries over unchanged.

### Migration sketch

1. **Profile option.** In `modules/home/claude-code-settings.nix`, add
   `mcpServers` (attrsOf json) and `mcpDeny` (listOf str) to the `profile`
   submodule, plus `claudeJson` (path of `.claude.json`: `.claude.json` for
   private, `.claude-frontrow/.claude.json` for frontrow). Append `mcpDeny` to
   `permissions.deny` in `patchFor` (the list is replaced wholesale, so it must
   be in the same array as the tool denies).

1. **Activation `claudeMcp`** (after `claudeSettings`): per profile and server,
   compare `jq -c '.mcpServers[$n]'` in the profile's `.claude.json` with the
   Nix JSON; on difference run
   `CLAUDE_CONFIG_DIR=… claude mcp remove -s user <n>; claude mcp add-json -s user <n> -`.
   For `private`, leave `CLAUDE_CONFIG_DIR` unset so it targets `~/.claude.json`.
   Servers dropped from Nix are not removed (same rule as settings keys), unless
   we track a managed-name list in a state file.

1. **Servers** (`modules/home/claude-code.nix`):

   ```nix
   mcpCommon = {
     terraform = { type = "stdio"; command = lib.getExe pkgs.terraform-mcp-server; };
     nixos     = { type = "stdio"; command = lib.getExe pkgs.mcp-nixos; };
     exa       = { type = "stdio"; command = "${exa-mcp}/bin/exa-mcp"; };   # Keychain launcher
   };
   claude.profiles.private.mcpServers = mcpCommon // {
     picnic = { type = "stdio"; command = "${picnic-mcp}/bin/picnic-mcp"; };
   };
   claude.profiles.private.mcpDeny = map (t: "mcp__picnic__picnic_${t}") [ "clear_cart" … ];
   claude.profiles.frontrow.mcpServers = mcpCommon;
   ```

   `picnic-mcp` becomes a `writeShellApplication` from `scripts/picnic-mcp`
   (later: `buildNpmPackage` for `mcp-picnic@1.16.3` instead of `npx -y`).
   `exa-mcp` is the same pattern with Keychain item `mcp-exa` →
   `EXA_API_KEY`; then rotate the Exa key, since it has sat in plaintext.
   Rename `terraform-mcp-server` → `terraform` only if no allow rules reference
   the old name (it changes tool names); otherwise keep the name.

1. **Remove duplicates.** Delete `picnic` and its `permissions.rules` from
   `.home/devenv.nix` (project scope would shadow user scope by precedence).
   Keep `devenv` there and in every repo: it must run per project.
   Hand-added user entries in both `.claude.json` files get replaced by step 2.

1. **context7:** add `enabledPlugins."context7@claude-plugins-official" = true;`
   to `claudeSettings` so both profiles get it declaratively (the
   `claudePlugins` activation installs it). Stays a plugin: it's http, no
   secrets, nothing to package.

1. **terraform in betrieb.systems:** covered by user scope; nothing per repo.
   `n8n` stays in that repo's `.mcp.json`.

1. **Codex (separate step):** `programs.codex = { enable = true; mutableSettings = true; settings.mcp_servers = mcpCommon // { picnic = …; }; }`
   with `picnic.disabled_tools = [ "picnic_clear_cart" … ]` (Codex's native
   per-tool deny). Check first that HM's `programs.codex` doesn't also install
   a `codex` package that clashes with the app's, and keep a backup of
   `~/.codex/config.toml`.

1. **Docs:** fix the global CLAUDE.md hint: forcing the private account with
   `CLAUDE_CONFIG_DIR=$HOME/.claude` uses a different `.claude.json`, so the
   user-scope MCP servers and trust state differ. Either unset it, or have
   activation write both files.

1. **Verify:** `darwinConfigurations…drvPath` eval, `just switch`, then in
   `betrieb.systems`: `claude mcp list` shows `picnic` (user),
   `claude mcp get picnic` connects, a denied tool is refused; in a frontrow
   repo `picnic` is absent.

### Open points (not verified)

- Whether a project-level `deny: ["mcp__picnic"]` stops the server process or
  only hides its tools.
- Whether a `deniedMcpServers` entry in a *project* settings file blocks a user
  server (docs only state it for managed/user files).
- `${VAR}` expansion in user-scope entries is implied, not stated.
- HM `programs.codex` mutable merge against the app-managed `config.toml`.

## Addendum: hosted gateway for harness switching

Follow-up question: a simple setup that lets me switch between Antigravity,
Claude Code and Codex, and that feels like claude.ai connectors inside Claude
Code. Researched 2026-12-19 from vendor docs; no vendor was tested hands-on.

### What every harness can consume

| Harness | Remote entry | Auth | Tool filter | Connector concept |
|---|---|---|---|---|
| Claude Code | `type: "http"` in `.claude.json` / `.mcp.json` | OAuth (DCR/CIMD, RFC 9728 + 8414 discovery) via `/mcp` or `claude mcp login`; `headers` with `${VAR}`; `headersHelper` (command printing a JSON header object, re-run per connection) | permission rules, `/mcp` per project | **claude.ai connectors, custom URLs included, load automatically** for a claude.ai subscription login, named `claude.ai <Name>`; `claude mcp add --web <name> <https-url>` creates one (2.1.330+). Off when `disableClaudeAiConnectors = true` (our private profile today). |
| Codex | `[mcp_servers.x] url = …` (Streamable HTTP) | `codex mcp login x` (OAuth, `--oauth-client-registration auto\|cimd\|dcr`), `bearer_token_env_var`, `env_http_headers`, `http_headers_helper` | `enabled_tools` / `disabled_tools`, per-tool `approval_mode` | ChatGPT connectors as "apps" (`/apps`); whether a custom ChatGPT connector reaches the CLI is unverified |
| Antigravity | `serverUrl` in `~/.gemini/config/mcp_config.json` or `<ws>/.agents/mcp_config.json`; **no SSE** | OAuth 2.0 + PKCE via DCR/CIMD, redirect `https://antigravity.google/oauth-callback`; static `headers` (no env expansion documented) | `enabledTools` / `disabledTools` | MCP Store + plugins; no account-level connector sync |

Sources: [Claude Code MCP][cc-mcp], [Codex MCP][codex-mcp] (now served from
learn.chatgpt.com), [Antigravity MCP][agy-mcp].

There is no shared config file (Claude JSON with `type`, Antigravity JSON with
`serverUrl`, Codex TOML). The common standard is **OAuth discovery + DCR/CIMD
over Streamable HTTP**. So a gateway works in all three without hacks if it:

1. speaks Streamable HTTP;
1. does OAuth 2.1 + PKCE with DCR or CIMD and RFC 9728/8414 metadata, accepting
   loopback redirects (Claude, Codex) and Antigravity's hosted callback;
1. is publicly reachable over https, since claude.ai connectors connect from
   Anthropic's servers.

Static bearer tokens work as a fallback (Keychain-backed via `headersHelper` /
`http_headers_helper`), except in Antigravity, where the token would sit in
plaintext JSON.

### Hosted gateways (state 2026-12)

| | Cloudflare MCP Server Portals | Glama Gateway | Arcade MCP Gateways |
|---|---|---|---|
| Model | one URL per portal, tools namespaced | one workspace URL, `connector__tool` (code mode default, `?mode=direct`) | one URL per gateway |
| Own servers | remote HTTP; private ones via Cloudflare Tunnel | any remote URL; stdio hosting from a public repo (paid) | remote Streamable HTTP only |
| Client auth | Access-managed OAuth, or service tokens | per-client bearer tokens; OAuth for claude.ai | OAuth (CIMD/DCR) or project-wide API key |
| Governance | tool curation per portal, Access policies + logs | per-tool on/off, full-payload logs 90 days, tool-change alerts | tool allowlist per gateway |
| Price | free ≤ 50 users; logs 24 h on Free | not published | free 2,000 calls/mo; Team $25 + $0.01/call |
| Catch | domain must be on Cloudflare; needs an IdP | stores full payloads (orders, address) | static upstream headers unverified |

Sources: [Cloudflare MCP portals][cf-portals], [Cloudflare plans][cf-plans],
[Glama gateway][glama], [Arcade MCP gateways][arcade], [Arcade pricing][arcade-price].

Dropped (as reported by the vendors' own pages, not re-checked):
Smithery shut its proxy/Connect down 2026-10-31 ([smithery.ai/future][smithery]);
Klavis pivoted away; Pipedream is restoring service after a December 2026
breach; mcp.run (Turbo MCP), ToolHive and Lunar MCPX are self-hosted only
(the first two are covered below);
Docker's hosted part is invite-only; Obot Cloud works but costs $199/mo (Obot
Community, MIT, is a self-host option); Zapier, Composio, Merge are SaaS-app
catalogs, not gateways for own servers; MintMCP, Runlayer, Natoma, Kong, Azure
APIM are enterprise/quote-only. Younger cheap options: mcpi.app (€9/mo),
Runelay Cloud ($5–10/mo).

**No hosted service runs `mcp-picnic` with its 2FA session file at a sane
price** (Glama marks it "cannot be deployed"). But mcp-picnic already supports
HTTP transport and Docker with `PICNIC_SESSION_FILE` on a volume
([repo][picnic]); terraform-mcp-server (`TRANSPORT_MODE=streamable-http`,
[docs][tf-mcp]) and mcp-nixos (`MCP_NIXOS_TRANSPORT=http`, [docs][nixos-mcp])
have HTTP modes too. Exa offers a hosted server at `https://mcp.exa.ai/mcp`
with OAuth ([docs][exa-mcp]).

### Self-hosted gateways on GKE

| | ToolHive (Stacklok) | Obot Community | Turbo MCP (was mcp.run) |
|---|---|---|---|
| Model | `VirtualMCPServer` (vMCP) aggregates an `MCPGroup` behind one URL; name clashes by `prefix` (default), `priority` or `manual`; per-server URLs also possible | vMCPs combine catalog servers behind one URL; clashes resolved by manual prefix/rename | single-container gateway with a "Trusted Server Registry"; naming undocumented |
| Own/stdio servers | `MCPServer` runs any container as a pod (npm or Go); `MCPRemoteProxy` / `MCPServerEntry` front remote ones (Exa, Context7) | hosts npx, uvx and container servers as k8s workloads; remote servers too | undocumented; old Wasm servlets repo archived |
| Client OAuth (DCR/CIMD, RFC 9728/8414) | **yes**, embedded authorization server (`authServerConfig`: DCR, CIMD, PKCE, RFC 8414), needs an upstream IdP (Google OIDC) | **yes, built in**: well-known metadata, `POST /oauth/register`, CIMD, loopback handling; Google/GitHub login free | claimed ("Automatic OAuth DCR"), no docs |
| Governance | Cedar policies on `call_tool` with JWT claims (`claim_*`); `MCPToolConfig` filters/overrides tools; audit middleware + OTel | tool subsets per user or IdP group (grants are additive); request/response filters; audit logs exportable | marketing claims only (RBAC, kill-switch, auditing) |
| Per-client (not per-user) policy | plausible via `client_id` claim in Cedar, unverified | per user/group only | unknown |
| Secrets | k8s Secrets (fits ExternalSecrets) | credentials + k8s secret bindings; needs an encryption provider (GCP KMS) | undocumented |
| k8s fit | Helm operator `oci://ghcr.io/stacklok/toolhive/toolhive-operator` + CRD chart (~14 CRDs); Flux-friendly | Helm chart (charts.obot.ai); **needs PostgreSQL 17+** and KMS; full platform (UI, LLM gateway) | "single container"; no published chart |
| Client setup helper | `thv client register` knows `claude-code`, `codex`, `antigravity` (27 clients) | Obot CLI; README names Claude Code and Codex | n/a |
| Upkeep for one person | medium; fast release cadence (v0.79.1 → v0.81.0 in 6 days), `v1alpha1` APIs already deprecating | medium–high (Postgres, KMS, platform) | unknown, sales-only |
| License / release | Apache-2.0, v0.81.0 (2026-12-17), ~2.4k stars; nixpkgs `toolhive` 0.56.0 (stale) | MIT (Community: 100 users/devices), v0.30.0 (2026-12-18), ~1.3k stars | no license, pricing or public repo |

Unverified for both ToolHive and Obot: that Antigravity's https callback is
accepted, and a persistent volume for Picnic's session file (ToolHive
`MCPServer` pod template not checked; Obot-hosted npx servers unknown).

Sources: [ToolHive repo][toolhive] (README, `pkg/authserver/README.md`,
`docs/authz.md`, `docs/arch/10-virtual-mcp-architecture.md`,
`docs/cli/thv_client_register.md`, CRDs under
`deploy/charts/operator-crds/`), [Obot repo][obot]
(`pkg/api/handlers/wellknown/handler.go`,
`pkg/api/handlers/mcpgateway/oauth/`), [Obot docs][obot-docs],
[turbomcp.ai][turbomcp] (`https://mcp.run` 301-redirects there),
[mcp.run-servlets (archived)][mcprun-servlets].

**Verdict:** ToolHive is the fit for this cluster: everything is a CRD (Flux,
Kustomize, ExternalSecrets), it satisfies the OAuth requirement with its
embedded auth server and Google as IdP, and Cedar can drop the Picnic tools
for everyone. Cost is API churn. Obot is the most complete out of the box but
a whole platform for one person. Turbo MCP is out: closed and sales-only.

### Google Cloud

| Offering | Fronts own MCP servers? | DCR/CIMD for clients | Governance | Cost for one user | Status |
|---|---|---|---|---|---|
| Google-managed remote MCP servers + Agent Registry | no, Google APIs only | no (ADC or pre-registered client) | IAM `roles/mcp.toolUser`, Model Armor | API usage | GA 2026-05 / 2026-06 |
| Apigee MCP (Discovery proxy, API hub) | yes, own MCP server as backend target | no, pre-registered developer apps/keys | per-tool allowlists via API products, filtered `tools/list`, per-tool quota | **$1,460–3,431/mo** (Intermediate / Comprehensive environment) | GA |
| Agent Gateway (managed, Agent Runtime / Gemini Enterprise) | only for agents on Google's platform | no (agent identity: SPIFFE, mTLS, DPoP) | IAM policies, MCP tool-name policies, Model Armor, Cloud Logging | $0.085 / 15k calls | mixed GA/Preview |
| **Agent Gateway for GKE** | yes, MCP servers on your GKE cluster (`GCPAgentGateway`, `GCPAuthzPolicy`, `GCPExtensionBinding`) | **no built-in OAuth server**; "delegate authorization to a custom IDP" | `GCPAuthzPolicy` `tools/call` name allowlist (default deny), Model Armor, Logging/Trace | regional external ALB ≈ $18/mo + $0.008/GiB; gateway fee undocumented | **Preview**; GKE ≥ 1.37.2, Agent Identity + Registry required |
| Cloud Run + IAP (`--iap`, `--functional-type=mcp-server`) | yes, any Streamable HTTP container | no; pre-registered OAuth client; IAP serves no RFC 9728 metadata (per a third-party blog) | per service, not per tool | IAP free (unverified) + Cloud Run usage | `--functional-type` Preview |
| Model Armor for MCP | Google servers, or as Agent Gateway extension | n/a | content screening of `tools/call`, not an allowlist | not checked | Preview |

Google states its own MCP servers "don't support Dynamic Client Registration
or OAuth Client ID Metadata Documents" ([auth docs][gcp-mcp-auth]); no GCP
product acts as a DCR/CIMD authorization server for Claude Code, Codex or
Antigravity (Identity Platform included, unverified).

Sources: [Apigee MCP overview][apigee-mcp],
[Apigee pay-as-you-go pricing][apigee-price],
[Agent Gateway overview][gcp-agw], [Agent Gateway on GKE][gke-agw],
[Cloud Run MCP hosting][run-mcp], [Cloud Run MCP auth][run-mcp-auth],
[Model Armor MCP][model-armor], [MCP release notes][gcp-mcp-rn],
[VPC network pricing][gcp-lb-price], [M3 tech blog on IAP][m3-iap].

**Verdict:** there is no GCP-native turnkey answer. The GCP-shaped setup is
an open-source gateway (ToolHive) on the existing GKE cluster, behind the
existing Gateway API and Cloud DNS, with Google as upstream IdP. Agent
Gateway for GKE could later add declarative tool allowlists and Model Armor
on top, once out of Preview; it still needs that OAuth server in front.
Apigee is priced for enterprises and still lacks DCR/CIMD.

Why Agent Gateway for GKE cannot replace the MCP-facing layer, even with a
hosted IdP such as Zitadel behind it (checked 2026-12-20):

- **Regional only, own Gateway.** "During this preview, you can use only
  regional load balancers" (`gke-l7-regional-external-managed` or
  `gke-l7-rilb`); the platform Gateway is `gke-l7-global-external-managed`. A `GCPAgentGateway`
  targets a whole Gateway, so it would put every tenant behind it anyway. A
  regional external LB also needs a proxy-only subnet in the shared VPC.
- **No client authentication of its own.** The client-access guide tests with
  plain `curl`; its "custom IDP" step is an Envoy `ext_proc` gRPC
  authorization service that you write and host behind Private Service
  Connect or an internal FQDN (certificate not verified by the gateway).
  Extension bindings are "coming soon… sign up for early preview access"
  ([extension bindings][gcp-ext]). No built-in JWT validation was found, no
  RFC 9728 metadata, no aggregation; `GCPAuthzPolicy` matches `tools/call`
  requests, so `tools/list` is probably not filtered (inference).
- **Agent Identity and Agent Registry** identify and catalogue *workloads*:
  SPIFFE IDs per Pod (`iam.gke.io/identity`, `inject-podcertificates`,
  `spiffe-identity-type: agent-identity`) and auto-registration of
  Deployments labelled `registry.gke.io/functional-type: AGENT|MCP_SERVER`
  ([Agent Identity][gke-agent-id], [Register MCP servers][agent-registry]).
  Useful for in-cluster agents (e.g. n8n workflows calling tools under their
  own identity); local harnesses neither get an Agent Identity nor read the
  Registry. Auto-registration takes Deployments only, ToolHive's stdio
  backends are StatefulSets.

### agentgateway (open source, Linux Foundation)

Not Google's "Agent Gateway": [agentgateway](https://agentgateway.dev) is an
open-source data plane for MCP, A2A and LLM traffic with a Gateway API
controller. Relevant because it is a **resource server only**: the IdP stays
the single token issuer. From its [MCP authentication docs][agw-mcp-authn]
and [Keycloak guide][agw-keycloak]:

- serves `/.well-known/oauth-protected-resource/<path>` and answers 401 with
  `WWW-Authenticate: Bearer resource_metadata=…` (RFC 9728);
- validates JWTs against the IdP's JWKS (`issuer`, `audiences`);
- proxies the IdP's authorization-server metadata and **Dynamic Client
  Registration**, or, with `clientId`, answers registration with one client
  pre-registered in the IdP, so the IdP never needs open DCR;
- adapters (`provider:`) for keycloak, auth0, okta, authentik, entra;
  standards-compliant IdPs work without one (Zitadel not listed, unverified);
- aggregates several MCP targets, stdio included, behind one route;
  CEL authorization over JWT claims; Gateway API native.

Compared with ToolHive's embedded authorization server (MCP tokens issued by
ToolHive, Zitadel or Google only at login):

| | ToolHive, embedded AS, IdP upstream | agentgateway, IdP as only issuer |
|---|---|---|
| Token issuer for harnesses | ToolHive (`iss=https://mcp.betrieb.systems`) | the IdP |
| Revocation / session policy | split: IdP at login, ToolHive for 30-day refresh tokens | one place (IdP) |
| Open DCR | at the hub only (capped, unused clients expire after 24 h, Cedar limits blast radius) | none, with `clientId` mode |
| Roles in Cedar/CEL | via upstream claims | IdP claims directly in the token |
| Hides forbidden tools in `tools/list` | ✓ (spike) | unverified |
| Persistence across restarts | Redis (spike) | stateless validation; DCR proxy state unverified |
| Verified here | yes (kind spike) | no |

ToolHive can also run as a pure validator (no `authServerConfig`,
`incomingAuth` pointed at the IdP's issuer), but then clients register
directly at the IdP's open DCR endpoint; agentgateway's `clientId` mode is
what avoids that. Open DCR at the central IdP means anyone can create client
records there and a consent-phishing link yields a token from the issuer that
every app trusts; see [identity-provider.md](identity-provider.md).

### ToolHive vs agentgateway on GKE

agentgateway facts from its source at **v1.8.1** (2026-12-01; paths in
`agentgateway/agentgateway`), ToolHive from v0.81.0 and the
[kind spike](https://github.com/maxdaten-io/.home/tree/0694b26fbaab64d992e2c3b33585866f001f9c4e/docs/research/toolhive-spike). Scope: phase 1 (Picnic, Exa, Context7) in the
betrieb.systems tenant namespace.

| | ToolHive | agentgateway |
|---|---|---|
| Status here | **spiked on kind** (two rounds) | **spiked on kind** (v1.8.1, see results below); Zitadel and GKE parts open |
| Licence / governance | Apache-2.0, Stacklok, ~2.4k stars, 0.x, fast churn | Apache-2.0, Linux Foundation project (`CHARTER.md`), ~6.9k stars, 1.x |
| Install (gitops platform layer) | operator + CRDs; operator can be namespace-scoped (`rbac.scope: namespace`) | `oci://cr.agentgateway.dev/charts/agentgateway{-crds,}`; 4 CRDs (`AgentgatewayBackend`, `AgentgatewayPolicy`, `AgentgatewayParameters`, `AgentgatewayModel`); cluster-wide read RBAC; GatewayClass `agentgateway` |
| Exposure | vMCP Service (ClusterIP) behind the existing HTTPRoute | proxy Service defaults to LoadBalancer; ClusterIP via `AgentgatewayParameters` `spec.service.spec.type` (verified; `addresses[].routability` is experimental-channel only, likely unavailable on GKE-managed CRDs); `platform-gateway` → ClusterIP untested on GKE |
| MCP token issuer | ToolHive's embedded authorization server (DCR + CIMD, consent page); Google or Zitadel only at login | the IdP; agentgateway validates JWTs only (`jwtAuthentication.mcp`) |
| Client registration | at the hub (capped, unused clients expire after 24 h) | directly at the IdP's DCR (no adapter: PRM names the IdP as authorization server, verified), or `clientId` mode: the gateway answers DCR with one fixed client for every harness (verified); that IdP client must list all harness redirect URIs |
| Google as IdP | yes (planned upstream) | probably not: harnesses would hold Google access tokens, which are opaque, not JWTs (inference) |
| Zitadel as IdP | upstream; roles claim flattened by an Action | `issuer` + `audiences`; no Zitadel adapter (Auth0, Keycloak, Okta, Descope, Authentik, Entra only); no generic RFC 8707 handling, so `aud` must match |
| Revocation / session policy | split: refresh keeps working with the IdP down (verified), so up to 30 d after disabling a user | one place, the IdP |
| State | Redis/Valkey for the authorization server | stateless; MCP session state encrypted into the session id with a per-Gateway key Secret shared by replicas |
| stdio servers | yes (proxy pod + server pod), or HTTP servers as plain Deployments behind `MCPServerEntry` (`allowPrivateEndpoint`, verified) | **no on Kubernetes** (stdio only in standalone config); backends must speak HTTP |
| Aggregation | vMCP, `conflictResolution: priority` keeps native names | up to 128 targets per backend; with more than one target the default `Conditional` prefixes every tool (`picnic_picnic_get_cart`, verified), so harnesses see renamed tools |
| Per-tool rules | Cedar on claims; hides forbidden tools in `tools/list`, denied calls 403; per-harness rules via `thv_client_id` with CIMD clients (spike) | `backend.mcp.authorization` allow-list CEL (`jwt.*`, `mcp.tool.name` = unprefixed name, `mcp.tool.target`; `mcp.target.name` does not match); filters `tools/list` per user, denied calls answer 400 "unknown resource" (verified) |
| Remote API keys | `headerForward.addHeadersFromSecret` | `backend.auth.credentials[]` (`location.header`, `secretRef`) per target via `sectionName` (verified) |
| Audit / observability | opt-in audit JSON per tool call (user, tool, outcome) plus auth-server events | access log (logfmt) with `jwt.sub` by default, `mcp.target`, `gen_ai.tool.name`, `reason=Authorization` on denial, custom CEL attributes (verified); OTLP traces, Prometheus MCP outcome metric |
| Per-user upstream OAuth | user-keyed upstream token storage (untested) | token exchange (RFC 8693/7523), ID-JAG, JWT signing towards backends; no authorization-code vault |
| Pods in tenant namespace, phase 1 | 4 (Picnic ×2, vMCP, Valkey), or 3 with Picnic in HTTP mode | 2 (proxy, Picnic in HTTP mode: `ENABLE_HTTP_SERVER=true`, `HTTP_HOST=0.0.0.0`) |
| Pods for terraform + nixos | +4, or +2 in HTTP mode | +2 (both have HTTP modes) |
| Default requests | operator 10m/64Mi; vMCP, proxy-runner as set | proxy 100m/128Mi, controller 100m/128Mi (lowerable) |
| Cost (spot, estimate) | ≈ $4.5–6.5/mo | ≈ $4–5/mo |
| Beyond MCP | none | also an LLM gateway (not researched) |

What decides it:

1. **The IdP.** With Google only, ToolHive. With Zitadel, agentgateway
   looked attractive (one issuer, no stateful component, fewer pods), but
   MCP spec 2026-07-28 deprecates DCR for CIMD and makes `resource`
   mandatory; Zitadel ignores `resource` (rejects it on token exchange) and
   has no released CIMD (verified in v4.22.1 source). Clients would
   talk to Zitadel directly in that variant, so it is blocked until Zitadel
   catches up ([agent-platform.md](agent-platform.md#agentic-identity)).
1. **Open DCR at the central IdP.** agentgateway either sends harnesses to
   Zitadel's open DCR or uses the fixed `clientId` mode; whether one Zitadel
   client accepts random localhost ports plus Antigravity's hosted callback
   is unverified.
1. **stdio.** Today's servers all have HTTP modes; each future stdio-only
   server needs a bridge.
1. **Risk.** ToolHive is proven here but 0.x; agentgateway is the steadier
   project but untested here.

Recommendation: keep ToolHive as the plan. If Zitadel is adopted, spike
agentgateway on the kind cluster against a Zitadel dev instance with these
exit criteria: the three harnesses log in through `clientId` mode,
`tools/list` is filtered per role, `platform-gateway` → ClusterIP routing
works on GKE, and mcp-picnic runs in HTTP mode. If it passes, agentgateway is
the leaner long-term architecture.

Kind spike of agentgateway v1.8.1 (2026-12-20; files in
[`toolhive-spike/agentgateway/`](https://github.com/maxdaten-io/.home/tree/0694b26fbaab64d992e2c3b33585866f001f9c4e/docs/research/toolhive-spike/agentgateway), mock OIDC
issuers for humans and bots, two HTTP stand-in MCP servers):

| # | Question | Result |
|---|---|---|
| A1 | ClusterIP proxy behind an existing LB | `AgentgatewayParameters` with `spec.service.spec.type: ClusterIP` works; `Gateway.spec.addresses[].routability` is rejected by the standard Gateway API CRDs (v1.7.0). |
| A2 | MCP auth with a generic IdP | 401 with `resource_metadata`; PRM at `/.well-known/oauth-protected-resource/mcp` names the IdP as authorization server; JWTs validated (`jwks.inline` or remote). The gateway's own `/.well-known/oauth-authorization-server` answers 500 without a provider adapter or `clientId` (clients follow the PRM instead). |
| A3 | `clientId` mode | PRM names the gateway as authorization server; its registration endpoint returns the fixed client for every redirect URI (loopback and Antigravity). Proxying the IdP's metadata failed only because rustls rejected the spike's private CA (`UnsupportedCertVersion`): redo against a public-CA IdP (Zitadel). |
| A4 | Per-user tool rules | Allow-list CEL on `jwt.groups`, `jwt.sub`, `mcp.tool.name`: owner sees everything but the forbidden tools, family 2, bot 1, others 0; forbidden calls (also with prefixed names) get 400 "unknown resource". |
| A5 | Humans and bots on one gateway | `jwtAuthentication.mcp` requires exactly one provider, so the OAuth-discovery route and a second issuer cannot share a policy. Two HTTPRoutes (`/mcp` humans, `/bots` bots) to the same `AgentgatewayBackend` work: one CEL policy for both, tokens rejected on the other route (401). |
| A6 | Aggregation | Two targets behind one route; `Conditional` prefixed every tool with its target name. |
| A7 | API key to one target | `backend.auth.credentials` with `location.header.name: x-api-key` on the backend's `sectionName` reaches only that target. |
| A8 | User in the logs | Access log carries `jwt.sub` by default plus MCP fields and `reason=Authorization` on denials; extra CEL attributes work. Logfmt, not JSON. |

### All gateway options at a glance

| | Cloudflare portals | Glama | Arcade | ToolHive on GKE | agentgateway on GKE | Obot on GKE | GCP Agent Gateway (GKE) | Apigee |
|---|---|---|---|---|---|---|---|---|
| Where it runs | Cloudflare SaaS | SaaS | SaaS | own cluster | own cluster | own cluster | own cluster + Google LB | Google SaaS |
| One URL for many servers | ✓ per portal | ✓ | ✓ per gateway | ✓ vMCP | ✓ multi-target route | ✓ vMCP | ✗ per server | ✗ per proxy |
| OAuth DCR/CIMD for all 3 harnesses | ✓ (Access) | ✓ (claude.ai), tokens otherwise | ✓ | ✓ (embedded, Google IdP) | via the IdP (DCR proxy or `clientId`) | ✓ built in | ✗ bring your own | ✗ |
| Tool allowlist | per portal | per connector | per gateway | Cedar (per claim) | CEL over JWT claims | per user/group | CEL policy | per API product |
| Picnic secrets | stay in cluster (Tunnel) | in your cluster, header auth stored at Glama | in cluster, auth stored at Arcade | **in cluster** | in cluster | in cluster | in cluster | in cluster |
| Audit | Access logs (24 h Free) | full payloads 90 d | ✓ | audit events (opt-in, spike) | unverified | ✓ export | Cloud Logging | ✓ |
| DNS change | **zone on Cloudflare** | none | none | none | none | none | none | none |
| Cost | free | unpublished | free tier | cluster capacity | cluster capacity | cluster + Postgres + KMS | ≈ $18/mo + Preview | $1,460+/mo |
| Upkeep | low | low | low | medium (CRD churn) | medium (unverified) | medium–high | medium, Preview | high |

### Target setup

Two variants survive. They share everything except who terminates OAuth and
aggregates:

- **A: ToolHive on GKE (recommended).** No DNS move, no third party holds
  tokens or traffic, fits the repo's Flux/ExternalSecrets/HTTPRoute pattern.
  Costs: one Google OAuth client for the embedded auth server, and keeping up
  with ToolHive's CRD churn (pin the operator chart, bump deliberately).
- **B: Cloudflare MCP portal.** Lowest upkeep and a UI for tool curation, but
  the zone must move to Cloudflare and Cloudflare sees all traffic.

Variant A:

```
Claude Code ─┐                                          ┌─ MCPServer pods: picnic (PVC), terraform, nixos
Codex ───────┼─ mcp.betrieb.systems (HTTPRoute) ─ vMCP ─┼─ MCPRemoteProxy: mcp.exa.ai, mcp.context7.com
Antigravity ─┘   embedded OAuth (Google IdP), Cedar     └─ (one vMCP per client profile if claims can't split)
devenv mcp: stays a local stdio entry per project in each harness
```

Spike first: DCR from all three harnesses incl. Antigravity's https callback,
a Cedar rule keyed on `client_id`, and a PVC on the picnic `MCPServer`.

Variant B:

```
Claude Code ─┐                                    ┌─ Tunnel → GKE (betrieb.systems): picnic, terraform, nixos
Codex ───────┼─ Cloudflare MCP portal (OAuth) ────┼─ mcp.exa.ai (OAuth, no stored key)
Antigravity ─┘   one portal per client/profile    └─ mcp.context7.com
devenv mcp: stays a local stdio entry per project in each harness
```

Common to both:

- Picnic password and session stay in the cluster (GCP Secret Manager →
  ExternalSecret, PVC for the session/device files), following the repo's
  existing secret pattern. In B, Cloudflare holds only OAuth tokens and
  routing.
- Governance: one profile per client (`private`, `frontrow`, `n8n`: vMCPs or
  Cedar rules in A, portals in B), each with its own tool set; the ten
  dangerous Picnic tools are excluded server-side, which covers all harnesses
  at once; audit logs record who called what.
- Client side shrinks to one gateway entry per harness plus `devenv`. Nix can
  render the three formats from one attrset, so options 1 and 2 above remain
  the distribution layer, now carrying a URL instead of commands.
- For the claude.ai experience: add the portal as a claude.ai custom connector
  (also gives Claude web/mobile access), and flip
  `disableClaudeAiConnectors` to `false` in the private profile, or add it as
  a plain user-scope http server instead.
- Tool names change to the portal's prefix; client-side `mcp__picnic__*`
  rules stop matching. The portal allowlist becomes the real control.

### Check before building

1. (A) The ToolHive spike above.
1. (B) betrieb.systems DNS is on Cloud DNS;
   Tunnel and Access need the zone on Cloudflare. Move it, or use another
   domain. Subdomain-only setups not checked.
1. (B) Which portal features the Cloudflare Free plan includes (GA date and
   plan matrix only seen in secondary sources).
1. Whether Picnic treats logins from a GCP egress IP as new devices (re-2FA,
   account flags).
1. Antigravity env expansion for headers (undocumented); use OAuth there.

Until then, the user-scope recommendation above is the short-term fix; it does
not conflict with this target.

[agent-registry]: https://docs.cloud.google.com/agent-registry/register-mcp-servers
[agw-keycloak]: https://agentgateway.dev/docs/standalone/latest/integrations/auth/keycloak/
[agw-mcp-authn]: https://agentgateway.dev/docs/standalone/latest/documentation/configuration/security/authentication/mcp-authn/
[agy-mcp]: https://antigravity.google/docs/mcp
[apigee-mcp]: https://docs.cloud.google.com/apigee/docs/api-platform/apigee-mcp/apigee-mcp-overview
[apigee-price]: https://docs.cloud.google.com/apigee/docs/api-platform/reference/pay-as-you-go-updated-billing
[arcade]: https://docs.arcade.dev/en/operate/governance/mcp-gateways
[arcade-price]: https://www.arcade.dev/pricing
[cc-loading]: https://code.claude.com/docs/en/plugins
[cc-mcp]: https://code.claude.com/docs/en/mcp
[cc-perm]: https://code.claude.com/docs/en/permissions
[cc-plugref]: https://code.claude.com/docs/en/plugins-reference
[cc-quick]: https://code.claude.com/docs/en/mcp-quickstart
[cc-settings]: https://code.claude.com/docs/en/settings
[cf-plans]: https://www.cloudflare.com/plans/zero-trust-services/
[cf-portals]: https://developers.cloudflare.com/cloudflare-one/access-controls/ai-controls/mcp-portals/
[codex-mcp]: https://developers.openai.com/codex/mcp
[exa-mcp]: https://exa.ai/docs/get-started/exa-mcp
[gcp-agw]: https://docs.cloud.google.com/gemini-enterprise-agent-platform/govern/gateways/agent-gateway-overview
[gcp-ext]: https://docs.cloud.google.com/gemini-enterprise-agent-platform/govern/gateways/extension-bindings-overview
[gcp-lb-price]: https://cloud.google.com/vpc/network-pricing
[gcp-mcp-auth]: https://docs.cloud.google.com/mcp/set-up-authentication-mcp-servers
[gcp-mcp-rn]: https://docs.cloud.google.com/mcp/release-notes
[gke-agent-id]: https://docs.cloud.google.com/kubernetes-engine/security/about-agent-identity
[gke-agw]: https://docs.cloud.google.com/kubernetes-engine/ai-ml/agent-gateway
[glama]: https://glama.ai/mcp/gateway
[m3-iap]: https://www.m3tech.blog/entry/2026/08/26/110000
[mcprun-servlets]: https://github.com/dylibso/mcp.run-servlets
[model-armor]: https://docs.cloud.google.com/model-armor/model-armor-mcp-google-cloud-integration
[msn]: https://github.com/natsukium/mcp-servers-nix
[nixos-mcp]: https://mcp-nixos.io/usage
[obot]: https://github.com/obot-platform/obot
[obot-docs]: https://docs.obot.ai/
[picnic]: https://github.com/ivo-toby/mcp-picnic
[run-mcp]: https://docs.cloud.google.com/run/docs/host-mcp-servers
[run-mcp-auth]: https://docs.cloud.google.com/run/docs/ai/authenticate-mcp-servers
[smithery]: https://smithery.ai/future
[tf-mcp]: https://developer.hashicorp.com/terraform/mcp-server/reference
[toolhive]: https://github.com/stacklok/toolhive
[turbomcp]: https://turbomcp.ai/
