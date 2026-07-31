// Regression tests for the abuse paths that scripts/smoke.sh does not cover:
// upload size binding, and the orphan sweep deleting debris without ever
// touching a live upload. Needs the local rig: wrangler dev --test-scheduled
// on :8787 and MinIO on :9000.
import { readFileSync } from "node:fs";
import { createHash, randomBytes } from "node:crypto";
import { AwsClient } from "aws4fetch";

const BASE = process.env.BASE ?? "http://localhost:8787";
const S3 = process.env.S3_ENDPOINT ?? "http://localhost:9000";
const BUCKET = process.env.S3_BUCKET ?? "transfers";

const vars = Object.fromEntries(
  readFileSync(new URL("../.dev.vars", import.meta.url), "utf8")
    .split("\n")
    .filter((l) => l.includes("="))
    .map((l) => [l.slice(0, l.indexOf("=")).trim(), l.slice(l.indexOf("=") + 1).trim()]),
);
const s3 = new AwsClient({
  accessKeyId: vars.S3_ACCESS_KEY,
  secretAccessKey: vars.S3_SECRET_KEY,
  service: "s3",
  region: "auto",
});

let failures = 0;
function check(ok, label, detail = "") {
  console.log(`${ok ? "  ok  " : "  FAIL"} ${label}${detail ? ` — ${detail}` : ""}`);
  if (!ok) failures++;
}

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

async function api(path, { token, body, method = "POST" } = {}) {
  const res = await fetch(BASE + path, {
    method,
    headers: {
      "content-type": "application/json",
      ...(token ? { authorization: `Bearer ${token}` } : {}),
    },
    body: body === undefined ? undefined : JSON.stringify(body),
  });
  return { status: res.status, body: await res.json().catch(() => ({})) };
}

async function register(name) {
  const body = { seal_pubkey: randomBytes(32).toString("base64"), platform: "macos", app_version: "1.0" };
  for (let i = 0; i < 40; i++) {
    const res = await api("/v1/devices", { body });
    if (res.status === 201) return res.body;
    if (res.status !== 429) throw new Error(`register ${name}: ${res.status} ${JSON.stringify(res.body)}`);
    await sleep(2000);
  }
  throw new Error(`register ${name}: still rate limited`);
}

async function code(token) {
  const res = await api("/v1/codes", { token, body: { kind: "rotating" } });
  if (res.status !== 201) throw new Error(`code: ${res.status} ${JSON.stringify(res.body)}`);
  return res.body.code;
}

async function createTransfer(token, recipientCode, payload) {
  const res = await api("/v1/transfers", {
    token,
    body: {
      recipient_code: recipientCode,
      ciphertext_size: payload.length,
      ciphertext_sha256: createHash("sha256").update(payload).digest("base64"),
    },
  });
  if (res.status !== 201) throw new Error(`createTransfer: ${res.status} ${JSON.stringify(res.body)}`);
  return res.body;
}

function upload(t, payload) {
  return fetch(t.upload.url, { method: "PUT", headers: t.upload.headers, body: payload });
}

async function objectStatus(transferID) {
  const res = await s3.fetch(`${S3}/${BUCKET}/t/${transferID}`, { method: "HEAD" });
  return res.status;
}

// --- upload binding ---

const recipient = await register("recipient");
const senderA = await register("senderA");
const senderB = await register("senderB");
const rcode = await code(recipient.auth_token);

console.log("1. presigned PUT is bound to the declared size and bytes");
{
  const payload = randomBytes(4096);
  const t = await createTransfer(senderA.auth_token, rcode, payload);

  const oversize = await upload(t, randomBytes(payload.length * 4));
  check(!oversize.ok, "oversize upload rejected", `status ${oversize.status}`);

  const undersize = await upload(t, randomBytes(16));
  check(!undersize.ok, "undersize upload rejected", `status ${undersize.status}`);

  const tampered = await upload(t, randomBytes(payload.length));
  check(!tampered.ok, "same-size different-bytes upload rejected", `status ${tampered.status}`);

  const honest = await upload(t, payload);
  check(honest.ok, "declared upload accepted", `status ${honest.status}`);

  await api(`/v1/transfers/${t.transfer_id}/cancel`, { token: senderA.auth_token });
}

// --- orphan sweep ---

console.log("2. orphan sweep");

// Orphan: cancel first (delete is a no-op, nothing uploaded yet), then replay
// the still-valid presigned PUT. No live row will ever reference this object.
const orphanPayload = randomBytes(2048);
const orphan = await createTransfer(senderA.auth_token, rcode, orphanPayload);
await api(`/v1/transfers/${orphan.transfer_id}/cancel`, { token: senderA.auth_token });
check((await upload(orphan, orphanPayload)).ok, "presigned PUT still works after cancel (the bug being backstopped)");
check((await objectStatus(orphan.transfer_id)) === 200, "orphan object is in the bucket");

// Live, status 1: uploaded and completed, waiting for the recipient.
const readyPayload = randomBytes(2048);
const ready = await createTransfer(senderA.auth_token, rcode, readyPayload);
await upload(ready, readyPayload);
const completed = await api(`/v1/transfers/${ready.transfer_id}/complete`, {
  token: senderA.auth_token,
  body: { sealed_header: randomBytes(64).toString("base64") },
});
check(completed.status === 200, "ready transfer completed", JSON.stringify(completed.body));

// Live, status 0: uploaded but not yet completed — an in-flight upload.
const inflightPayload = randomBytes(2048);
const inflight = await createTransfer(senderB.auth_token, rcode, inflightPayload);
await upload(inflight, inflightPayload);
check((await objectStatus(inflight.transfer_id)) === 200, "in-flight object is in the bucket");

// ORPHAN_GRACE_SECONDS is 0 locally, so everything above is already a
// candidate and only the status-0/1 lookup can save the live objects.
const cron = await fetch(`${BASE}/__scheduled`);
check(cron.ok, "cron triggered", `status ${cron.status}`);
await sleep(3000);

check((await objectStatus(orphan.transfer_id)) === 404, "orphan deleted", `status ${await objectStatus(orphan.transfer_id)}`);
check((await objectStatus(ready.transfer_id)) === 200, "status-1 object kept");
check((await objectStatus(inflight.transfer_id)) === 200, "in-flight status-0 object kept");

await api(`/v1/transfers/${ready.transfer_id}/decline`, { token: recipient.auth_token });
await api(`/v1/transfers/${inflight.transfer_id}/cancel`, { token: senderB.auth_token });

// --- device registration rate limit ---

console.log("3. POST /v1/devices is rate limited");
{
  let limited = false;
  for (let i = 0; i < 120 && !limited; i++) {
    const res = await api("/v1/devices", {
      body: { seal_pubkey: randomBytes(32).toString("base64"), platform: "macos", app_version: "1.0" },
    });
    limited = res.status === 429;
  }
  check(limited, "unauthenticated device registration hits 429");
}

console.log(failures === 0 ? "SECURITY OK" : `${failures} FAILURE(S)`);
process.exit(failures === 0 ? 0 : 1);
