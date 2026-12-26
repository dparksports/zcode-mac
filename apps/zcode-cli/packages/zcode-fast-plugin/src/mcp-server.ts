import readline from "node:readline";
import { MCP_TOOL_DEFINITIONS, handleToolCall } from "./tools.js";

interface JsonRpcRequest {
  jsonrpc?: string;
  id?: string | number | null;
  method?: string;
  params?: Record<string, unknown>;
}

const PROTOCOL_VERSION = "2024-11-05";

function writeMessage(payload: Record<string, unknown>): void {
  process.stdout.write(`${JSON.stringify(payload)}\n`);
}

async function handleRequest(msg: JsonRpcRequest): Promise<void> {
  const { id, method, params } = msg;
  if (!method) return;

  if (method === "notifications/initialized" || method === "notifications/cancelled") {
    return;
  }

  if (method === "initialize") {
    writeMessage({
      jsonrpc: "2.0",
      id: id ?? null,
      result: {
        protocolVersion:
          typeof params?.protocolVersion === "string" ? params.protocolVersion : PROTOCOL_VERSION,
        capabilities: { tools: { listChanged: false } },
        serverInfo: { name: "zcode-fast", version: "0.1.0" },
      },
    });
    return;
  }

  if (method === "ping") {
    writeMessage({ jsonrpc: "2.0", id: id ?? null, result: {} });
    return;
  }

  if (method === "tools/list") {
    writeMessage({
      jsonrpc: "2.0",
      id: id ?? null,
      result: { tools: MCP_TOOL_DEFINITIONS },
    });
    return;
  }

  if (method === "tools/call") {
    const toolName = typeof params?.name === "string" ? params.name : "";
    const toolArgs =
      params?.arguments && typeof params.arguments === "object" && !Array.isArray(params.arguments)
        ? (params.arguments as Record<string, unknown>)
        : {};
    const result = await handleToolCall(toolName, toolArgs);
    writeMessage({ jsonrpc: "2.0", id: id ?? null, result });
    return;
  }

  if (id !== undefined) {
    writeMessage({
      jsonrpc: "2.0",
      id,
      error: { code: -32601, message: `Method not found: ${method}` },
    });
  }
}

const rl = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
rl.on("line", (line) => {
  const trimmed = line.trim();
  if (!trimmed) return;
  try {
    const parsed = JSON.parse(trimmed) as JsonRpcRequest;
    void handleRequest(parsed);
  } catch {
    writeMessage({
      jsonrpc: "2.0",
      id: null,
      error: { code: -32700, message: "Parse error" },
    });
  }
});
