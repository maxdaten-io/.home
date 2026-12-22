"""Spike client: DCR + PKCE login through the ToolHive embedded auth server,
then MCP calls through the vMCP. Stdlib only. Usage:

  client.py login <email> [state.json]     full login, saves tokens
  client.py refresh <state.json>           refresh-token grant with saved client
  client.py mcp <state.json>               tools/list + probe calls
  client.py register <redirect_uri>        DCR only, then authorize -> where does it redirect?
"""

import base64, hashlib, html.parser, http.client, json, os, secrets, socket, ssl, sys
import urllib.parse as up

BASE = os.environ.get("HUB_BASE", "http://localhost:4483")
MOCK_HOST = "mock-oidc.spike.svc.cluster.local"
CA = os.path.join(os.path.dirname(__file__), "secrets", "ca.crt")

# Resolve the in-cluster mock IdP host to the local port-forward.
_orig = socket.getaddrinfo
socket.getaddrinfo = lambda h, *a, **k: _orig("127.0.0.1" if h == MOCK_HOST else h, *a, **k)
CTX = ssl.create_default_context(cafile=CA)
CTX.verify_flags &= ~ssl.VERIFY_X509_STRICT  # spike cert lacks AKI


JAR = {}  # netloc -> {cookie name: value}; flags ignored, like a lenient browser


def req(method, url, body=None, headers=None):
    u = up.urlsplit(url)
    if u.scheme == "https":
        c = http.client.HTTPSConnection(u.hostname, u.port or 443, context=CTX, timeout=30)
    else:
        c = http.client.HTTPConnection(u.hostname, u.port or 80, timeout=30)
    path = u.path + ("?" + u.query if u.query else "")
    headers = dict(headers or {})
    if JAR.get(u.netloc):
        headers["Cookie"] = "; ".join(f"{k}={v}" for k, v in JAR[u.netloc].items())
    c.request(method, path, body=body, headers=headers)
    r = c.getresponse()
    data = r.read()
    for k, v in r.getheaders():
        if k.lower() == "set-cookie":
            name, _, rest = v.partition("=")
            JAR.setdefault(u.netloc, {})[name.strip()] = rest.split(";", 1)[0]
    return r.status, {k.lower(): v for k, v in r.getheaders()}, data


def form(d):
    return up.urlencode(d), {"Content-Type": "application/x-www-form-urlencoded"}


def register(redirect):
    meta = {
        "client_name": "spike",
        "redirect_uris": [redirect],
        "grant_types": ["authorization_code", "refresh_token"],
        "response_types": ["code"],
        "token_endpoint_auth_method": "none",
    }
    s, _, d = req("POST", BASE + "/oauth/register", json.dumps(meta), {"Content-Type": "application/json"})
    return s, json.loads(d or b"{}")


class Forms(html.parser.HTMLParser):
    def __init__(self):
        super().__init__()
        self.forms, self.cur = [], None

    def handle_starttag(self, tag, a):
        a = dict(a)
        if tag == "form":
            self.cur = {"action": a.get("action"), "method": a.get("method", "get"), "fields": {}, "buttons": []}
            self.forms.append(self.cur)
        elif tag in ("input", "button") and self.cur is not None:
            if a.get("type") == "submit" or tag == "button":
                self.cur["buttons"].append((a.get("name"), a.get("value")))
            elif a.get("name"):
                self.cur["fields"][a["name"]] = a.get("value", "")


def login(email, statefile):
    redirect = os.environ.get("REDIRECT", "http://127.0.0.1:33418/callback")
    if os.environ.get("CLIENT_ID"):  # CIMD: the client_id is the metadata URL, no registration
        client = {"client_id": os.environ["CLIENT_ID"]}
        print("CIMD client_id", client["client_id"])
    else:
        s, client = register(redirect)
        print("DCR", s, client.get("client_id"))
    verifier = secrets.token_urlsafe(48)
    challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).rstrip(b"=").decode()
    state = secrets.token_urlsafe(12)
    q = up.urlencode({
        "response_type": "code", "client_id": client["client_id"], "redirect_uri": redirect,
        "code_challenge": challenge, "code_challenge_method": "S256", "state": state,
        "scope": "openid email profile offline_access", "resource": os.environ.get("RES", BASE),
    })
    url, steps = BASE + "/oauth/authorize?" + q, 0
    while steps < 12:
        steps += 1
        s, h, d = req("GET", url)
        host = up.urlsplit(url).netloc
        print(f"  {steps}. GET {host}{up.urlsplit(url).path} -> {s}")
        if s in (301, 302, 303, 307):
            loc = up.urljoin(url, h["location"])
            if loc.startswith(redirect):
                params = dict(up.parse_qsl(up.urlsplit(loc).query))
                if "error" in params:
                    print("  authorize error:", params)
                    return None
                assert params["state"] == state
                code = params["code"]
                break
            url = loc
            continue
        if s == 200 and b"<form" in d:
            p = Forms(); p.feed(d.decode("utf-8", "replace"))
            f = p.forms[0]
            fields = dict(f["fields"])
            if "username" in d.decode() and "claims" in d.decode():
                fields["username"] = email  # mock IdP login page
                fields["claims"] = os.environ.get("CLAIMS", "")
            name, val = (f["buttons"] or [(None, None)])[0]
            for n, v in f["buttons"]:  # prefer an approve/allow button
                if v and any(k in v.lower() for k in ("approve", "allow", "accept", "yes")):
                    name, val = n, v
            if name:
                fields[name] = val or ""
            action = up.urljoin(url, f["action"] or url)
            body, hd = form(fields)
            au = up.urlsplit(action)
            hd["Origin"] = f"{au.scheme}://{au.netloc}"  # browsers send it on form posts
            s, h, d = req("POST", action, body, hd)
            print(f"     POST {up.urlsplit(action).netloc}{up.urlsplit(action).path} fields={sorted(fields)} -> {s}")
            if s in (301, 302, 303, 307):
                loc = up.urljoin(action, h["location"])
                if loc.startswith(redirect):
                    params = dict(up.parse_qsl(up.urlsplit(loc).query))
                    if "error" in params:
                        print("  authorize error:", params)
                        return None
                    code = params["code"]
                    break
                url = loc
                continue
            print("  unexpected:", d[:300])
            return None
        print("  unexpected:", s, d[:300])
        return None
    body, hd = form({
        "grant_type": "authorization_code", "code": code, "redirect_uri": redirect,
        "client_id": client["client_id"], "code_verifier": verifier, "resource": os.environ.get("RES", BASE),
    })
    s, _, d = req("POST", BASE + "/oauth/token", body, hd)
    tok = json.loads(d)
    print("token", s, {k: (v if k in ("token_type", "expires_in", "scope") else "…") for k, v in tok.items()})
    if s != 200:
        print(tok)
        return None
    claims = json.loads(base64.urlsafe_b64decode(tok["access_token"].split(".")[1] + "=="))
    print("access token claims:", {k: claims.get(k) for k in ("iss", "aud", "sub", "email", "client_id", "scope")})
    json.dump({"client_id": client["client_id"], **tok}, open(statefile, "w"))
    return tok


def refresh(statefile):
    st = json.load(open(statefile))
    body, hd = form({"grant_type": "refresh_token", "refresh_token": st["refresh_token"],
                     "client_id": st["client_id"], "resource": os.environ.get("RES", BASE)})
    s, _, d = req("POST", BASE + "/oauth/token", body, hd)
    tok = json.loads(d)
    print("refresh", s, "ok" if s == 200 else tok)
    if s == 200:
        st.update(tok); json.dump(st, open(statefile, "w"))
    return s


def rpc(token, sid, i, method, params=None):
    h = {"Authorization": f"Bearer {token}", "Content-Type": "application/json",
         "Accept": "application/json, text/event-stream", "MCP-Protocol-Version": "2025-06-18"}
    if sid:
        h["Mcp-Session-Id"] = sid
    msg = {"jsonrpc": "2.0", "method": method}
    if i is not None:
        msg["id"] = i
    if params is not None:
        msg["params"] = params
    s, hh, d = req("POST", BASE + "/mcp", json.dumps(msg), h)
    txt = d.decode("utf-8", "replace")
    if "text/event-stream" in hh.get("content-type", ""):
        datas = [l[5:].strip() for l in txt.splitlines() if l.startswith("data:")]
        txt = datas[-1] if datas else ""
    try:
        body = json.loads(txt) if txt else None
    except ValueError:
        body = txt[:300]
    return s, hh.get("mcp-session-id", sid), body


def mcp(statefile):
    tok = json.load(open(statefile))["access_token"]
    s, sid, b = rpc(tok, None, 1, "initialize", {"protocolVersion": "2025-06-18", "capabilities": {},
                                                 "clientInfo": {"name": "spike", "version": "0"}})
    print("initialize", s, (b or {}).get("error") if isinstance(b, dict) else b)
    if s != 200:
        return
    rpc(tok, sid, None, "notifications/initialized")
    s, sid, b = rpc(tok, sid, 2, "tools/list")
    names = sorted(t["name"] for t in (b.get("result") or {}).get("tools", [])) if isinstance(b, dict) else []
    print("tools/list", s, len(names), "tools")
    picnic = [n for n in names if "picnic" in n]
    print("  picnic tools visible:", picnic)
    print("  non-picnic:", [n for n in names if "picnic" not in n][:5], "…")
    for i, t in enumerate(["picnic_get_cart", "picnic_session_info", "picnic_clear_cart", "picnic_get_wallet_transactions"], 10):
        s, sid, b = rpc(tok, sid, i, "tools/call", {"name": t, "arguments": {}})
        res = b.get("result") if isinstance(b, dict) else None
        err = b.get("error") if isinstance(b, dict) else b
        out = res and ("isError" if res.get("isError") else "ok") + ": " + json.dumps(res.get("content", ""))[:90]
        print(f"  call {t}: http {s} ->", out or err)


if __name__ == "__main__":
    cmd = sys.argv[1]
    if cmd == "login":
        login(sys.argv[2], sys.argv[3] if len(sys.argv) > 3 else "state.json")
    elif cmd == "refresh":
        refresh(sys.argv[2])
    elif cmd == "mcp":
        mcp(sys.argv[2])
    elif cmd == "register":
        redirect = sys.argv[2]
        s, c = register(redirect)
        print("DCR", s, c.get("client_id") or c)
        if s in (200, 201):
            v = secrets.token_urlsafe(48)
            ch = base64.urlsafe_b64encode(hashlib.sha256(v.encode()).digest()).rstrip(b"=").decode()
            q = up.urlencode({"response_type": "code", "client_id": c["client_id"], "redirect_uri": redirect,
                              "code_challenge": ch, "code_challenge_method": "S256", "state": secrets.token_urlsafe(12),
                              "scope": "openid email", "resource": BASE})
            s, h, d = req("GET", BASE + "/oauth/authorize?" + q)
            loc = h.get("location") or ""; print("authorize", s, "->", up.urlsplit(loc).netloc + up.urlsplit(loc).path, dict(up.parse_qsl(up.urlsplit(loc).query)).get("error_description", "") or ("(consent page)" if s == 200 else ""))
