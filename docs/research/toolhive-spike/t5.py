import json, sys
sys.path.insert(0, ".")
import client as c
bot = json.load(open("n8n-bot.json"))["access_token"]
human = json.load(open("alice.json"))["access_token"]
s, cl = c.register("http://127.0.0.1:33418/callback"); cid = cl["client_id"]
for label, subj, typ in (("bot token (external issuer)", bot, "urn:ietf:params:oauth:token-type:jwt"),
                         ("bot token as access_token type", bot, "urn:ietf:params:oauth:token-type:access_token"),
                         ("hub's own access token", human, "urn:ietf:params:oauth:token-type:access_token")):
    body, hd = c.form({"grant_type": "urn:ietf:params:oauth:grant-type:token-exchange", "client_id": cid,
                       "subject_token": subj, "subject_token_type": typ, "resource": "http://localhost:4483/mcp"})
    s, _, d = c.req("POST", c.BASE + "/oauth/token", body, hd)
    j = json.loads(d or b"{}")
    print(f"{label}: {s}", j.get("error"), (j.get("error_description") or "")[:160], "issued" if "access_token" in j else "")
