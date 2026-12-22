import base64, json, os, sys
sys.path.insert(0, ".")
import client as c
B = c.BASE; RES = f"{B}/mcp"
dec = lambda t: json.loads(base64.urlsafe_b64decode(t.split(".")[1] + "=="))
os.environ["CLAIMS"] = '{"groups":["owner"]}'; os.environ["RES"] = RES
tok = c.login("alice@example.com", "alice-te.json")["access_token"]
print("alice token:", {k: dec(tok).get(k) for k in ("iss", "sub", "aud", "client_id", "act")})
secret = open("secrets/dispatcher").read()
def exchange(label, subject, basic=None, extra=None):
    body = {"grant_type": "urn:ietf:params:oauth:grant-type:token-exchange", "subject_token": subject,
            "subject_token_type": "urn:ietf:params:oauth:token-type:access_token", "audience": RES, "scope": "openid"}
    body.update(extra or {})
    data, hd = c.form(body)
    if basic: hd["Authorization"] = "Basic " + base64.b64encode(basic.encode()).decode()
    s, _, d = c.req("POST", B + "/oauth/token", data, hd)
    j = json.loads(d or b"{}")
    if "access_token" in j:
        cl = dec(j["access_token"]); print(f"{label}: {s} issued", {k: cl.get(k) for k in ("sub", "aud", "client_id", "act", "exp")}, "refresh" if "refresh_token" in j else "no-refresh")
        return j["access_token"]
    print(f"{label}: {s} {j.get('error')} - {(j.get('error_description') or '')[:150]}")
delegated = exchange("dispatcher-bot exchanges alice", tok, basic=f"dispatcher-bot:{secret}")
exchange("dispatcher-bot, foreign audience", tok, basic=f"dispatcher-bot:{secret}", extra={"audience": "https://evil.example.com/mcp"})
exchange("dispatcher-bot, wrong secret", tok, basic="dispatcher-bot:" + "x" * 48)
s, pub = c.register("http://127.0.0.1:33418/callback")
exchange("public DCR client exchanges alice", tok, extra={"client_id": pub["client_id"]})
bot = json.load(open("n8n-bot.json"))["access_token"] if os.path.exists("n8n-bot.json") else None
if bot: exchange("dispatcher-bot with external bot token as subject", bot, basic=f"dispatcher-bot:{secret}")
if delegated:
    json.dump({"access_token": delegated}, open("delegated.json", "w"))
    c.mcp("delegated.json")
