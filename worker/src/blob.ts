import { AwsClient } from "aws4fetch";
import type { Env } from "./env";

export function objectKey(transferID: string): string {
  return "t/" + transferID;
}

function client(env: Env): AwsClient {
  return new AwsClient({
    accessKeyId: env.S3_ACCESS_KEY,
    secretAccessKey: env.S3_SECRET_KEY,
    service: "s3",
    region: env.S3_REGION || "auto",
  });
}

function objectURL(env: Env, key: string): URL {
  const base = env.S3_ENDPOINT.replace(/\/+$/, "");
  if (env.S3_PATH_STYLE === "true") return new URL(`${base}/${env.S3_BUCKET}/${key}`);
  const u = new URL(base);
  return new URL(`${u.protocol}//${env.S3_BUCKET}.${u.host}/${key}`);
}

export function presignTTLms(env: Env): number {
  return Number(env.PRESIGN_TTL_SECONDS) * 1000;
}

// Nothing beyond the URL can be signed here. R2 rejects a presigned PUT whose
// SignedHeaders carry content-length or x-amz-content-sha256 — both return
// SignatureDoesNotMatch against the real service, verified against production,
// because a query-signed request has to keep the payload UNSIGNED-PAYLOAD.
// MinIO accepts both, so this only reproduces on R2.
//
// The consequence is that the declared size is unenforceable at upload time: a
// client can reserve one byte of quota and then PUT gigabytes. What bounds it
// is completeTransfer, which HEADs the object and refuses a size mismatch, and
// the hourly orphan sweep, which reclaims anything never completed. Both act
// after the bytes have already landed.
export async function presignPut(
  env: Env,
  key: string,
): Promise<{ url: string; headers: Record<string, string> }> {
  const url = objectURL(env, key);
  url.searchParams.set("X-Amz-Expires", env.PRESIGN_TTL_SECONDS);
  const signed = await client(env).sign(url.toString(), {
    method: "PUT",
    aws: { signQuery: true },
  });
  return { url: signed.url, headers: {} };
}

export async function presignGet(env: Env, key: string): Promise<string> {
  const url = objectURL(env, key);
  url.searchParams.set("X-Amz-Expires", env.PRESIGN_TTL_SECONDS);
  const signed = await client(env).sign(url.toString(), { method: "GET", aws: { signQuery: true } });
  return signed.url;
}

// sha256B64 is normally empty — presignPut binds the payload hash through the
// signature rather than storing a checksum, so this is only a bonus check on
// backends that happen to return one.
export async function head(env: Env, key: string): Promise<{ size: number; sha256B64: string } | null> {
  const res = await client(env).fetch(objectURL(env, key).toString(), {
    method: "HEAD",
    headers: { "x-amz-checksum-mode": "ENABLED" },
  });
  if (!res.ok) return null;
  return {
    size: Number(res.headers.get("content-length") ?? 0),
    sha256B64: res.headers.get("x-amz-checksum-sha256") ?? "",
  };
}

// Removes an object, treating a missing object as success.
export async function del(env: Env, key: string): Promise<void> {
  const res = await client(env).fetch(objectURL(env, key).toString(), { method: "DELETE" });
  if (!res.ok && res.status !== 404) throw new Error(`delete object failed: ${res.status}`);
}

export interface ListedObject {
  key: string;
  lastModified: number;
}

// Lists a page of the bucket. The response is S3 XML and Workers have no XML
// parser, but the shape is fixed and the keys are ours, so a scan over the
// <Contents> entries is enough.
export async function list(
  env: Env,
  continuationToken?: string,
  max = 1000,
): Promise<{ objects: ListedObject[]; nextToken?: string }> {
  const url = objectURL(env, "");
  url.searchParams.set("list-type", "2");
  url.searchParams.set("max-keys", String(max));
  if (continuationToken) url.searchParams.set("continuation-token", continuationToken);

  const res = await client(env).fetch(url.toString(), { method: "GET" });
  if (!res.ok) throw new Error(`list objects failed: ${res.status}`);
  const body = await res.text();

  const objects: ListedObject[] = [];
  for (const entry of body.matchAll(/<Contents>([\s\S]*?)<\/Contents>/g)) {
    const key = entry[1].match(/<Key>([\s\S]*?)<\/Key>/)?.[1];
    const modified = entry[1].match(/<LastModified>([\s\S]*?)<\/LastModified>/)?.[1];
    if (key) objects.push({ key, lastModified: modified ? Date.parse(modified) : 0 });
  }

  const truncated = /<IsTruncated>true<\/IsTruncated>/.test(body);
  const nextToken = body.match(/<NextContinuationToken>([\s\S]*?)<\/NextContinuationToken>/)?.[1];
  return { objects, nextToken: truncated ? nextToken : undefined };
}

export async function storageReachable(env: Env): Promise<boolean> {
  try {
    const res = await client(env).fetch(objectURL(env, "readyz-probe-nonexistent").toString(), { method: "HEAD" });
    return res.ok || res.status === 404;
  } catch {
    return false;
  }
}
