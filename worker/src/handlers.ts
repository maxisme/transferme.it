import * as blob from "./blob";
import type { Device, Env, Transfer } from "./env";
import { forBalance } from "./quota";
import { randomCodeWords, SAS } from "./sas";
import {
  b64Decode,
  b64Encode,
  b64urlDecodeRaw,
  b64urlEncodeRaw,
  dayUTC,
  errResponse,
  hexEncode,
  isUUID,
  json,
  readJSON,
  rfc3339,
  sha256,
  uuidv7,
} from "./util";

const statusPendingUpload = 0;
const statusReady = 1;

const codeKindRotating = 0;
const codeKindPermanent = 1;
const codeKindCustom = 2;

// permanentCodeSentinel is the expires_at value used for non-expiring codes.
const permanentCodeSentinel = Date.UTC(9999, 0, 1);

const customCodeRe = /^[a-z0-9]+(-[a-z0-9]+){1,3}$/;

// --- shared helpers ---

export async function authenticate(req: Request, env: Env): Promise<Device | Response> {
  const authz = req.headers.get("authorization") ?? "";
  if (!authz.startsWith("Bearer ")) return errResponse(401, "unauthorized", "missing bearer token");

  const raw = b64urlDecodeRaw(authz.slice(7));
  if (!raw || raw.length === 0) return errResponse(401, "unauthorized", "malformed token");

  const hash = b64Encode(await sha256(raw));
  const dev = await env.DB.prepare("select * from device where auth_token_sha256 = ?").bind(hash).first<Device>();
  if (!dev) return errResponse(401, "unauthorized", "unknown token");

  await env.DB.prepare("update device set last_seen_at = ? where id = ?").bind(Date.now(), dev.id).run();
  return dev;
}

// Trusts X-Forwarded-For only when TRUST_PROXY is set, and then only the
// RIGHTMOST entry — leftmost entries are attacker-controlled.
function clientIP(req: Request, env: Env): string {
  if (env.TRUST_PROXY === "true") {
    const xff = req.headers.get("x-forwarded-for");
    if (xff) return xff.split(",").pop()!.trim();
  }
  return req.headers.get("cf-connecting-ip") ?? "unknown";
}

async function allow(env: Env, key: string, perMin: number): Promise<boolean> {
  const stub = env.LIMITER.get(env.LIMITER.idFromName(key));
  const res = await stub.fetch(`https://limiter/?per_min=${perMin}`);
  return ((await res.json()) as { allow: boolean }).allow;
}

async function notify(env: Env, deviceID: string, kind: string, transferID: string): Promise<void> {
  const stub = env.DEVICE_HUB.get(env.DEVICE_HUB.idFromName(deviceID));
  await stub.fetch("https://hub/publish", {
    method: "POST",
    body: JSON.stringify({ type: kind, transfer_id: transferID }),
  });
}

async function creditBalance(env: Env, deviceID: string): Promise<number> {
  const row = await env.DB.prepare("select coalesce(sum(delta_cents), 0) as balance from credit_ledger where device_id = ?")
    .bind(deviceID)
    .first<{ balance: number }>();
  return row?.balance ?? 0;
}

// reserved_bytes is a hold on an upload that may never happen, so it is
// released whenever the transfer leaves status 0. committed_bytes is the
// opposite: it counts bytes the sender actually pushed into the bucket that
// day, and is never refunded — refunding it on ack/decline/expiry would let a
// sender loop send-and-ack forever and the daily quota would cap nothing.
async function refundReserved(env: Env, deviceID: string, day: string, bytes: number): Promise<void> {
  await env.DB.prepare("update usage_daily set reserved_bytes = max(reserved_bytes - ?, 0) where device_id = ? and day = ?")
    .bind(bytes, deviceID, day)
    .run();
}

// Deletion must not be blocked by anything that can throw ahead of it: the D1
// status has already moved terminal, so nothing else will ever retry this
// object except the orphan sweep.
async function discard(env: Env, key: string): Promise<void> {
  await blob.del(env, key).catch((e) => console.error("blob delete failed", key, e));
}

async function transferByID(env: Env, id: string): Promise<Transfer | null> {
  return env.DB.prepare("select * from transfer where id = ?").bind(id).first<Transfer>();
}

// --- POST /v1/devices ---

export async function createDevice(req: Request, env: Env): Promise<Response> {
  // Every per-device limit below (quota especially) is only meaningful if
  // minting a fresh device is itself expensive, and this is the one endpoint
  // with no caller identity to key on. Registration is a once-per-install
  // event, so the budget only has to survive an office or cafe behind one NAT
  // arriving together — it is not a per-user rate at all.
  if (!(await allow(env, `device:${clientIP(req, env)}`, 60))) {
    return errResponse(429, "rate_limited", "too many device registrations");
  }

  const body = await readJSON<{ seal_pubkey?: string; platform?: string; app_version?: string }>(req);
  if (!body) return errResponse(400, "invalid_body", "malformed request body");

  const pub = typeof body.seal_pubkey === "string" ? b64Decode(body.seal_pubkey) : null;
  if (!pub || pub.length !== 32) {
    return errResponse(400, "invalid_body", "seal_pubkey must be 32 bytes, base64-encoded");
  }
  const platform = body.platform ?? "";
  const appVersion = body.app_version ?? "";
  if (!platform || platform.length > 64 || !appVersion || appVersion.length > 64) {
    return errResponse(400, "invalid_body", "platform and app_version are required, max 64 characters");
  }

  const tokenRaw = crypto.getRandomValues(new Uint8Array(32));
  const id = uuidv7();
  const now = Date.now();

  await env.DB.prepare(
    "insert into device (id, auth_token_sha256, seal_pubkey, platform, app_version, created_at, last_seen_at) values (?, ?, ?, ?, ?, ?, ?)",
  )
    .bind(id, b64Encode(await sha256(tokenRaw)), b64Encode(pub), platform, appVersion, now, now)
    .run();

  return json(201, { device_id: id, auth_token: b64urlEncodeRaw(tokenRaw) });
}

// --- POST /v1/devices/token/rotate ---

export async function rotateToken(_req: Request, env: Env, dev: Device): Promise<Response> {
  const tokenRaw = crypto.getRandomValues(new Uint8Array(32));
  await env.DB.prepare("update device set auth_token_sha256 = ? where id = ?")
    .bind(b64Encode(await sha256(tokenRaw)), dev.id)
    .run();
  return json(200, { auth_token: b64urlEncodeRaw(tokenRaw) });
}

// --- POST /v1/codes ---

export async function createCode(req: Request, env: Env, dev: Device): Promise<Response> {
  if (!(await allow(env, `code:${dev.id}`, 10))) {
    return errResponse(429, "rate_limited", "too many code requests");
  }

  const body = await readJSON<{ kind?: string; code?: string }>(req);
  if (!body) return errResponse(400, "invalid_body", "malformed request body");

  const tier = forBalance(await creditBalance(env, dev.id));

  switch (body.kind) {
    case "rotating":
      return createRandomCode(env, dev, codeKindRotating, "rotating", Date.now() + tier.codeTTLms);
    case "permanent":
      if (!tier.permanentCode) return errResponse(402, "payment_required", "permanent codes require a higher balance");
      return createRandomCode(env, dev, codeKindPermanent, "permanent", permanentCodeSentinel);
    case "custom": {
      if (!tier.customCode) return errResponse(402, "payment_required", "custom codes require a higher balance");
      const code = (body.code ?? "").trim().toLowerCase();
      if (code.length < 8 || code.length > 32 || !customCodeRe.test(code)) {
        return errResponse(400, "invalid_code", "code must be 2-4 hyphenated lowercase alphanumeric words, 8-32 characters total");
      }
      const rows = await insertCode(env, code, dev.id, codeKindCustom, permanentCodeSentinel);
      if (rows === 0) return errResponse(409, "code_taken", "code already in use");
      return json(201, { code, kind: "custom", expires_at: rfc3339(permanentCodeSentinel) });
    }
    default:
      return errResponse(400, "invalid_body", "kind must be rotating, permanent, or custom");
  }
}

async function insertCode(env: Env, code: string, deviceID: string, kind: number, expiresAt: number): Promise<number> {
  const res = await env.DB.prepare(
    "insert or ignore into code (code, device_id, kind, expires_at, created_at) values (?, ?, ?, ?, ?)",
  )
    .bind(code, deviceID, kind, expiresAt, Date.now())
    .run();
  return res.meta.changes;
}

async function createRandomCode(env: Env, dev: Device, kind: number, kindName: string, expiresAt: number): Promise<Response> {
  for (let attempt = 0; attempt < 5; attempt++) {
    const code = randomCodeWords(3);
    if ((await insertCode(env, code, dev.id, kind, expiresAt)) > 0) {
      return json(201, { code, kind: kindName, expires_at: rfc3339(expiresAt) });
    }
  }
  return errResponse(500, "internal", "failed to generate a unique code");
}

// --- POST /v1/transfers ---

export async function createTransfer(req: Request, env: Env, dev: Device): Promise<Response> {
  const body = await readJSON<{ recipient_code?: string; ciphertext_size?: number; ciphertext_sha256?: string }>(req);
  if (!body) return errResponse(400, "invalid_body", "malformed request body");

  const sha = typeof body.ciphertext_sha256 === "string" ? b64Decode(body.ciphertext_sha256) : null;
  const recipientCode = (body.recipient_code ?? "").trim().toLowerCase();
  const size = body.ciphertext_size;
  if (!sha || sha.length !== 32 || typeof size !== "number" || !Number.isInteger(size) || size <= 0 || !recipientCode) {
    return errResponse(400, "invalid_body", "invalid transfer request");
  }

  if (!(await allow(env, `create:${clientIP(req, env)}`, 30))) {
    return errResponse(429, "rate_limited", "too many transfer creations");
  }

  const owner = await env.DB.prepare(
    "select c.device_id, d.seal_pubkey from code c join device d on d.id = c.device_id where c.code = ? and c.expires_at > ?",
  )
    .bind(recipientCode, Date.now())
    .first<{ device_id: string; seal_pubkey: string }>();
  if (!owner) return errResponse(404, "unknown_code", "code not found or expired");
  if (owner.device_id === dev.id) return errResponse(400, "cannot_send_to_self", "cannot send a transfer to your own code");

  const tier = forBalance(await creditBalance(env, dev.id));
  if (size > tier.maxFileBytes) return errResponse(413, "file_too_large", "file exceeds the sender's tier limit");

  // The same timestamp is stored as created_at and used for the reservation
  // day, so the later commit/refund legs (which derive the day from
  // created_at) always hit the row that was reserved.
  const createdAt = Date.now();
  const day = dayUTC(createdAt);

  const usage = await env.DB.prepare(
    `insert into usage_daily (device_id, day, reserved_bytes) values (?, ?, ?)
     on conflict (device_id, day) do update set reserved_bytes = usage_daily.reserved_bytes + excluded.reserved_bytes
     returning reserved_bytes, committed_bytes`,
  )
    .bind(dev.id, day, size)
    .first<{ reserved_bytes: number; committed_bytes: number }>();

  if (usage!.reserved_bytes + usage!.committed_bytes > tier.dailyBytes) {
    await refundReserved(env, dev.id, day, size);
    return errResponse(429, "daily_quota_exceeded", "daily quota exceeded");
  }

  const transferID = uuidv7();
  const objectKey = blob.objectKey(transferID);
  const transferExpiresAt = createdAt + Number(env.TRANSFER_TTL_SECONDS) * 1000;

  try {
    await env.DB.prepare(
      `insert into transfer (id, sender_id, recipient_id, status, object_key, ciphertext_size, ciphertext_sha256, expires_at, created_at)
       values (?, ?, ?, 0, ?, ?, ?, ?, ?)`,
    )
      .bind(transferID, dev.id, owner.device_id, objectKey, size, b64Encode(sha), transferExpiresAt, createdAt)
      .run();
  } catch (e) {
    await refundReserved(env, dev.id, day, size);
    // SQLite names the columns, not the partial index transfer_inflight_uniq.
    if (String(e).includes("transfer.sender_id, transfer.recipient_id")) {
      return errResponse(409, "transfer_in_flight", "a transfer to this recipient is already in flight");
    }
    throw e;
  }

  const upload = await blob.presignPut(env, objectKey);

  return json(201, {
    transfer_id: transferID,
    recipient_seal_pubkey: owner.seal_pubkey,
    sas: await SAS(dev.seal_pubkey, owner.seal_pubkey, transferID),
    expires_at: rfc3339(transferExpiresAt),
    upload: {
      url: upload.url,
      method: "PUT",
      headers: upload.headers,
      expires_at: rfc3339(Date.now() + blob.presignTTLms(env)),
    },
  });
}

// --- POST /v1/transfers/{id}/complete ---

export async function completeTransfer(req: Request, env: Env, dev: Device, id: string): Promise<Response> {
  const body = await readJSON<{ sealed_header?: string }>(req);
  if (!body) return errResponse(400, "invalid_body", "malformed request body");

  const sealedHeader = typeof body.sealed_header === "string" ? b64Decode(body.sealed_header) : null;
  if (!sealedHeader || sealedHeader.length === 0 || sealedHeader.length > 4096) {
    return errResponse(400, "invalid_body", "sealed_header must be base64, 1-4096 bytes");
  }

  const transfer = await transferByID(env, id);
  if (!transfer || transfer.sender_id !== dev.id) return errResponse(404, "not_found", "transfer not found");
  if (transfer.status !== statusPendingUpload) return errResponse(409, "wrong_state", "transfer is not pending upload");

  const day = dayUTC(transfer.created_at);

  const object = await blob.head(env, transfer.object_key);
  if (!object) return errResponse(409, "object_missing", "uploaded object not found");

  const mismatch =
    object.size !== transfer.ciphertext_size ||
    (object.sha256B64 !== "" && object.sha256B64 !== transfer.ciphertext_sha256);

  if (mismatch) {
    const failed = await env.DB.prepare("update transfer set status = 5 where id = ? and status = 0").bind(id).run();
    // 0 rows means a concurrent complete/decline/expiry already moved the
    // transfer out of pending — that path owns the refund.
    if (failed.meta.changes > 0) await refundReserved(env, dev.id, day, transfer.ciphertext_size);
    await discard(env, transfer.object_key);
    return errResponse(409, "upload_mismatch", "uploaded object does not match the expected size/checksum");
  }

  // One transaction: a decline landing between the status flip and the quota
  // move would otherwise leave the reservation released and nothing committed.
  const [ready] = await env.DB.batch([
    env.DB.prepare("update transfer set status = 1, sealed_header = ?, ready_at = ? where id = ? and sender_id = ? and status = 0")
      .bind(b64Encode(sealedHeader), Date.now(), id, dev.id),
    env.DB.prepare(
      `update usage_daily set reserved_bytes = max(reserved_bytes - ?, 0), committed_bytes = committed_bytes + ?
       where device_id = ? and day = ? and exists (select 1 from transfer where id = ? and status = 1)`,
    ).bind(transfer.ciphertext_size, transfer.ciphertext_size, dev.id, day, id),
  ]);
  if (ready.meta.changes === 0) return errResponse(409, "wrong_state", "transfer is not pending upload");

  await notify(env, transfer.recipient_id, "transfer.offered", id);
  return json(200, { status: "ready" });
}

// --- POST /v1/transfers/{id}/cancel ---

export async function cancelTransfer(_req: Request, env: Env, dev: Device, id: string): Promise<Response> {
  const transfer = await transferByID(env, id);
  if (!transfer) return errResponse(404, "not_found", "transfer not found");
  if (transfer.sender_id !== dev.id) return errResponse(403, "forbidden", "only the sender can cancel a transfer");

  // 0 rows means a concurrent complete/decline/expiry already moved the
  // transfer out of pending — that path owns the refund.
  const cancelled = await env.DB.prepare(
    "update transfer set status = 5, completed_at = ? where id = ? and sender_id = ? and status = 0",
  )
    .bind(Date.now(), id, dev.id)
    .run();

  if (cancelled.meta.changes > 0) {
    await refundReserved(env, transfer.sender_id, dayUTC(transfer.created_at), transfer.ciphertext_size);
    await discard(env, transfer.object_key);
  }

  return json(200, { status: "cancelled" });
}

// --- GET /v1/transfers/inbox ---

export async function inbox(_req: Request, env: Env, dev: Device): Promise<Response> {
  const { results } = await env.DB.prepare(
    `select t.id, t.ciphertext_size, t.created_at, t.expires_at, t.sealed_header,
            d.seal_pubkey as sender_seal_pubkey
     from transfer t join device d on d.id = t.sender_id
     where t.recipient_id = ? and t.status = 1 order by t.created_at`,
  )
    .bind(dev.id)
    .all<{ id: string; ciphertext_size: number; created_at: number; expires_at: number; sealed_header: string | null; sender_seal_pubkey: string }>();

  const transfers = [];
  for (const row of results) {
    transfers.push({
      transfer_id: row.id,
      ciphertext_size: row.ciphertext_size,
      // Sealed to the recipient's key, so handing it over before accept lets
      // the client show the real filename without the server ever seeing it.
      sealed_header: row.sealed_header,
      sas: await SAS(row.sender_seal_pubkey, dev.seal_pubkey, row.id),
      created_at: rfc3339(row.created_at),
      expires_at: rfc3339(row.expires_at),
    });
  }
  return json(200, { transfers });
}

// --- POST /v1/transfers/{id}/accept ---

export async function acceptTransfer(_req: Request, env: Env, dev: Device, id: string): Promise<Response> {
  // Each call mints a fresh unauthenticated download link. Re-minting is
  // required — downloads resume across app restarts for the transfer's whole
  // 24h life — so the limit only has to stop bulk link farming, not re-minting.
  if (!(await allow(env, `accept:${dev.id}`, 20))) {
    return errResponse(429, "rate_limited", "too many accept requests");
  }

  const transfer = await transferByID(env, id);
  if (!transfer || transfer.recipient_id !== dev.id) return errResponse(404, "not_found", "transfer not found");
  if (transfer.status !== statusReady) return errResponse(409, "wrong_state", "transfer is not ready");

  const sender = await env.DB.prepare("select * from device where id = ?").bind(transfer.sender_id).first<Device>();
  if (!sender) return errResponse(500, "internal", "failed to load sender");

  const downloadURL = await blob.presignGet(env, transfer.object_key);

  return json(200, {
    sealed_header: transfer.sealed_header,
    ciphertext_sha256: transfer.ciphertext_sha256,
    ciphertext_size: transfer.ciphertext_size,
    sas: await SAS(sender.seal_pubkey, dev.seal_pubkey, id),
    download: { url: downloadURL, expires_at: rfc3339(Date.now() + blob.presignTTLms(env)) },
  });
}

// --- POST /v1/transfers/{id}/ack ---

export async function ackTransfer(_req: Request, env: Env, dev: Device, id: string): Promise<Response> {
  const row = await env.DB.prepare(
    "update transfer set status = 2, completed_at = ? where id = ? and recipient_id = ? and status = 1 returning object_key, sender_id",
  )
    .bind(Date.now(), id, dev.id)
    .first<{ object_key: string; sender_id: string }>();
  if (!row) return errResponse(409, "wrong_state", "transfer is not ready");

  await discard(env, row.object_key);
  await notify(env, row.sender_id, "transfer.completed", id);
  return json(200, { status: "completed" });
}

// --- POST /v1/transfers/{id}/decline ---

export async function declineTransfer(_req: Request, env: Env, dev: Device, id: string): Promise<Response> {
  // Split by prior status so each transition is won atomically and the
  // reservation refund is issued exactly once. committed_bytes is never
  // refunded: see refundReserved.
  const declineFrom = (status: number) =>
    env.DB.prepare(
      `update transfer set status = 3, completed_at = ? where id = ? and recipient_id = ? and status = ?
       returning object_key, sender_id, ciphertext_size, created_at`,
    )
      .bind(Date.now(), id, dev.id, status)
      .first<{ object_key: string; sender_id: string; ciphertext_size: number; created_at: number }>();

  const fromPending = await declineFrom(statusPendingUpload);
  const row = fromPending ?? (await declineFrom(statusReady));
  if (!row) return errResponse(409, "wrong_state", "transfer cannot be declined");

  if (fromPending) await refundReserved(env, row.sender_id, dayUTC(row.created_at), row.ciphertext_size);

  await discard(env, row.object_key);
  await notify(env, row.sender_id, "transfer.declined", id);
  return json(200, { status: "declined" });
}

// --- health ---

export async function readyz(env: Env): Promise<Response> {
  try {
    await env.DB.prepare("select 1").first();
  } catch {
    return errResponse(503, "not_ready", "database unavailable");
  }
  if (!(await blob.storageReachable(env))) return errResponse(503, "not_ready", "storage unavailable");
  return json(200, { status: "ok" });
}

export function transferIDFromPath(id: string): string | null {
  return isUUID(id) ? id : null;
}
