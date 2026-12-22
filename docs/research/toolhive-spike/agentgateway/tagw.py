"""Tokens straight from the mock IdP (what a harness would hold with agentgateway), then MCP via the gateway."""
import base64, hashlib, json, secrets, sys
import urllib.parse as up
sys.path.insert(0, ".")
import client as c
M = f"https://{c.MOCK_HOST}:8080"
REDIR = "http://127.0.0.1:33418/callback"

def human(user, groups):
    v = secrets.token_urlsafe(48); ch = base64.urlsafe_b64encode(hashlib.sha256(v.encode()).digest()).rstrip(b"=").decode()
    q = up.urlencode({"response_type": "code", "client_id": "harness", "redirect_uri": REDIR, "scope": "openid email",
                      "state": secrets.token_urlsafe(12), "code_challenge": ch, "code_challenge_method": "S256"})
    url = f"{M}/default/authorize?{q}"
    body, hd = c.form({"username": user, "claims": json.dumps({"groups": groups}) if groups else ""})
    hd["Origin"] = M
    s, h, _ = c.req("POST", url, body, hd)
    code = dict(up.parse_qsl(up.urlsplit(h["location"]).query))["code"]
    body, hd = c.form({"grant_type": "authorization_code", "code": code, "redirect_uri": REDIR, "client_id": "harness", "code_verifier": v})
    return json.loads(c.req("POST", f"{M}/default/token", body, hd)[2])["access_token"]

def bot(name):
    body, hd = c.form({"grant_type": "client_credentials", "client_id": name, "client_secret": "x", "scope": "mcp"})
    return json.loads(c.req("POST", f"{M}/bots/token", body, hd)[2])["access_token"]

def probe(label, tok, path):
    c.BASE = "http://localhost:4490"
    import client
    orig = client.req
    def req(method, url, body=None, headers=None):
        return orig(method, url.replace("/mcp", path) if url.endswith("/mcp") else url, body, headers)
    client.req = req
    s, sid, b = c.rpc(tok, None, 1, "initialize", {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "agw", "version": "0"}})
    if s != 200:
        print(f"== {label} {path}: initialize {s} {b}"); client.req = orig; return
    c.rpc(tok, sid, None, "notifications/initialized")
    tools = sorted(t["name"] for t in (c.rpc(tok, sid, 2, "tools/list")[2].get("result") or {}).get("tools", []))
    out = []
    for i, t in enumerate(["picnic_picnic_clear_cart", "picnic_picnic_cancel_delivery", "picnic_picnic_search", "other_other_ping"], 10):
        s2, _, r = c.rpc(tok, sid, i, "tools/call", {"name": t, "arguments": {}})
        out.append(f"{t}={'ok' if isinstance(r, dict) and r.get('result') and not r['result'].get('isError') else (s2, (r.get('error') or r.get('result')) if isinstance(r, dict) else r)}")
    print(f"== {label} {path}: tools/list {tools}\n   " + "\n   ".join(out))
    client.req = orig

probe("alice[owner]", human("alice@example.com", ["owner"]), "/mcp")
probe("bob[family]", human("bob@example.com", ["family"]), "/mcp")
probe("carol[]", human("carol@example.com", []), "/mcp")
probe("n8n-bot", bot("n8n-bot"), "/bots")
probe("other-bot", bot("other-bot"), "/bots")
probe("n8n-bot on human route", bot("n8n-bot"), "/mcp")
probe("alice on bot route", human("alice@example.com", ["owner"]), "/bots")
