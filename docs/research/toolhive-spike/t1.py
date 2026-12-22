import json, subprocess, sys, threading, time
sys.path.insert(0, ".")
import client as c
tok = json.load(open("owner.json"))["access_token"]
s, sid, b = c.rpc(tok, None, 1, "initialize", {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "t1", "version": "0"}})
print("init", s, "caps:", json.dumps((b.get("result") or {}).get("capabilities", {})))
c.rpc(tok, sid, None, "notifications/initialized")
n = lambda: len(((c.rpc(tok, sid, 9, "tools/list")[2] or {}).get("result") or {}).get("tools", []))
print("before:", n())
# listen on the GET SSE stream for server notifications
import http.client
events = []
def listen():
    con = http.client.HTTPConnection("localhost", 4483, timeout=70)
    con.request("GET", "/mcp", headers={"Authorization": f"Bearer {tok}", "Mcp-Session-Id": sid,
                                         "Accept": "text/event-stream", "MCP-Protocol-Version": "2025-06-18"})
    r = con.getresponse(); events.append(f"GET status {r.status}")
    try:
        while True:
            line = r.fp.readline()
            if not line: break
            if line.startswith(b"data:"): events.append(line.decode().strip()[:160])
    except Exception as e: events.append(f"stream end: {type(e).__name__}")
threading.Thread(target=listen, daemon=True).start()
time.sleep(2)
subprocess.run(["kubectl", "-n", "spike", "apply", "-f", "m/deepwiki.yaml"], check=True, capture_output=True)
for t in (20, 40, 60):
    time.sleep(20)
    print(f"after {t}s same session:", n())
print("SSE events:", events)
