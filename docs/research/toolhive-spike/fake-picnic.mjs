// Spike stand-in for mcp-picnic: same tool names, no Picnic account.
// Writes a "session" file on first start to test PVC persistence.
import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import fs from "node:fs";
const f = process.env.PICNIC_SESSION_FILE || "/data/session.json";
if (!fs.existsSync(f)) fs.writeFileSync(f, JSON.stringify({ created: new Date().toISOString() }));
const session = JSON.parse(fs.readFileSync(f, "utf8"));
const s = new McpServer({ name: "fake-picnic", version: "0.0.1" });
const text = (t) => ({ content: [{ type: "text", text: t }] });
for (const t of ["get_cart", "search", "add_to_cart", "clear_cart", "add_recipe_to_cart",
  "remove_recipe_from_cart", "set_delivery_slot", "cancel_delivery", "rate_delivery",
  "send_delivery_invoice_email", "get_payment_profile", "get_wallet_transactions",
  "get_wallet_transaction_details"])
  s.tool(`picnic_${t}`, `fake ${t}`, async () => text(`called picnic_${t}`));
s.tool("picnic_session_info", "session file creation time", async () => text(JSON.stringify(session)));
await s.connect(new StdioServerTransport());
