// Edge Function "media": the only way into the private `clipboard-media` bucket.
//
// Runs with the project's secret key. Every call must carry a paired, non-revoked device's token
// in `x-device-token`. Files are encrypted on the device, so this function never sees content.
//
//   POST { "action": "upload_url",   "entry_id": "<uuid>" } -> { "path": "/storage/v1/..." }
//   POST { "action": "download_url", "entry_id": "<uuid>" } -> { "path": "/storage/v1/..." }
//   POST { "action": "gc" }                                 -> { "deleted": <n> }
//
// Paths are relative to the project URL: the device already knows it.
import { createClient, type SupabaseClient } from "npm:@supabase/supabase-js@2";

const BUCKET = "clipboard-media";
const DOWNLOAD_SECONDS = 120;
const GC_BATCH = 100;
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;

class HttpError extends Error {
  constructor(readonly status: number, message: string) {
    super(message);
  }
}

function secretKey(): string {
  const named = Deno.env.get("SUPABASE_SECRET_KEYS");
  if (named) {
    const keys = JSON.parse(named) as Record<string, string>;
    const key = keys["default"] ?? Object.values(keys)[0];
    if (key) return key;
  }
  const legacy = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (!legacy) throw new Error("no secret key in the environment");
  return legacy;
}

async function requireDevice(db: SupabaseClient, token: string | null): Promise<void> {
  if (token) {
    const digest = new Uint8Array(
      await crypto.subtle.digest("SHA-256", new TextEncoder().encode(token)),
    );
    const hash = "\\x" + Array.from(digest, (b) => b.toString(16).padStart(2, "0")).join("");
    const { data, error } = await db.from("devices").select("id")
      .eq("token_hash", hash).is("revoked_at", null).maybeSingle();
    if (error) throw error;
    if (data) return;
  }
  throw new HttpError(401, "device not authorized");
}

function pathOf(url: string): string {
  const u = new URL(url);
  return u.pathname + u.search;
}

async function findEntry(db: SupabaseClient, id: string) {
  const { data, error } = await db.from("entries").select("storage_path, deleted_at")
    .eq("id", id).maybeSingle();
  if (error) throw error;
  return data as { storage_path: string | null; deleted_at: string | null } | null;
}

async function uploadUrl(db: SupabaseClient, id: string) {
  // The file goes up before the row, so a row means the upload already finished (or the entry
  // was deleted): never hand out a URL that could overwrite it.
  if (await findEntry(db, id)) throw new HttpError(409, "entry already exists");
  const { data, error } = await db.storage.from(BUCKET)
    .createSignedUploadUrl(`media/${id}`, { upsert: true }); // a retry replaces a partial upload
  if (error) throw error;
  return { path: pathOf(data.signedUrl) };
}

async function downloadUrl(db: SupabaseClient, id: string) {
  const entry = await findEntry(db, id);
  if (!entry || entry.deleted_at || !entry.storage_path) throw new HttpError(404, "no such file");
  const { data, error } = await db.storage.from(BUCKET)
    .createSignedUrl(entry.storage_path, DOWNLOAD_SECONDS);
  if (error) throw error;
  return { path: pathOf(data.signedUrl) };
}

async function gc(db: SupabaseClient) {
  const { data, error } = await db.rpc("storage_gc_batch", { p_limit: GC_BATCH });
  if (error) throw error;
  const paths = (data ?? []) as string[];
  if (paths.length > 0) {
    const removed = await db.storage.from(BUCKET).remove(paths);
    if (removed.error) throw removed.error;
    const done = await db.rpc("storage_gc_done", { p_paths: paths });
    if (done.error) throw done.error;
  }
  return { deleted: paths.length };
}

export async function handler(req: Request): Promise<Response> {
  try {
    if (req.method !== "POST") throw new HttpError(405, "use POST");
    const db = createClient(Deno.env.get("SUPABASE_URL")!, secretKey(), {
      auth: { persistSession: false, autoRefreshToken: false },
    });
    await requireDevice(db, req.headers.get("x-device-token"));

    const body = await req.json().catch(() => null) as
      | { action?: unknown; entry_id?: unknown }
      | null;
    if (body?.action === "gc") return Response.json(await gc(db));

    const id = typeof body?.entry_id === "string" ? body.entry_id.toLowerCase() : "";
    if (!UUID.test(id)) throw new HttpError(400, "entry_id must be a UUID");
    if (body?.action === "upload_url") return Response.json(await uploadUrl(db, id));
    if (body?.action === "download_url") return Response.json(await downloadUrl(db, id));
    throw new HttpError(400, "unknown action");
  } catch (e) {
    if (e instanceof HttpError) return Response.json({ message: e.message }, { status: e.status });
    console.error(e);
    return Response.json({ message: "internal error" }, { status: 500 });
  }
}

if (import.meta.main) Deno.serve(handler);
