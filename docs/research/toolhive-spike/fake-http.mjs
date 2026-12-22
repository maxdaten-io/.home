// One-tool MCP server over streamable HTTP (stateless), for the in-cluster http:// entry test.
import http from "node:http";
import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { StreamableHTTPServerTransport } from "@modelcontextprotocol/sdk/server/streamableHttp.js";
http.createServer(async (req, res) => {
  if (req.url !== "/mcp") { res.writeHead(404).end(); return; }
  const k = req.headers["x-api-key"]; console.log(`x-api-key: ${k ? "present, ends " + k.slice(-4) : "absent"}`);
  const s = new McpServer({ name: process.env.NAME || "fake-http", version: "0.0.1" });
  for (const t of (process.env.TOOLS || "httpfake_ping").split(","))
    s.tool(t, `fake ${t}`, async () => ({ content: [{ type: "text", text: `called ${t}` }] }));
  const t = new StreamableHTTPServerTransport({ sessionIdGenerator: undefined });
  res.on("close", () => { t.close(); s.close(); });
  await s.connect(t);
  let body = ""; req.on("data", (c) => (body += c));
  req.on("end", () => t.handleRequest(req, res, body ? JSON.parse(body) : undefined));
}).listen(8080);
