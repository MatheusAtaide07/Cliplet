// A stand-in for the Supabase API gateway, for tests: forwards /rest/v1 to a real PostgREST,
// runs the real "media" Edge Function, and emulates the few Storage and Realtime calls used.
import postgres from "npm:postgres@3";
import { handler as media } from "../functions/media/index.ts";

const PORT = Number(Deno.env.get("GATEWAY_PORT"));
const REST = Deno.env.get("POSTGREST_URL")!;
const PUBLISHABLE = "sb_publishable_test";
const SECRET = "sb_secret_test";
Deno.env.set("SUPABASE_URL", `http://127.0.0.1:${PORT}`);
Deno.env.set("SUPABASE_SECRET_KEYS", JSON.stringify({ default: SECRET }));

const sql = postgres({
  host: Deno.env.get("PGHOST")!, port: Number(Deno.env.get("PGPORT")),
  user: "postgres", database: "postgres", onnotice: () => {},
});

const b64 = (b: Uint8Array) =>
  btoa(String.fromCharCode(...b)).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
async function serviceJwt() {
  const enc = new TextEncoder();
  const head = b64(enc.encode(JSON.stringify({ alg: "HS256", typ: "JWT" })));
  const body = b64(enc.encode(JSON.stringify({ role: "service_role" })));
  const key = await crypto.subtle.importKey("raw", enc.encode(Deno.env.get("JWT_SECRET")!),
    { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  const sig = new Uint8Array(await crypto.subtle.sign("HMAC", key, enc.encode(`${head}.${body}`)));
  return `${head}.${body}.${b64(sig)}`;
}
const SERVICE_JWT = await serviceJwt();

// ── Storage ──
const objects = new Map<string, Uint8Array>();
const tokens = new Map<string, string>(); // token -> "put|get <bucket/path>"

async function storage(req: Request, path: string, url: URL, isSecret: boolean): Promise<Response> {
  const fail = (status: number, message: string) =>
    Response.json({ statusCode: String(status), error: message, message }, { status });
  const sign = path.match(/^\/object\/(upload\/)?sign\/(.+)$/);
  if (sign) {
    const [, upload, name] = sign;
    const grant = `${upload ? "put" : "get"} ${name}`;
    if (req.method === "POST") {
      if (!isSecret) return fail(403, "secret key required");
      if (!upload && !objects.has(name)) return fail(404, "Object not found");
      const token = crypto.randomUUID();
      tokens.set(token, grant);
      const link = `/object/${upload ?? ""}sign/${name}?token=${token}`;
      return Response.json(upload ? { url: link, token } : { signedURL: link });
    }
    if (tokens.get(url.searchParams.get("token") ?? "") !== grant) return fail(400, "bad token");
    if (req.method === "PUT") {
      objects.set(name, new Uint8Array(await req.arrayBuffer()));
      return Response.json({ Key: name });
    }
    return new Response(objects.get(name)!.slice().buffer);
  }
  const bucket = path.match(/^\/object\/([^/]+)$/);
  if (bucket && req.method === "DELETE" && isSecret) {
    const { prefixes } = await req.json();
    for (const p of prefixes) objects.delete(`${bucket[1]}/${p}`);
    return Response.json(prefixes.map((name: string) => ({ name })));
  }
  return fail(404, "not emulated");
}

// ── Realtime (protocol 1.0.0) ──
const joined = new Map<WebSocket, Set<string>>();
await sql.listen("realtime", (raw) => {
  const m = JSON.parse(raw);
  if (m.private) return;
  for (const [ws, topics] of joined) {
    if (ws.readyState !== WebSocket.OPEN || !topics.has(`realtime:${m.topic}`)) continue;
    ws.send(JSON.stringify({
      topic: `realtime:${m.topic}`, event: "broadcast", ref: null,
      payload: { event: m.event, payload: m.payload, type: "broadcast" },
    }));
  }
});
function realtime(req: Request): Response {
  const { socket, response } = Deno.upgradeWebSocket(req);
  joined.set(socket, new Set());
  socket.onclose = () => joined.delete(socket);
  socket.onmessage = (e) => {
    const m = JSON.parse(e.data);
    if (m.event === "phx_join" && m.payload?.config?.private === false) joined.get(socket)!.add(m.topic);
    socket.send(JSON.stringify({
      topic: m.topic, event: "phx_reply", ref: m.ref, payload: { status: "ok", response: {} },
    }));
  };
  return response;
}

Deno.serve({ port: PORT, hostname: "127.0.0.1", onListen: () => console.log("gateway ready") }, async (req) => {
  const url = new URL(req.url);
  const p = url.pathname;

  // Test hooks (not part of Supabase).
  if (p === "/__sql") return Response.json(await sql.unsafe(await req.text()));
  if (p === "/__objects") {
    return Response.json([...objects].map(([name, b]) => ({ name, size: b.length, head: b64(b.slice(0, 64)) })));
  }

  if (p.startsWith("/storage/v1/object/") && url.searchParams.has("token")) {
    return await storage(req, p.slice("/storage/v1".length), url, false);
  }
  const key = req.headers.get("apikey") ?? url.searchParams.get("apikey");
  if (key !== PUBLISHABLE && key !== SECRET) {
    return Response.json({ message: "Invalid API key" }, { status: 401 });
  }
  if (p.startsWith("/rest/v1/")) {
    const headers = new Headers(req.headers);
    headers.delete("authorization");
    headers.delete("host");
    if (key === SECRET) headers.set("authorization", `Bearer ${SERVICE_JWT}`);
    return await fetch(REST + p.slice("/rest/v1".length) + url.search, {
      method: req.method, headers,
      body: req.method === "GET" || req.method === "HEAD" ? undefined : await req.arrayBuffer(),
    });
  }
  if (p === "/functions/v1/media") return await media(req);
  if (p.startsWith("/storage/v1/")) return await storage(req, p.slice("/storage/v1".length), url, key === SECRET);
  if (p === "/realtime/v1/websocket") return realtime(req);
  return new Response("not found", { status: 404 });
});
