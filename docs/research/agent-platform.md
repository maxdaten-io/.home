# Event-triggered bots on betrieb.systems

Research, 2026-12-20. Question: how well does the central MCP hub
([central-mcp-setup.md](central-mcp-setup.md),
[toolhive-gke-plan.md](toolhive-gke-plan.md)) carry a simple bot system on
the GKE Autopilot platform, where **events start short agent runs** (like
Cloud Functions) instead of polling or always-on agents?

Inputs: a Perplexity answer (fact-checked below), three research passes on
primary sources, the platform's own ADRs (`gitops/docs/design/0020` Knative,
`0023` webhook relay on Cloud Run), and a kind spike of the bot path (files in
[`toolhive-spike/bots/`](https://github.com/maxdaten-io/.home/tree/0694b26fbaab64d992e2c3b33585866f001f9c4e/docs/research/toolhive-spike/bots)).

**Short answer:** the hub integrates well. Bots are just a second client
class next to humans: they present a projected Kubernetes ServiceAccount
token, the hub validates it and applies per-bot tool rules. Verified on kind
for both ToolHive and agentgateway. The event side needs no new in-cluster
operator: Cloud Run edge → Pub/Sub → a small Cloud Run dispatcher that
creates one Kubernetes Job per event; the Job runs `claude -p` (Vertex via
Workload Identity) against the hub and exits.

## Fact check of the Perplexity answer

| Claim | Verdict | Note |
|---|---|---|
| Orca = Stably AI's Orca, worktree agents, jobs from Slack/Linear/GitHub bots | correct | [stablyai/orca](https://github.com/stablyai/orca) (MIT, v1.4.315, 2026-12-19) is the Orca desktop app in use here; CLI with worktrees, workers, automations. A desktop/remote runtime, not a Kubernetes platform. |
| kagent runs agents as CRDs, "reference pairing with agentgateway" | CRDs yes; pairing undocumented | v1.1.0 (2026-12-18), CNCF Sandbox. CRDs `Agent`, `AgentTemplate`, `Harness`, `ModelConfig`, `RemoteMCPServer`, `SandboxTemplate`, … Agents now run on **Agent Substrate**, which Google documents as **Standard-only, not Autopilot**. Cron "scheduled runs", no webhook/Pub/Sub triggers; needs PostgreSQL. |
| heddles/agent-orca: CRDs, approvals, sandboxes, schedules, chat apps | correct, but young | Created 2026-09-26, v0.22.0, ~94 stars, one dominant maintainer. Has `AgentRun`, `AgentSchedule`, webhook triggers; chat adapters tested only against fakes. |
| StreamNative Orca Agent Engine | correct, different product | Always-on, Pulsar/Kafka-driven; Helm chart needs external OpenSandbox. Not scale-to-zero. |
| agent-sandbox v1.0, CRDs Sandbox/Template/Claim/WarmPool | correct | v1.0.0 2026-08-28, now v1.0.15. One-shot runs work (`Finished` condition + claim TTL). Installed by manifest/Helm, **not** a managed add-on. |
| GKE microVM sandbox (Kata + Cloud Hypervisor), 130 MiB overhead | requires **Standard nodes** with nested virtualization; overhead raised to 384 Mi in 1.37.2 | Not on Autopilot. gVisor is on by default on Autopilot. Pod snapshots gVisor-only. 44 % density figure is a Google blog benchmark. |
| agentgateway is an AAIF project | correct | Joined the Agentic AI Foundation June 2026. LLM providers incl. Anthropic and Vertex; real token budgets in Kubernetes mode need an external rate-limit server. |
| ToolHive can sit behind agentgateway or Agent Gateway | undocumented | Community repos put agentgateway in front of vMCP; no vendor doc; nothing for GCP Agent Gateway. |

What it means for this Autopilot tenant: gVisor is the only sandbox
available (on by default); microVM and Agent Substrate (and with it kagent
1.x) are out unless a Standard cluster is added; warm pools cost pods against
the pod quota and their Autopilot support is undocumented.

## Event → run patterns

Constraints: Autopilot spot, cold start 60–90 s without spare capacity (fine
for agent runs, not for webhook receivers with ~10 s timeouts; ADR-0020),
a small pod quota per tenant, webhooks already terminate at a Cloud Run relay
(ADR-0023), n8n already runs in the tenant.

| Pattern | Scale to zero | In-cluster footprint | Verdict |
|---|---|---|---|
| **Cloud Run edge → Pub/Sub → Cloud Run dispatcher → GKE Job** | every layer | none new | **recommended** |
| KEDA ScaledJob | Jobs yes | operator ~3 pods | `gcp-pubsub` scaler deprecated (2025-09); Prometheus scaler via GMP instead; 30 s polling + metric lag + cold start ≈ 2–4 min (estimate) |
| Argo Events | Jobs yes | controller, 3-replica EventBus, pod per source/sensor | too heavy for one person |
| Knative Eventing/Serving | yes | 5–10 pods | stays deferred (ADR-0020); request-driven, poor fit for multi-minute runs |
| Eventarc → GKE | no | forwarder per trigger | Pre-GA, targets Services not Jobs, needs public control plane |
| Cloud Run **jobs** as the agent runtime | yes | none | good alternative (task timeout up to 168 h); the hub must then be reachable from Cloud Run (public with auth, or internal LB) |
| n8n as dispatcher / n8n AI Agent | n8n always on | existing | use n8n as an event **source** publishing to Pub/Sub, not as the runtime |
| agent-sandbox claim per event | pool can scale to zero via KEDA | controller + warm pods | runtime for untrusted code, not a trigger; per-event env forces a cold start |
| kagent | no (Substrate) | controller, UI, PostgreSQL | not on Autopilot |
| Hosted: Claude Code GitHub Action, Slack apps | n/a | none | use for GitHub-only repo work; self-host only when the hub or cluster access is needed |

Sources: [KEDA Pub/Sub scaler deprecation](https://keda.sh/docs/latest/scalers/gcp-pub-sub/),
[Argo Events](https://github.com/argoproj/argo-events),
[Eventarc → GKE](https://docs.cloud.google.com/eventarc/standard/docs/gke/route-trigger-cloud-pubsub),
[Cloud Run task timeout](https://docs.cloud.google.com/run/docs/configuring/task-timeout),
[agent-sandbox](https://github.com/kubernetes-sigs/agent-sandbox),
[kagent](https://github.com/kagent-dev/kagent),
[Agent Substrate](https://docs.cloud.google.com/kubernetes-engine/ai-ml/about-agent-substrate),
[GKE sandbox pods](https://docs.cloud.google.com/kubernetes-engine/docs/concepts/sandbox-pods),
[GKE DNS-based control-plane endpoint](https://docs.cloud.google.com/kubernetes-engine/docs/concepts/network-isolation).

### Recommended flow

```
GitHub / Linear / Slack ─► Cloud Run relay (exists, Nix-built) ─┐  verify signature, 2xx fast
Gmail / other webhooks ──► n8n (exists) ── HTTP → Pub/Sub ──────┤
Cron ────────────────────► Cloud Scheduler ─────────────────────┤
                                                                ▼
                                        Pub/Sub topic agent-runs  (+ dead-letter topic)
                                                                │ push (OIDC)
                                                                ▼
                         Cloud Run dispatcher (scale to zero, ~100 lines)
                         · event → bot type → Job template
                         · Job name = hash(event id)  → AlreadyExists = dedupe
                         · GKE DNS endpoint, its GSA has RBAC: create jobs in bot namespace only
                                                                │
GKE Autopilot (spot) ───────────────────────────────────────────▼─────────────────────────
  bot namespace:  Job (one pod) ─ claude -p --mcp-config hub.json
                    │ projected KSA token (aud: mcp-hub) ──► MCP hub (ToolHive or agentgateway)
                    │ Workload Identity ─────────────────► Vertex AI (Claude), no API key
                    └─► writes results itself (PR comment, Linear, Slack, Paperless …)
```

Job settings: `activeDeadlineSeconds`, `ttlSecondsAfterFinished`,
`backoffLimit` + `podFailurePolicy` (spot preemption), requests set (Autopilot
defaults are 0.5 vCPU / 2 GiB), dispatcher concurrency below the namespace
pod quota, actions idempotent per event id (update a comment instead of
adding one). Results flow back through the bot's own tools, not through the
dispatcher.

## How the hub serves bots

Verified on kind (2026-12-20), files in [`toolhive-spike/bots/`](https://github.com/maxdaten-io/.home/tree/0694b26fbaab64d992e2c3b33585866f001f9c4e/docs/research/toolhive-spike/bots):
a one-shot Job with its own ServiceAccount mounts a projected token
(`audience: hub-bots`, `expirationSeconds: 600`) and speaks MCP to the hub.

| | ToolHive | agentgateway |
|---|---|---|
| Wiring | second `VirtualMCPServer` on the same `MCPGroup`, `incomingAuth` OIDC with issuer = cluster issuer, `jwksUrl` = API server `/openid/v1/jwks`, `jwksAuthTokenPath` = the vMCP pod's own SA token, `caBundleRef` = cluster CA | second HTTPRoute (`/bots`) to the same `AgentgatewayBackend`, `jwtAuthentication` provider with the cluster issuer (JWKS inline in the spike; remote on GKE) |
| Rule | Cedar `principal.claim_sub == "system:serviceaccount:<ns>:mail-bot"` and `resource == Tool::"picnic_search"` | CEL `jwt.sub == "system:serviceaccount:<ns>:mail-bot" && mcp.tool.name == "picnic_search"`; per target `mcp.tool.target == "picnic"` |
| Result | `mail-bot` sees and calls only `picnic_search`, other tool 403; `intruder` 403 on everything; audit logs the SA as user | same; denials 400 "unknown resource"; access log carries `jwt.sub` |
| Gotchas found | `caBundleRef` to a ConfigMap whose name contains dots (`kube-root-ca.crt`) breaks the generated volume name: copy the CA to a dot-free ConfigMap. Without `conflictResolution: priority` tools are renamed `<backend>_<tool>`, breaking rules. | `mcp.target.name` does not match in authorization rules; use `mcp.tool.target`. Multiple targets prefix every tool name. |

On GKE the issuer is
`https://container.googleapis.com/v1/projects/P/locations/L/clusters/C`
with `…/jwks`; whether that JWKS is fetchable without auth from inside the
cluster is unverified, the API server's `/openid/v1/jwks` with
`jwksAuthTokenPath` (verified above) is the safe default. `sub` identifies
the ServiceAccount, not the Job: one KSA per bot type. Agent Identity adds
nothing for this path (shared SPIFFE ID per workload, bound tokens unusable
by third-party validators, GKE ≥ 1.37.2-gke.1803000); keep it for Google-side
governance later.

Humans keep their path unchanged (OAuth at the hub, Google or Zitadel
upstream). One hub, two client classes, one tool inventory; a new MCP
server becomes available to bots and humans at once (subject to rules).

## Agent runtime and LLM

- **Claude Code headless** in the Job: `claude -p --mcp-config hub.json --strict-mcp-config`, server entry with `headersHelper` printing
  `{"Authorization":"Bearer <token file>"}` (re-run on every connection and
  on 401/403, so rotation works). Keep the server in `--mcp-config`, not a
  repo `.mcp.json` (project helpers need workspace trust). Avoid
  credential-like env var names (`ANTHROPIC_*`) in header expansion.
  ([Claude Code MCP](https://code.claude.com/docs/en/mcp))
- **LLM without secrets:** `CLAUDE_CODE_USE_VERTEX=1`,
  `CLOUD_ML_REGION=eu` (EU multi-region; europe-north1 model coverage
  unverified), `ANTHROPIC_VERTEX_PROJECT_ID`; the bot KSA gets
  `roles/aiplatform.user` via Workload Identity. Models must be enabled in Model
  Garden. ([Claude Code on Vertex](https://code.claude.com/docs/en/google-vertex-ai))
  Alternative: Anthropic API workload identity federation with the projected
  token.
- **Codex** (`codex exec`) needs `CODEX_API_KEY`, a stored secret; MCP via
  `bearer_token_env_var`.
- **agentgateway as LLM gateway** (Vertex provider, per-`jwt.sub` token rate
  limits) is possible later; Claude Code → gateway with a per-pod JWT and
  Vertex-via-ADC at the gateway are untested.

## GCP-managed and LLM-neutral alternatives

Checked 2026-12-20 against Google's docs. No single GCP product covers
"event → short agent run, any model, automatic model choice".

| Option | LLM-neutral | Smart model routing | Event triggers | Scale to zero | MCP to an external hub | EU | Cost |
|---|---|---|---|---|---|---|---|
| **Agent Runtime** (Gemini Enterprise Agent Platform, formerly Vertex AI Agent Engine; API `reasoningEngines`) | yes, the model is in your code (ADK, LangGraph, LangChain, AG2, LlamaIndex, custom container; enum also lists `claude-sdk`, `openai-sdk`) | only via your code | **none native**; Cloud Run or Workflows must call `:query` / `:asyncQuery` | yes with `minInstances: 0` (default 1) | ADK `McpToolset` with headers; Agent Identity auth-manager OAuth (preview, Agent Runtime only) | europe-west1/3/4/8, southwest1, `eu` | $0.085 vCPU-h, $0.009 GiB-h, idle not billed |
| **ADK on Cloud Run** service or job | yes (native Claude via AnthropicVertex, others via LiteLLM) | none built in | native Eventarc / Pub/Sub / Scheduler | yes | `McpToolset` with a JWT header | yes | per use |
| Gemini Enterprise scheduled agents / Workflow Builder | partner models opt-in | "Auto" picks Gemini models only | schedules; SaaS connectors by **polling**; no webhook/Pub/Sub | SaaS | unverified | `eu` | per seat + tokens |
| Vertex `routingConfig.autoMode` (`PRIORITIZE_QUALITY` / `BALANCED` / `PRIORITIZE_COST`) | **Gemini only** | yes | n/a | n/a | n/a | unverified | tokens |
| LiteLLM proxy (self-hosted, Cloud Run or GKE) | yes, Claude on Vertex included | **yes**: auto/complexity router picks a tier, then a model | n/a | on Cloud Run yes | n/a | yes | infra only |
| agentgateway LLM routing | yes | failover, load balancing, CEL "virtual models"; no automatic classifier | n/a | no (GKE) | is the MCP gateway | yes | infra only |
| OpenRouter `openrouter/auto` | yes | yes | n/a | hosted | n/a | not EU-pinned | model price |

Notes: `streamQuery` on Agent Runtime runs at most 15 min; `asyncQuery`
long-running jobs up to 7 days (ADK only, GCS input/output). The
"autonomous agent scheduling" tier (GA 2026-11-16) is a 50 % cheaper
off-peak **model** tier, not an event trigger. Claude on Vertex is called
via `:rawPredict` (Anthropic format), not the OpenAI-compatible endpoint,
which serves Gemini and MaaS open models.

Sources: [Agent Runtime](https://docs.cloud.google.com/gemini-enterprise-agent-platform/build/runtime),
[reasoningEngines REST](https://docs.cloud.google.com/vertex-ai/generative-ai/docs/reference/rest/v1/projects.locations.reasoningEngines),
[agent locations](https://docs.cloud.google.com/gemini/platform/resources/agent-locations),
[pricing](https://cloud.google.com/products/gemini-enterprise-agent-platform/pricing),
[ADK MCP tools](https://google.github.io/adk-docs/tools-custom/mcp-tools/),
[GenerationConfig routingConfig](https://docs.cloud.google.com/vertex-ai/generative-ai/docs/reference/rest/v1/GenerationConfig),
[partner models](https://docs.cloud.google.com/vertex-ai/generative-ai/docs/partner-models/use-partner-models),
[Gemini Enterprise models](https://docs.cloud.google.com/gemini-enterprise/client/enterprise/models),
[scheduled agents](https://docs.cloud.google.com/gemini/enterprise/docs/agent-designer/schedule-agent),
[Workflow Builder triggers](https://docs.cloud.google.com/gemini/enterprise/docs/workflow-builder/configure-event-trigger),
[LiteLLM auto routing](https://docs.litellm.ai/docs/proxy/auto_routing),
[agentgateway virtual models](https://agentgateway.dev/docs/standalone/latest/documentation/llm/virtual-models/),
[OpenRouter auto](https://openrouter.ai/docs/guides/routing/routers/auto-router).

What this means for the design above:

- The runtime choice is independent of the trigger chain: the dispatcher can
  create a GKE Job (Claude Code, Vertex), run a Cloud Run job, or call Agent
  Runtime `:asyncQuery`. Keep the Pub/Sub contract the same for all three.
- **Model neutrality and automatic choice** live in a router, not in a
  Google product: a LiteLLM proxy (complexity router) in front of Vertex
  (Gemini and Claude) is the only option that does content-based selection
  across vendors; agentgateway covers rule-based routing, failover and
  per-bot token limits. Claude Code itself is Claude-only; LLM-neutral bots
  mean an ADK (or similar) agent, not Claude Code.
- Agent Runtime is worth it only for managed Sessions, Memory Bank, Agent
  Identity auth manager and Agent Gateway governance; it adds a Google-side
  runtime outside the cluster and still needs the relay.

## Hosted runtime: Agent Runtime in depth (2026-12-20)

Follow-up after ADR-0003 rejected self-built dispatching in favour of a more
hosted or microVM/Substrate-like runtime. [V] = read on a primary source,
[U] = unverified.

**Agent Runtime** (Gemini Enterprise Agent Platform, API `reasoningEngines`):

| Area | Finding |
|---|---|
| Deploy | `AdkApp`, source packages (Python, ≤ 8 MB), Dockerfile, or prebuilt image (any language, runtime contract on `:8080`) [V] |
| Claude | ADK `claude-*` models via Vertex [V]; Claude Agent SDK template (`agent_framework` `claude-sdk`, in the SDK since 2026-12-01, not yet in docs) is **Experimental**, Vertex only [V] |
| Resources | 1–8 vCPU, 1–32 Gi, concurrency 9 default; resource controls Preview [V] |
| Scale to zero | `min_instances` 0–75, **default 1**; idle not billed during Preview ("subject to change"); scale-down after 900 s; min=0 cold start undocumented [V/U] |
| Run length | `streamQuery` ≤ 15 min; `asyncQuery` long-running jobs ≤ 7 days, GCS in/out, v1beta1 [V] |
| EU | europe-west1/2/3/4/6/8, europe-southwest1, `eu` multi-region [V] |
| Price | $0.085 vCPU-h, $0.009 GiB-h; Sessions/Memory Bank $0.30/GiB-month + read/write units [V] |
| Isolation | runtime isolation **not documented** (Cloud Run underneath, [U]); managed **sandboxes** (code execution, shell, computer use) are **gVisor** in a Google tenant project, no agent credentials, Preview [V] |
| Triggers | **none native** ("does not support Pub/Sub, Eventarc, or Cloud Scheduler triggers. Use Cloud Run", agents-cli) [V]. Cloud Scheduler can call `:query` directly with an OAuth token; Pub/Sub push cannot (ID tokens only); Workflows connector for `query` is Preview [V] |
| MCP | ADK `McpToolset` with `StreamableHTTPConnectionParams`, `header_provider` per call; raise `sse_read_timeout`; private endpoints via PSC interface [V] |
| Governance | Agent Registry auto-registration [V]; Agent Gateway egress with MCP tool rules and Model Armor (mostly Preview) [V/U] |

**Identity to the hub (recommended): Agent Identity ID token.** Deploy with
`identity_type=AGENT_IDENTITY`, fetch an ID token with audience = the hub
URL [V]. A second trusted issuer at `hub-bots` (same pattern as the projected
SA tokens, verified on kind) would use:

- `iss`: `https://sts.googleapis.com/v1/projects/N/locations/global/workloadIdentityPools/agents.global.proj-N.system.id.goog` (organization projects: `…/organizations/ORG/…/agents.global.org-ORG.system.id.goog`)
- JWKS: `{iss}/openid/jwks`, discovery `{iss}/.well-known/openid-configuration`, RS256
- `sub`: `spiffe://…/resources/aiplatform/projects/N/locations/REGION/reasoningEngines/ID` (one identity per agent)
- bound by default (`cnf.x5t#S256`); a plain-TLS validator ignores it or the agent opts out (`bind_id_token=False`)
- launch stage not stated (v1beta1 in the SDK) [U]

Alternatives: auth-manager 2LO (client credentials against the hub's AS,
needs a pre-registered static client, untested) and plain service-account
ID tokens (`iss=https://accounts.google.com`, shared by every engine using
the SA; avoid). Auth-manager 3LO stores per-person consent in a Google vault:
a path for delegated runs, needs a one-time consent front end.

**Minimal trigger glue:** Cloud Scheduler → `:query` (OAuth); n8n → `:query`
with a Google service-account credential [U n8n side]; Eventarc → Workflows
→ `:query` / `:asyncQuery`; GitHub needs one small HMAC-checking Cloud Run
function (or GitHub Actions with WIF). IAM: callers need `roles/aiplatform.user`
(or a custom role with the query permission [U]).

**Other hosted runtimes:**

| Runtime | Isolation | Triggers | Notes |
|---|---|---|---|
| **Cloud Run jobs** | **gen2 execution environment = microVM** [V] | Scheduler, Workflows, Eventarc (indirect) | any container (Claude Code headless, Agent SDK); task timeout ≤ 168 h; Agent Identity available on Cloud Run |
| ADK on Cloud Run service | gen1 gVisor or gen2 microVM [V] | native Pub/Sub and Eventarc endpoints, ≤ 10 min per event [V] | "ambient agents" |
| Claude Managed Agents (Anthropic) | isolated container per session, technology unstated | cron schedules; no inbound event trigger [V] | MCP via vaults (`mcp_oauth`, `static_bearer`, WAG JWT grant the hub's AS would have to support); beta; also on "Google Cloud (Anthropic managed)" [V] |
| E2B / Modal / Daytona | not researched | | |

Sources: [deploy](https://docs.cloud.google.com/gemini/platform/scale/runtime/deploy-an-agent),
[runtime contract](https://docs.cloud.google.com/gemini-enterprise-agent-platform/scale/runtime/runtime-contract),
[use an ADK agent](https://docs.cloud.google.com/gemini-enterprise-agent-platform/scale/runtime/use-an-adk-agent),
[optimize and scale](https://docs.cloud.google.com/gemini-enterprise-agent-platform/scale/runtime/optimize-and-scale),
[quotas](https://docs.cloud.google.com/gemini-enterprise-agent-platform/resources/agent-quotas),
[locations](https://docs.cloud.google.com/gemini-enterprise-agent-platform/resources/agent-locations),
[pricing](https://cloud.google.com/products/gemini-enterprise-agent-platform/pricing),
[sandbox](https://docs.cloud.google.com/gemini/platform/scale/sandbox),
[agents-cli deploy skill](https://github.com/google/agents-cli/blob/5517a8c1/skills/google-agents-cli-deploy/SKILL.md),
[Scheduler HTTP auth](https://docs.cloud.google.com/scheduler/docs/http-target-auth),
[Workflows connector](https://docs.cloud.google.com/workflows/docs/reference/googleapis/aiplatform/v1beta1/projects.locations.reasoningEngines/query),
[token types](https://docs.cloud.google.com/docs/authentication/token-types),
[agent identity to external services](https://docs.cloud.google.com/iam/docs/auth-agent-own-identity-external),
[2LO](https://docs.cloud.google.com/iam/docs/auth-with-2lo-v2), [3LO](https://docs.cloud.google.com/iam/docs/auth-with-3lo-v2),
[ADK McpToolset](https://github.com/google/adk-python/blob/main/docs/guides/tools/mcp_tool/mcp_toolset/index.md),
[ADK Anthropic](https://github.com/google/adk-docs/blob/main/docs/agents/models/anthropic.md),
[Cloud Run execution environments](https://docs.cloud.google.com/run/docs/configuring/execution-environments),
[ADK ambient agents](https://adk.dev/runtime/ambient-agents/),
[Claude Managed Agents](https://platform.claude.com/docs/en/managed-agents/overview),
[workload authorization grants](https://platform.claude.com/docs/en/managed-agents/workload-authorization-grants).

### Sessions and memory (requirement added 2026-12-20)

Bots should keep sessions and memory like Orca's bots. Orca's model
([bots](https://orca.dev/docs/bots), [security](https://orca.dev/docs/bots/security)):
each bot has a purpose, a **memory** (plain files, `MEMORY.md`, tidied by a
nightly "memory upkeep" run), and **one chat per conversation** (a Slack
thread, a GitHub issue or a Linear issue gets its own chat that later
messages continue); when it needs a decision it waits under "Needs you";
code work goes to a worker in its own worktree. All of it runs on the
user's computer with the user's agent sign-in; Orca Cloud only relays events.

Mapping that to event-triggered runs: a conversation key (thread, issue)
selects a **session**; each event resumes it, runs a turn and ends; a
"needs a decision" turn simply ends and the reply event resumes the session.
**Memory** is per bot (and optionally per person), read at the start of a
run and written at the end, with a periodic consolidation run.

Sessions and memory do **not** require Agent Runtime as the runtime:

- **Managed (ADK):** `VertexAiSessionService` and `VertexAiMemoryBankService`
  work from any runtime, including Cloud Run, against an Agent Runtime
  resource created only as a store (`agent_engines.create()` without
  deploying the agent; `--session_service_uri` / `--memory_service_uri agentengine://ID`). Memory Bank extracts and consolidates memories itself,
  scoped by app and user id. ([Memory Bank with ADK](https://docs.cloud.google.cn/gemini/platform/scale/memory-bank/use-with-adk),
  [ADK memory](https://github.com/google/adk-docs/blob/main/docs/sessions/memory.md),
  [Cloud Run notebook](https://github.com/GoogleCloudPlatform/generative-ai/blob/main/agents/cloud_run/agents_with_memory/get_started_with_memory_for_adk_in_cloud_run.ipynb))
- **Claude Code / Agent SDK (Orca-like):** the session is the agent's own
  transcript (`claude --resume <id>`), memory is files (`MEMORY.md`, skills).
  Both must persist between runs: e.g. a GCS volume per bot mounted into a
  Cloud Run job, keyed by conversation; a scheduled run does the memory
  upkeep. Not tested.

So the runtime choice (Cloud Run jobs with microVM isolation vs Agent
Runtime) and the session/memory choice (Vertex Sessions + Memory Bank vs
agent-native files) are independent. Agent Runtime's real extra is that it
bundles them with Registry and Gateway; it does not add a capability Cloud
Run jobs lack.

### Other hosted agent runtimes (2026-12-20)

Compared against Google Agent Runtime for the same requirements (event
start, sessions per conversation, memory, isolation, auth to the hub,
Claude, EU, low-volume pricing). Vendor docs only; [U] = unverified.

| | Google Agent Runtime (+ Sessions, Memory Bank) | Claude Managed Agents | AWS Bedrock AgentCore | Cloudflare Agents + Sandboxes | Microsoft Foundry hosted agents |
|---|---|---|---|---|---|
| Triggers | none native; Scheduler/n8n call `:query` | cron "scheduled deployments" (beta); events via a receiver calling the Sessions API | none native; EventBridge/Lambda or Step Functions | Worker route to a Durable Object per thread; built-in scheduler | via Logic Apps/Functions [U] |
| Sessions | Vertex Sessions | server-side, durable, idle is free; resume by sending a message | one microVM per session (≤ 15 min idle, ≤ 8 h); durability via Memory | Durable Object per conversation with SQLite | session id, `$HOME` persisted |
| Memory | Memory Bank (extracted, per app/user) | **memory stores = files** at `/mnt/memory/<store>`, versioned (closest to Orca) | Memory: events + long-term strategies | build it (SQLite, R2) | memory stores (preview) |
| "Needs you" | build it | `session.status_idled` webhook, resume on event | build it | build it (Durable Object sleeps) | build it [U] |
| Isolation | undocumented; sandboxes gVisor | fresh container per session, technology unstated; self-hosted sandbox option | **Firecracker microVM per session** | VM per sandbox | container [U] |
| Auth to the hub | Agent Identity ID token (JWT-SVID) | vault `mcp_oauth` (refreshed by Anthropic), `static_bearer`, or `wag` (RFC 7523 JWT-bearer at the hub's token endpoint, beta) | Gateway outbound: OAuth client credentials / auth code / token exchange / API key, JWT-SVID (preview) | OAuth with DCR by default, custom provider, static headers | Entra agent identity, managed identity, OAuth passthrough |
| Models | any (Claude via Vertex) | Claude only | any (Bedrock Claude, others) | any | Foundry models [U] |
| EU residency | yes | **no** (workspace geo `us`, also on the Google Cloud route) | yes (Frankfurt, Ireland, Paris, Stockholm) | yes (`jurisdiction("eu")`) | yes |
| Price shape | $0.085 vCPU-h | tokens + $0.08 per running session-hour | per second, ~$0.007 per 10-min session (AWS example) | per second, free tier | consumption [U] |
| Maturity | GA, many parts Preview | beta | GA (Runtime v2 new, JWT-SVID preview) | Agents SDK stable, Sandboxes 1.0 | GA (2026-03), hosted agents [U] |
| Lock-in | high (GCP) | high (Anthropic, Claude only) | high (AWS) | medium | high (Azure, Entra) |

Dropped or partial: **OpenAI Agents API** (close to Claude Managed Agents,
US-only residency, beta, no Claude; Agent Builder shut down 2026-11-30);
**Claude Managed Agents on Amazon Bedrock** (the EU route to it, preview in
eu-central-1/eu-west-1/eu-west-2/eu-north-1; MCP only through AgentCore
Gateways, no environments API; watch it); **LangSmith Deployment** (EU
region, threads/store/crons; no microVM, serverless beta; only with
LangGraph); **Letta Cloud** (memory-first, no EU region found [U]);
**E2B, Daytona, Modal, Vercel Sandbox** (sandboxes only, usable as Claude
Managed Agents' self-hosted sandbox backend); Trigger.dev, Inngest, Restate,
Temporal, Mastra Cloud not checked [U].

Connection to the hub per option:

- Google Agent Runtime / Cloud Run: Agent Identity ID token, hub trusts the
  agent-identity pool issuer (same pattern as `hub-bots`, verified on kind
  with another issuer).
- Claude Managed Agents: easiest is a vault `mcp_oauth` credential for the
  hub's AS; `wag` would need the hub's AS to accept RFC 7523 JWT-bearer
  grants from `https://identity.anthropic.com/issuers/…` (ToolHive has a
  `jwtBearer` inbound grant; untested with WAG).
- AgentCore: hub as Gateway MCP target; JWT-SVID outbound (preview) fits the
  issuer + JWKS mode, but the JWT is per gateway, not per agent (one gateway
  per bot to tell them apart); fallback OAuth client credentials.
- Cloudflare: OAuth with DCR against the hub works as is, or a self-signed
  per-agent JWT with a published JWKS.

Sources: [CMA overview](https://platform.claude.com/docs/en/managed-agents/overview),
[CMA memory](https://platform.claude.com/docs/en/managed-agents/memory),
[CMA vaults](https://platform.claude.com/docs/en/managed-agents/vaults),
[CMA WAG](https://platform.claude.com/docs/en/managed-agents/workload-authorization-grants),
[CMA scheduled deployments](https://platform.claude.com/docs/en/managed-agents/scheduled-deployments),
[CMA webhooks](https://platform.claude.com/docs/en/managed-agents/webhooks),
[Claude data residency](https://platform.claude.com/docs/en/manage-claude/data-residency),
[CMA on Bedrock](https://docs.aws.amazon.com/bedrock/latest/userguide/claude-managed-agents-bedrock.html),
[AgentCore pricing](https://aws.amazon.com/bedrock/agentcore/pricing/),
[AgentCore regions](https://docs.aws.amazon.com/bedrock-agentcore/latest/devguide/agentcore-regions.html),
[AgentCore runtime](https://docs.aws.amazon.com/bedrock-agentcore/latest/devguide/runtime-how-it-works.html),
[AgentCore Gateway outbound auth](https://docs.aws.amazon.com/bedrock-agentcore/latest/devguide/gateway-outbound-auth.html),
[OpenAI Agents API](https://developers.openai.com/api/docs/guides/agents-api/overview),
[Foundry hosted agents](https://learn.microsoft.com/en-us/azure/foundry/agents/concepts/hosted-agents),
[Cloudflare Agents](https://developers.cloudflare.com/agents/runtime/capabilities/),
[Cloudflare MCP client](https://developers.cloudflare.com/agents/model-context-protocol/apis/client-api/),
[LangSmith regions](https://docs.langchain.com/langsmith/cloud-regions),
[Letta pricing](https://docs.letta.com/pricing/index.md).

Assessment against the ADR-0003 rejection reason (hosted, or microVM-like
isolation): Agent Runtime is the most managed (Registry, Gateway, Sessions,
Memory) but its own isolation is undocumented, Claude Agent SDK support is
Experimental and it has no triggers. **Cloud Run jobs (gen2)** meet both
halves of the goal: hosted and documented microVM isolation, any agent
container, Scheduler/Workflows/Eventarc triggers, Agent Identity. Either way
the hub needs `hub-bots` to trust a Google issuer (agent-identity pool) and
public reachability (or PSC), instead of projected SA tokens.

### Direction after the EU requirement (2026-12-20)

EU data residency is a must. That removes Claude Managed Agents (US only)
and OpenAI's Agents API. Direction chosen by the developer: **Google Agent
Runtime** for bots, and **Daytona** to be tried with the hub.

#### Daytona

[V] daytona.com docs and API reference, [U] unverified.

| Item | Finding |
|---|---|
| Platforms | v2 (`daytona>=2`, `daytona.v2.*`): **Firecracker microVMs** for Linux; legacy v0: containers. Open source frozen at v0.190.0 (AGPL-3.0) since June 2026 ("core development has moved to a private codebase") |
| State | ephemeral by default; persistent sandboxes with stop/start, pause/resume (memory kept), fork, snapshots; volumes (disk or bucket) outlive sandboxes |
| Limits | lifetime/idle timeouts, max 24 h (Starter) / 48 h (Team) sessions; up to 64 cores / 128 GiB; GPUs |
| Egress | open by default; `network_policy` with `block_all`, `allow_domains`, `allow_cidrs`, enforced outside the VM |
| Secrets | TLS-intercepting proxy injects real values only for `allowed_domains`; the sandbox sees a placeholder; HTTP/1.1, ports 80/443 only |
| **Workload identity** | `identity_tokens`: short-lived **ES256 JWTs** (300–3600 s) with configurable `aud`, label claims, `allowed_domains`, optional header injection; or a fetch endpoint at `169.254.255.1:15082`; JWKS at `https://api.daytona.com/.well-known/jwks.json`, **no OIDC discovery**; exact `iss` and `sub` format undocumented [U] |
| EU | regions `eu-central-fra-1` (Frankfurt) only in the EU; "the region also sets where data is stored and processed"; price multiplier 2.0× for fra-1; account data in the home region (likely US) [U]; DPA uses EU SCCs (US company) |
| Self-host | no: OSS frozen and needs privileged pods; v2 "Bring Your Own Compute" is Enterprise-only, needs KVM nodes; not on Autopilot |
| ADK | `daytona-adk` plugin (`DaytonaPlugin`: execute code/command, files) is built on the **v0** SDK (containers, no identity tokens); a small custom tool on the v2 SDK is needed for microVMs, EU pinning and identity tokens |
| Price | per core (2 vCPU) $0.101/h, RAM $0.0162 GiB/h; 1 core + 2 GiB in fra-1 ≈ $0.27/h; up to $200 one-time credit |

Architecture fit: (a) **ADK agent on Agent Runtime, Daytona as the
code-execution tool** (least glue: Vertex Sessions, Memory Bank and Agent
Identity stay; the sandbox needs hub access only if it calls tools itself);
(b) Claude Code inside a per-event sandbox (rebuilds sessions and memory as
files, Claude via Vertex needs Google credentials in the sandbox); (c) hybrid:
(a) orchestrates and hands long coding jobs to (b).

**Kind test (2026-12-20): a Daytona-style issuer at the hub works.** Files
in [`toolhive-spike/daytona/`](https://github.com/maxdaten-io/.home/tree/0694b26fbaab64d992e2c3b33585866f001f9c4e/docs/research/toolhive-spike/daytona). An ES256 key with a
JWKS served over HTTPS **without any discovery document**, configured as
`MCPOIDCConfig` with an explicit `jwksUrl` and a third vMCP (`hub-es`) on the
same group. The hub fetched only `/.well-known/jwks.json` (no discovery
request). A token with the right `aud` and `sub` saw exactly its permitted
tool and could call it; another `sub` saw nothing (403 on call); wrong
audience, wrong issuer and expired tokens got 401. So the hub can trust
Daytona's identity tokens once the real `iss` and `sub` are known.

Test plan against Daytona itself: sign up (EU region), API key; create a v2
sandbox in `eu-central-fra-1` with an identity-token binding (audience = the
hub's bot endpoint, `allowed_domains` = the hub host, network policy
`block_all` + allow the hub); decode one token for `iss`/`sub`; configure the
hub's bot vMCP with that issuer, `jwksUrl` and audience; run
`initialize`/`tools/list` from inside the sandbox over HTTP/1.1. Needs a
publicly reachable hub (GKE, or a temporary tunnel to kind). Fallback: a
static or OAuth token as a Daytona secret bound to the hub's domain.

Sources: daytona.com/docs (sandboxes, persistence, lifecycle, volumes,
network-limits, secrets, regions, bring-your-own-compute, pricing),
daytona.com/docs/api (sandboxes, identity tokens), daytona.io/dpa,
github.com/daytonaio/daytona (README, v0.190.0), github.com/daytona/integrations (ADK plugin).

## Agentic identity

Status as of 2026-12-20 ([MCP authorization, spec 2026-07-28](https://modelcontextprotocol.io/specification/latest/basic/authorization)).

**MCP core changes that matter here:** clients and authorization servers
SHOULD support **CIMD**; **DCR is deprecated** (backwards compatibility
only); protected-resource metadata (RFC 9728) and the `resource` parameter
(RFC 8707, on authorize *and* token requests) are MUST; clients MUST
validate the RFC 9207 `iss` response parameter; 403 `insufficient_scope`
drives scope step-up. Two stable extensions: **OAuth client credentials**
(machine-to-machine, `private_key_jwt` with iss = sub = client_id; a
Kubernetes SA token does not fit that profile directly) and
**Enterprise-Managed Authorization** (the client brings an ID-JAG from the
enterprise IdP, no consent redirect).

Standards landscape:

| Layer | Standard | Status |
|---|---|---|
| Client registration | CIMD (draft-ietf-oauth-client-id-metadata-document-03) | WG draft 2026-11; MCP default |
| Delegation | RFC 8693 token exchange, nested `act` claims for agent-for-user chains | RFC |
| Cross-app delegation | ID-JAG (draft-ietf-oauth-identity-assertion-authz-grant-06), "Cross-App Access" | WG draft 2026-10; basis of MCP EMA |
| Agent-specific OAuth | AAuth, agent-grants and similar drafts | individual drafts, not adopted |
| Workload identity | SPIFFE/SPIRE (graduated); IETF WIMSE | WIMSE has no RFC yet (practices doc at IESG, telechat 2027-01-07) |
| Policy and analysis | OpenID Foundation AIIM community group | whitepapers, no protocol |

Vendor support relevant here:

| | Delegation and upstream credentials |
|---|---|
| ToolHive | `MCPExternalAuthConfig` types `tokenExchange`, `xaa` (ID-JAG), `upstreamInject` (user's upstream token on backend calls), `obo` (Entra, may need the enterprise build), `headerInjection`; embedded AS with `trustedIssuers` and `inboundGrants.{jwtBearer,tokenExchange}`; Redis storage |
| agentgateway | backend auth `oauthTokenExchange` (with actor token), `crossAppAccess` (ID-JAG), `jwtSign`, workload identity to clouds; no authorization server, no per-user token vault |
| Zitadel (v4.22.1, verified in source) | RFC 8693 impersonation/delegation with an `act` claim (GA); DCR GA since v4.17.0 (open mode via `allow_unauthenticated`, all DCR clients share one project `aud`); CIMD only in open PRs (#12316, #12860); `resource` **ignored** on authorize/token and **rejected** (`invalid_target`) on token exchange (RFC 8707 issue #12710, no milestone); no RFC 9207 `iss` (its OIDC library added it in v3.54.0, not yet pulled in); no RFC 8414 endpoint, OIDC discovery only |
| Google Agent Identity auth manager | credential broker for 3LO/2LO/API keys (Jira, GitHub, Microsoft, …), audit records agent and user; documented for **Agent Runtime only** |
| Anthropic | workload identity federation for the Claude API (OIDC JWT from Kubernetes, GCP, SPIFFE, GitHub → short-lived token) |

Mechanism per layer on this platform:

| Layer | Use now | Watch |
|---|---|---|
| Human → hub | MCP core OAuth at the hub's own AS (ToolHive), Google or Zitadel only upstream. This also shields MCP clients from Zitadel's missing CIMD and `resource` support. | client support for CIMD and EMA |
| Bot Job → hub | projected SA token, validated by the hub (verified on kind for ToolHive and agentgateway) | MCP client-credentials extension; SPIFFE/WIMSE tokens |
| Bot acting for a specific person (e.g. a run triggered by Jan's email) | dispatcher maps event → person; the hub's AS mints a token via RFC 8693 with subject = person, actor = bot SA token (`act` claim); Cedar checks both | consent for delegation without a live session; agent-delegation drafts |
| Hub → SaaS for the person | ToolHive upstream token storage / `upstreamInject` (consent once, then refresh) | ID-JAG on the SaaS side; auth manager outside Agent Runtime |
| Agent → LLM | Vertex via Workload Identity; Anthropic WIF for the direct API | — |
| Audit | log `sub`, `act.sub`, `client_id` and the SA from the validated token; OTel traces | signed per-tool-call evidence drafts (WIMSE) |

Consequence for earlier conclusions: the "Zitadel as the only issuer behind
agentgateway" variant ([central-mcp-setup.md](central-mcp-setup.md)) does not
meet the MCP spec: `resource` is not honoured (tokens are not bound to the
MCP server; audience narrowing only via the proprietary
`urn:zitadel:iam:org:project:id:{id}:aud` scope, and every DCR client shares
one `aud`), CIMD is unreleased, and DCR is deprecated. Missing `iss` is not a
blocker: per the spec's table, a client proceeds when `iss` is absent and not
advertised. Keep an MCP-aware authorization server (ToolHive) in front of any
IdP; re-check when Zitadel merges CIMD (#12860), implements RFC 8707
(#12710) and bumps zitadel/oidc to v3.54.0+.

### Kind tests (2026-12-20): `iss` and delegation at ToolHive

Files: [`toolhive-spike/delegation/`](https://github.com/maxdaten-io/.home/tree/0694b26fbaab64d992e2c3b33585866f001f9c4e/docs/research/toolhive-spike/delegation).

- **RFC 9207:** ToolHive v0.81.0's authorization server neither advertises
  `authorization_response_iss_parameter_supported` nor sends `iss` (callback
  carried `code`, `scope`, `state`). Spec-compatible (clients proceed), not
  yet best practice. ToolHive validates `iss` only as a client of upstream
  IdPs (issue #7318); no server-side change found on `main`.

- **Delegation (RFC 8693) works:** a configured delegate client
  (`dispatcher-bot`, under
  `authServerConfig.inboundGrants.tokenExchange.delegateClients`; the
  top-level `delegateClients` is deprecated) exchanges a user's hub access
  token with `client_secret_basic` and receives
  `{sub: <user>, client_id: dispatcher-bot, act: {iss: <hub>, sub: dispatcher-bot}}`,
  no refresh token, lifetime capped to the subject token. Rejected as
  expected: foreign audience (`invalid_target`), wrong secret
  (`invalid_client`), a public DCR client (`invalid_grant`), an external
  token as subject without `trustedIssuers` (`invalid_request`).

- **Requirements found:** delegate clients need an `https` issuer at
  admission (the spike used a local TLS proxy) and a client secret of at
  least 32 characters.

- **Cedar:** the delegated token does not inherit upstream claims such as
  `groups` (they are bound to the original login), so group rules do not
  apply; write delegation rules on `act` or `client_id`. All of
  `context.claim_act.sub`, `principal.claim_act.sub` and
  `principal.claim_client_id` work: the bot acting for the user saw exactly
  its three permitted tools, the user herself kept her full set.

- **Audit:** the exchange is logged (`auth_server.token.exchange` with
  `client_id` and user), and every tool call made with the delegated token
  carries a top-level `delegation.chain` (`[{iss, sub: dispatcher-bot}]`).

- **CIMD with a real client document works.** Claude Code publishes
  `https://claude.ai/oauth/claude-code-client-metadata` (`application_type: native`, port-less loopback `redirect_uris`; the URL is in the local
  Claude Code 2.1.353 binary). Sending it as `client_id` with `cimd: {enabled: true}`, the hub fetched the document, accepted ephemeral loopback
  ports (`127.0.0.1:54321`, `localhost:7777`, RFC 8252), rejected redirects
  not in the document (foreign host, wrong path), and issued a token whose
  `client_id` is the metadata URL. No registration record is created.

- **Per-harness rules work, keyed on `thv_client_id`.** For normal logins
  Cedar's `claim_*` attributes come from the upstream token, so
  `claim_client_id` is the hub's upstream client, not the harness; the
  harness's own `client_id` is `principal.thv_client_id`. With
  `forbid … resource in Backend::"mcp-picnic" when { !(principal has thv_client_id && principal.thv_client_id == "<Claude Code CIMD URL>") … }`
  the same user got the Picnic tools through Claude Code (CIMD) and none
  through an unregistered DCR client; delegated bots were unaffected.
  Caveats: a CIMD `client_id` is public, so any local app could claim it,
  but the code can only reach the loopback redirect on the user's machine,
  so remote impersonation is blocked; tool-call audit events do not carry
  the harness `client_id` (auth-server events do).

What this means for event-triggered bots acting for a person: the
dispatcher becomes a delegate client and needs a **user** subject token.
For runs without a live session that means keeping a user's refresh token
(ToolHive documents "refresh tokens through token exchange") or using a
trusted external issuer whose token the dispatcher can obtain; neither was
tested. Bots acting as themselves keep using projected SA tokens.

Sources: [MCP authorization](https://modelcontextprotocol.io/specification/latest/basic/authorization),
[client-credentials extension](https://modelcontextprotocol.io/extensions/auth/oauth-client-credentials),
[Enterprise-Managed Authorization](https://modelcontextprotocol.io/extensions/auth/enterprise-managed-authorization),
[CIMD draft](https://datatracker.ietf.org/doc/draft-ietf-oauth-client-id-metadata-document/),
[ID-JAG draft](https://datatracker.ietf.org/doc/draft-ietf-oauth-identity-assertion-authz-grant/),
[WIMSE documents](https://datatracker.ietf.org/wg/wimse/documents/),
[OpenID AIIM CG](https://openid.net/cg/artificial-intelligence-identity-management-community-group/),
[ToolHive MCPExternalAuthConfig](https://docs.stacklok.com/toolhive/reference/crds/mcpexternalauthconfig),
[agentgateway backend authn](https://agentgateway.dev/docs/standalone/latest/configuration/security/backend-authn/),
[Zitadel token exchange](https://zitadel.com/docs/guides/integrate/token-exchange),
[Google auth manager](https://docs.cloud.google.com/iam/docs/auth-manager-overview),
[Anthropic WIF](https://platform.claude.com/docs/en/manage-claude/workload-identity-federation).

## Triggers without own code (2026-12-20)

The owner rejected the hand-rolled Pub/Sub → Cloud Run dispatcher (ADR-0003).
Options that need no own service, for both runtimes:

| Trigger | Runtime A: Kubernetes Job | Runtime B: Agent Runtime | Auth without stored secret | APIs to activate | Note |
|---|---|---|---|---|---|
| **n8n HTTP Request** (fed by Webhook, Gmail, GitHub, Schedule triggers) | **yes, verified on kind** | plausible: GET token from the GKE metadata server, POST `…/reasoningEngines/ID:query` | A: n8n's ServiceAccount token; B: Workload Identity via metadata server | A: none; B: `aiplatform` | n8n already runs; no core Kubernetes or Agent Engine node (community nodes unvetted) |
| Cloud Scheduler | no (the GKE DNS endpoint is not `*.googleapis.com`, so no OAuth token; inference) | yes, HTTP target with OAuth | Scheduler service agent | `cloudscheduler`, `aiplatform` | schedules only; n8n's Schedule Trigger covers it |
| Cloud Workflows (+ Eventarc) | yes (`gke.create_job`, needs the DNS control-plane endpoint) | yes (`http.post` with OAuth2) | workflow service account | `workflows`, `container` (+ `eventarc`) | tenant RBAC for a GSA in one namespace unverified; no native GitHub source |
| GitHub Actions | only with cluster credentials (not for a tenant) | yes via `google-github-actions/auth` WIF | WIF pool | `aiplatform`, `iamcredentials`, `sts` | GitHub events reach n8n anyway |
| Paperless-ngx workflows → n8n webhook | via n8n | via n8n | custom headers | none | triggers: document added/updated, scheduled |

### Kind test: n8n as trigger for runtime A

Files: [`toolhive-spike/n8n-trigger/`](https://github.com/maxdaten-io/.home/tree/0694b26fbaab64d992e2c3b33585866f001f9c4e/docs/research/toolhive-spike/n8n-trigger). n8n
with its own ServiceAccount and a Role allowing
only `create`/`get` on `batch/jobs`; workflow Webhook → Read/Write Files
(ServiceAccount token) → Extract From File → HTTP Request `POST https://kubernetes.default.svc/apis/batch/v1/namespaces/<ns>/jobs`, Job name
`run-<event id>`, event JSON in the Job's env.

- **Works end to end:** webhook → `201 Created` → the Job authenticated at
  the hub with its own projected token, saw exactly its two permitted tools,
  called both.
- **Dedupe:** the same event id again → `409 AlreadyExists`, no second run
  (holds until the Job's TTL deletes it).
- **TLS:** `NODE_EXTRA_CA_CERTS=/var/run/secrets/kubernetes.io/serviceaccount/ca.crt`
  is enough (no "Ignore SSL issues").
- **File access trap:** `N8N_RESTRICT_FILE_ACCESS_TO` must name the
  *resolved* path: `/var/run` is a symlink to `/run` in the n8n image, so
  `/var/run/secrets/…` is rejected ("Access to the file is not allowed");
  `/run/secrets/kubernetes.io/serviceaccount` works.
- **Privilege trap:** n8n cannot read Secrets or create Pods directly, but a
  Job can name any ServiceAccount and mount any Secret in the namespace. A
  `ValidatingAdmissionPolicy` matched on n8n's username fixes that. Verified
  (hardened after an automated security review): the bot Job passes; denied
  are another ServiceAccount, `automountServiceAccountToken` omitted or true,
  a projected token without audience `hub-bots` or valid longer than 1 h,
  Secret and hostPath volumes, `env.valueFrom`/`envFrom` in containers and
  init containers, ephemeral containers, images outside an allowlist,
  privileged containers or privilege escalation, host namespaces, pod labels
  beyond `role=bot`/`bot` and the Job controller's own (a label like
  `app=n8n` would hijack a Service), `manualSelector`, added capabilities or
  capabilities not dropped, root users, unconfined seccomp or AppArmor,
  sysctls and `hostPort` (a second security-review round). The
  policy is cluster-scoped, so it belongs to the platform (gitops); pair it
  with Pod Security `restricted` on the bot namespace (the spike pods would
  need securityContexts for that).
- **Not covered yet:** bot-trigger webhooks need authentication (n8n Webhook
  header/JWT auth, GitHub signature check), or every POST starts a run.
  Concurrency must stay below the pod quota
  (`N8N_CONCURRENCY_PRODUCTION_LIMIT`).

### n8n with Agent Runtime (runtime B)

Not testable on kind (no GKE metadata server, no Agent Runtime). From the
docs: n8n's Google credentials support only OAuth2 and service-account JSON
keys (no ADC/Workload Identity; issue #34675 closed). Keyless workaround with
core nodes: HTTP Request GET
`http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default/token`
(header `Metadata-Flavor: Google`), then HTTP Request POST
`https://LOCATION-aiplatform.googleapis.com/v1/projects/P/locations/L/reasoningEngines/ID:query`
(or `:streamQuery?alt=sse` with `{"class_method": "async_stream_query", "input": {"user_id": …, "message": …}}`) with that bearer. IAM: permission
`aiplatform.reasoningEngines.query` (custom role on the agent) for n8n's
Workload Identity principal. `:asyncQuery` is `v1beta1` and needs a GCS
bucket for input/output. With `N8N_SSRF_PROTECTION_ENABLED` on,
its default blocklist covers 169.254/16 and 10/8 (metadata server, Kubernetes
API). Whether the direct Workload Identity principal is accepted by Agent
Runtime is unverified.

Sources: [n8n 2.0 breaking changes](https://docs.n8n.io/2-0-breaking-changes/),
[n8n node env vars](https://docs.n8n.io/hosting/configuration/environment-variables/nodes/),
[GKE Workload Identity](https://docs.cloud.google.com/kubernetes-engine/docs/concepts/workload-identity),
[Agent Runtime ADK usage](https://docs.cloud.google.com/gemini/platform/scale/runtime/use-an-adk-agent),
[Cloud Scheduler HTTP auth](https://docs.cloud.google.com/scheduler/docs/http-target-auth),
[Workflows Kubernetes API](https://docs.cloud.google.com/workflows/docs/access-kubernetes-api),
[Paperless-ngx workflows](https://docs.paperless-ngx.com/usage/#workflows).

## Isolation

The runs execute model-chosen actions, so isolate them:

- gVisor (`runtimeClassName: gvisor`) is available on Autopilot by default;
  use it for bot Jobs.
- Dedicated bot namespace, its own ServiceAccounts, no Kubernetes API access
  beyond what a bot needs (`automountServiceAccountToken: false`, the hub
  token comes from the projected volume only).
- Egress NetworkPolicy: hub, Vertex, and the bot's target APIs.
- microVM isolation for untrusted multi-tenant code needs a Standard node
  pool or cluster: out of scope.

## Phases

1. **Hub first** (ToolHive plan, step 0–6): humans and the Picnic/Exa tools.
1. **One bot, one trigger:** e.g. "Paperless document added" or a GitHub
   label, end to end: relay/n8n → Pub/Sub → dispatcher → Job (`claude -p`,
   Vertex) → hub with projected token → write back. Bot rules in the hub.
1. **Dispatcher hardening:** dead-letter topic, dedupe by event id,
   concurrency cap, Job templates per bot in Git.
1. **Optional:** agentgateway as LLM gateway with per-bot token limits;
   agent-sandbox for untrusted code; Agent Registry for inventory.

## Open points

- GKE cluster JWKS reachability (`container.googleapis.com/…/jwks`) from
  the hub; otherwise API server JWKS (verified on kind).
- Claude model availability on Vertex `eu` vs europe-north1; Model Garden
  enablement.
- Dispatcher → GKE DNS endpoint with IAM + namespace-scoped RBAC (design
  only).
- Pub/Sub dead-letter configuration for push subscriptions.
- KEDA, warm pools and pod snapshots on Autopilot (not needed for the
  recommended design).
- Cost per run: a Job at 0.5 vCPU / 1 GiB for 5 min on spot is cents; LLM
  tokens dominate.
- How the dispatcher obtains a user subject token for delegated runs
  without a live session (stored refresh token vs trusted external issuer).
- ToolHive emitting RFC 9207 `iss` (SHOULD in the spec, expected to become
  MUST).
