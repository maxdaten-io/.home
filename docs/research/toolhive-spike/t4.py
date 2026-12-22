import base64, json, sys
sys.path.insert(0, ".")
import client as c
c.BASE = "http://localhost:4484"
for bot in ("n8n-bot", "other-bot"):
    body, hd = c.form({"grant_type": "client_credentials", "client_id": bot, "client_secret": "x", "scope": "mcp"})
    s, _, d = c.req("POST", f"https://{c.MOCK_HOST}:8080/bots/token", body, hd)
    tok = json.loads(d)["access_token"]
    cl = json.loads(base64.urlsafe_b64decode(tok.split(".")[1] + "=="))
    print(f"== {bot}: token {s}, iss={cl['iss']} sub={cl['sub']} aud={cl['aud']}")
    json.dump({"access_token": tok}, open(f"{bot}.json", "w"))
    c.mcp(f"{bot}.json")
# a human token from the other issuer must be rejected here
print("== human hub token at hub-bots:"); c.mcp("alice.json")
