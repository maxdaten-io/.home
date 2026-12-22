agentgateway changes for the bot path (applied with `kubectl patch` in the spike):

- `authn-bots` policy: add a provider
  `{issuer: https://kubernetes.default.svc.cluster.local, audiences: [hub-bots], jwks: {inline: <API server /openid/v1/jwks>}}`
  (on GKE: the cluster issuer and a remote JWKS).
- `tools` policy, extra allow expressions:
  `jwt.sub == "system:serviceaccount:agw:mail-bot" && mcp.tool.name == "picnic_search"`
  `jwt.sub == "system:serviceaccount:agw:mail-bot" && mcp.tool.target == "picnic" && mcp.tool.name == "picnic_get_cart"`
  (`mcp.target.name` does not match in authorization rules.)
