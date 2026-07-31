import * as blob from "./blob";
import type { Env } from "./env";
import { dayUTC } from "./util";

const expireBatchSize = 100;
// The sweep runs hourly, so a run has to be able to clear an hour's worth of
// expiries or the backlog grows forever.
const expireBatchesPerRun = 60;

interface Victim {
  id: string;
  object_key: string;
  sender_id: string;
  ciphertext_size: number;
  created_at: number;
}

// Expires one batch out of a single prior status, so the reservation refund is
// issued exactly once per row that this call actually won. Expiring from status
// 1 refunds nothing: committed_bytes is bytes actually uploaded that day and is
// never given back (see refundReserved in handlers.ts).
async function expireFrom(env: Env, status: number): Promise<Victim[]> {
  const now = Date.now();
  const { results } = await env.DB.prepare(
    `update transfer set status = 4
     where id in (select id from transfer where status = ? and expires_at < ? order by expires_at limit ?)
     returning id, object_key, sender_id, ciphertext_size, created_at`,
  )
    .bind(status, now, expireBatchSize)
    .all<Victim>();

  if (status === 0) {
    for (const row of results) {
      await env.DB.prepare("update usage_daily set reserved_bytes = max(reserved_bytes - ?, 0) where device_id = ? and day = ?")
        .bind(row.ciphertext_size, row.sender_id, dayUTC(row.created_at))
        .run();
    }
  }
  return results;
}

// An object is only ever legitimate while its transfer is still awaiting upload
// or awaiting collection. Anything else in the bucket is debris: a delete that
// failed and was swallowed, a presigned PUT replayed after the transfer already
// finished, or a row purged before its object went. Reconciling against the
// database catches all of them without having to predict the cause.
//
// A live upload cannot be swept: createTransfer writes the status-0 row before
// it presigns the PUT, so any object that exists at all already has a row this
// query recognises. The grace period is only slack for clock skew between the
// storage LastModified and the Worker clock.
//
// D1 allows at most 100 bound parameters per statement, which caps the page.
const orphanPageSize = 100;
const orphanPagesPerRun = 200;

async function sweepOrphans(env: Env): Promise<void> {
  const cutoff = Date.now() - Number(env.ORPHAN_GRACE_SECONDS) * 1000;
  let token: string | undefined;

  for (let page = 0; page < orphanPagesPerRun; page++) {
    const { objects, nextToken } = await blob.list(env, token, orphanPageSize);
    const candidates = objects.filter((o) => o.lastModified < cutoff && o.key.startsWith("t/"));

    if (candidates.length > 0) {
      const ids = candidates.map((o) => o.key.slice(2));
      const placeholders = ids.map(() => "?").join(",");
      const { results } = await env.DB.prepare(
        `select id from transfer where id in (${placeholders}) and status in (0, 1)`,
      )
        .bind(...ids)
        .all<{ id: string }>();
      const live = new Set(results.map((r) => r.id));

      for (const object of candidates) {
        if (live.has(object.key.slice(2))) continue;
        try {
          await blob.del(env, object.key);
        } catch (error) {
          console.error("orphan delete failed", object.key, error);
        }
      }
    }

    if (!nextToken) return;
    token = nextToken;
  }
}

export async function sweep(env: Env): Promise<void> {
  for (let i = 0; i < expireBatchesPerRun; i++) {
    const expired = [...(await expireFrom(env, 0)), ...(await expireFrom(env, 1))];
    await Promise.all(expired.map((row) => blob.del(env, row.object_key).catch((e) => console.error("blob delete failed", e))));
    if (expired.length < expireBatchSize) break;
  }

  const dayCutoff = dayUTC(Date.now() - 30 * 86_400_000);
  await env.DB.batch([
    env.DB.prepare("delete from code where expires_at < ?").bind(Date.now() - 86_400_000),
    env.DB.prepare(
      `delete from transfer where id in (
         select id from transfer where status in (2, 3, 4, 5)
           and coalesce(completed_at, created_at) < ? limit 1000)`,
    ).bind(Date.now() - 30 * 86_400_000),
    env.DB.prepare("delete from usage_daily where day < ?").bind(dayCutoff),
  ]);

  // Last, and never fatal: the expiry pass above must still run even if the
  // bucket cannot be listed.
  try {
    await sweepOrphans(env);
  } catch (error) {
    console.error("orphan sweep failed", error);
  }
}
