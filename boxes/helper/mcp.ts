/**
 * The device tools as an MCP server, over Streamable HTTP on the daemon's loopback address (`POST /mcp`).
 *
 * The server keeps no session: every POST carries one JSON-RPC message and is answered by itself. A tool call
 * may take minutes (a board that answers late, a flash), so its answer goes out as a Server-Sent Events stream
 * with a comment line now and then; a client that does not accept a stream gets plain JSON. Server-to-client
 * requests and the GET stream are not offered.
 */
import type { ServedTool } from "./tools.ts";

export const MCP_PATH = "/mcp";
/** The protocol versions this server speaks, newest first. */
export const MCP_PROTOCOL_VERSIONS = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"] as const;
/** How often a waiting tool call's stream gets a comment line, so the caller's HTTP client keeps waiting. */
export const MCP_KEEPALIVE_MS = 15_000;
/** The header in which the stdio bridge names the calling agent's working directory, URI-encoded. */
export const MCP_ROOT_HEADER = "x-boxes-root";

const PARSE_ERROR = -32_700;
const INVALID_REQUEST = -32_600;
const METHOD_NOT_FOUND = -32_601;
const INVALID_PARAMS = -32_602;

export interface McpEndpointDeps {
  /** The plugin's version, as the handshake names the server. */
  version: string;
  tools: ServedTool[];
  /** How the tools are meant to be used, told at the handshake. */
  rules: string[];
  /** Where a caller that names no working directory starts from. */
  root: string;
  keepaliveMs?: number;
}

interface RpcRequest {
  id?: unknown;
  method?: unknown;
  params?: unknown;
}

type RpcResponse =
  | { jsonrpc: "2.0"; id: unknown; result: unknown }
  | { jsonrpc: "2.0"; id: unknown; error: { code: number; message: string } };

const failure = (id: unknown, code: number, message: string): RpcResponse => ({
  jsonrpc: "2.0",
  id,
  error: { code, message },
});

const json = (body: unknown, status = 200): Response =>
  new Response(JSON.stringify(body), { status, headers: { "content-type": "application/json" } });

const record = (value: unknown): Record<string, unknown> | undefined =>
  typeof value === "object" && value !== null && !Array.isArray(value)
    ? (value as Record<string, unknown>)
    : undefined;

export class McpEndpoint {
  readonly #deps: McpEndpointDeps;

  constructor(deps: McpEndpointDeps) {
    this.#deps = deps;
  }

  async handle(request: Request): Promise<Response> {
    if (request.method !== "POST")
      return new Response("This MCP server answers POST only.", { status: 405, headers: { allow: "POST" } });
    let root = this.#deps.root;
    try {
      root = decodeURIComponent(request.headers.get(MCP_ROOT_HEADER) ?? "") || root;
    } catch {
      // Not what the bridge sends: the daemon's own root.
    }
    let body: unknown;
    try {
      body = await request.json();
    } catch {
      return json(failure(null, PARSE_ERROR, "The request body is not JSON."), 400);
    }
    if (Array.isArray(body)) {
      // A batch (MCP before 2025-06-18): answered together, as plain JSON.
      const answers: RpcResponse[] = [];
      for (const item of body) {
        const answer = await this.#answer(record(item), root, request.signal);
        if (answer) answers.push(answer);
      }
      return answers.length > 0 ? json(answers) : new Response(null, { status: 202 });
    }
    const message = record(body);
    const streams =
      message?.method === "tools/call" &&
      message.id !== undefined &&
      (request.headers.get("accept") ?? "").includes("text/event-stream");
    if (streams) return this.#stream(message, root, request.signal);
    const answer = await this.#answer(message, root, request.signal);
    return answer ? json(answer) : new Response(null, { status: 202 });
  }

  /** A tool call's answer as an event stream: comment lines while it works, then the one message. */
  #stream(message: RpcRequest, root: string, signal: AbortSignal): Response {
    const encoder = new TextEncoder();
    const gone = new AbortController();
    let timer: ReturnType<typeof setInterval> | undefined;
    const body = new ReadableStream<Uint8Array>({
      start: (controller) => {
        timer = setInterval(
          () => controller.enqueue(encoder.encode(": working\n\n")),
          this.#deps.keepaliveMs ?? MCP_KEEPALIVE_MS,
        );
        void this.#answer(message, root, AbortSignal.any([signal, gone.signal])).then((answer) => {
          clearInterval(timer);
          if (gone.signal.aborted) return;
          controller.enqueue(encoder.encode(`event: message\ndata: ${JSON.stringify(answer)}\n\n`));
          controller.close();
        });
      },
      // The caller went away: the call ends early where it can.
      cancel: () => {
        clearInterval(timer);
        gone.abort();
      },
    });
    return new Response(body, {
      headers: { "content-type": "text/event-stream", "cache-control": "no-cache" },
    });
  }

  /** The answer to one message; undefined for one that takes none (a notification, a response). */
  async #answer(
    message: RpcRequest | undefined,
    root: string,
    signal: AbortSignal,
  ): Promise<RpcResponse | undefined> {
    if (!message || typeof message.method !== "string")
      return message && "id" in message && !("result" in message) && !("error" in message)
        ? failure(message.id ?? null, INVALID_REQUEST, "A request needs a method.")
        : message
          ? undefined
          : failure(null, INVALID_REQUEST, "A message is a JSON object.");
    if (message.id === undefined || message.id === null) return undefined;
    const { id, method } = message;
    const params = record(message.params) ?? {};
    const result = (value: unknown): RpcResponse => ({ jsonrpc: "2.0", id, result: value });
    if (method === "ping") return result({});
    if (method === "initialize") {
      const asked = params.protocolVersion;
      const protocolVersion = (MCP_PROTOCOL_VERSIONS as readonly string[]).includes(asked as string)
        ? asked
        : MCP_PROTOCOL_VERSIONS[0];
      return result({
        protocolVersion,
        capabilities: { tools: {} },
        serverInfo: { name: "boxes", version: this.#deps.version },
        instructions: [
          "The user's ESP boards (field boxes reached over the internet): read them, control them, keep what is learned about them.",
          ...this.#deps.rules,
        ].join("\n"),
      });
    }
    if (method === "tools/list")
      return result({
        tools: this.#deps.tools.map((tool) => ({
          name: tool.name,
          description: tool.description,
          inputSchema: tool.parameters,
        })),
      });
    if (method === "tools/call") {
      const tool = this.#deps.tools.find((candidate) => candidate.name === params.name);
      if (!tool) return failure(id, INVALID_PARAMS, `Unknown tool: ${String(params.name)}`);
      const args = params.arguments === undefined ? {} : record(params.arguments);
      if (!args) return failure(id, INVALID_PARAMS, "A tool's arguments are a JSON object.");
      const outcome = await tool.call(args, { root, signal });
      return result({ content: [{ type: "text", text: outcome.output }], isError: !outcome.ok });
    }
    return failure(id, METHOD_NOT_FOUND, `This MCP server has no method "${method}".`);
  }
}
