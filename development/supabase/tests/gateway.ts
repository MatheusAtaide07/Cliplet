// A stand-in for the Supabase API gateway, for tests: forwards /rest/v1 to a real PostgREST and
// emulates the few Storage calls the apps use.
import postgres from "npm:postgres@3";

const PORT = Number(Deno.env.get("GATEWAY_PORT"));
const REST = Deno.env.get("POSTGREST_URL")!;
const PUBLISHABLE = "sb_publishable_test";
const SECRET = "sb_secret_test";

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

// ── Storage ── errors are HTTP 400 with the real status inside, like Supabase's
const objects = new Map<string, Uint8Array>();
let maxObject = 50 * 1024 * 1024;

async function storage(req: Request, path: string, isSecret: boolean): Promise<Response> {
  const fail = (status: number, error: string, message: string) =>
    Response.json({ statusCode: String(status), error, message }, { status: status === 413 ? 413 : 400 });
  if (!isSecret) return fail(403, "Unauthorized", "new row violates row-level security policy");
  const m = path.match(/^\/(bucket|object)\/([^/]+)(?:\/(.+))?$/);
  if (!m) return fail(404, "not_found", "not emulated");
  const [, what, bucket, name] = m;
  const [found] = await sql`select id, name, public from storage.buckets where id = ${bucket}`;
  if (!found) return fail(404, "Bucket not found", "Bucket not found");
  if (what === "bucket") return Response.json(found);
  const key = `${bucket}/${decodeURIComponent(name)}`;
  if (req.method === "POST") {
    const body = new Uint8Array(await req.arrayBuffer());
    if (body.length > maxObject) return fail(413, "Payload too large", "The object exceeded the maximum allowed size");
    if (objects.has(key) && req.headers.get("x-upsert") !== "true") return fail(409, "Duplicate", "The resource already exists");
    objects.set(key, body);
    return Response.json({ Key: key });
  }
  const object = objects.get(key);
  if (!object) return fail(404, "not_found", "Object not found");
  if (req.method === "DELETE") {
    objects.delete(key);
    return Response.json({ message: "Successfully deleted" });
  }
  return new Response(object.slice().buffer);
}

Deno.serve({ port: PORT, hostname: "127.0.0.1", onListen: () => console.log("gateway ready") }, async (req) => {
  const url = new URL(req.url);
  const p = url.pathname;

  // Test hooks (not part of Supabase).
  if (p === "/__sql") return Response.json(await sql.unsafe(await req.text()));
  if (p === "/__objects") {
    if (req.method === "PUT") objects.set(url.searchParams.get("name")!, new Uint8Array(await req.arrayBuffer()));
    if (req.method === "DELETE") objects.clear();
    if (url.searchParams.has("max")) maxObject = Number(url.searchParams.get("max"));
    return Response.json([...objects.keys()].sort());
  }

  const key = req.headers.get("apikey");
  if (key !== PUBLISHABLE && key !== SECRET) {
    return Response.json({ message: "Invalid API key" }, { status: 401 });
  }
  // The new keys aren't JWTs, so they must only be sent as apikey.
  if (req.headers.has("authorization")) return Response.json({ message: "Invalid JWT" }, { status: 401 });
  if (p.startsWith("/rest/v1/")) {
    const headers = new Headers(req.headers);
    headers.delete("host");
    if (key === SECRET) headers.set("authorization", `Bearer ${SERVICE_JWT}`);
    return await fetch(REST + p.slice("/rest/v1".length) + url.search, {
      method: req.method, headers,
      body: req.method === "GET" || req.method === "HEAD" ? undefined : await req.arrayBuffer(),
    });
  }
  if (p.startsWith("/storage/v1/")) return await storage(req, p.slice("/storage/v1".length), key === SECRET);
  return new Response("not found", { status: 404 });
});
