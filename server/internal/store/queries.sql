-- name: CreateDevice :one
insert into device (id, auth_token_sha256, seal_pubkey, platform, app_version)
values ($1, $2, $3, $4, $5)
returning *;

-- name: DeviceByTokenHash :one
select * from device where auth_token_sha256 = $1;

-- name: DeviceByID :one
select * from device where id = $1;

-- name: TouchDevice :exec
update device set last_seen_at = now() where id = $1;

-- name: RotateDeviceToken :execrows
update device set auth_token_sha256 = $2 where id = $1;

-- name: InsertCode :execrows
insert into code (code, device_id, kind, expires_at)
values ($1, $2, $3, $4)
on conflict do nothing;

-- name: CurrentCode :one
select * from code
where device_id = $1 and expires_at > now()
order by created_at desc
limit 1;

-- name: LiveCodeOwner :one
select c.code, c.device_id, d.seal_pubkey
from code c
join device d on d.id = c.device_id
where c.code = $1 and c.expires_at > now();

-- name: DeleteExpiredCodes :execrows
delete from code where expires_at < now() - interval '1 day';

-- name: CreateTransfer :one
insert into transfer (id, sender_id, recipient_id, status, object_key,
                      ciphertext_size, ciphertext_sha256, expires_at, created_at)
values ($1, $2, $3, 0, $4, $5, $6, $7, $8)
returning *;

-- name: TransferByID :one
select * from transfer where id = $1;

-- name: MarkTransferReady :one
update transfer set status = 1, sealed_header = $2, ready_at = now()
where id = $1 and sender_id = $3 and status = 0
returning *;

-- name: FailTransfer :execrows
update transfer set status = 5
where id = $1 and status = 0;

-- name: AckTransfer :one
update transfer set status = 2, completed_at = now()
where id = $1 and recipient_id = $2 and status = 1
returning *;

-- name: DeclineTransfer :one
with prev as (
  select transfer.id as prev_id, transfer.status as old_status from transfer
  where transfer.id = $1 and transfer.recipient_id = $2 and transfer.status in (0, 1)
  for update
)
update transfer t set status = 3, completed_at = now()
from prev
where t.id = prev.prev_id
returning t.*, prev.old_status;

-- name: CancelTransfer :one
update transfer set status = 5, completed_at = now()
where id = $1 and sender_id = $2 and status = 0
returning *;

-- name: Inbox :many
select t.id, t.sender_id, t.ciphertext_size, t.created_at, t.expires_at,
       d.seal_pubkey as sender_seal_pubkey
from transfer t
join device d on d.id = t.sender_id
where t.recipient_id = $1 and t.status = 1
order by t.created_at;

-- name: ExpireTransfers :many
with victims as (
  select transfer.id as victim_id, transfer.status as old_status, transfer.object_key,
         transfer.sender_id, transfer.ciphertext_size, transfer.created_at
  from transfer
  where transfer.status in (0, 1) and transfer.expires_at < now()
  order by transfer.expires_at
  limit $1
  for update skip locked
)
update transfer t set status = 4
from victims v
where t.id = v.victim_id
returning v.victim_id, v.old_status, v.object_key, v.sender_id, v.ciphertext_size, v.created_at;

-- name: DeleteOldTransfers :execrows
delete from transfer where id in (
  select id from transfer
  where status in (2, 3, 4, 5)
    and coalesce(completed_at, created_at) < now() - interval '30 days'
  limit 1000);

-- name: ReserveUsage :one
insert into usage_daily (device_id, day, reserved_bytes)
values ($1, $2, $3)
on conflict (device_id, day) do update
set reserved_bytes = usage_daily.reserved_bytes + excluded.reserved_bytes
returning reserved_bytes, committed_bytes;

-- name: CommitUsage :exec
update usage_daily
set reserved_bytes  = greatest(reserved_bytes - $3, 0),
    committed_bytes = committed_bytes + $3
where device_id = $1 and day = $2;

-- name: RefundReserved :exec
update usage_daily
set reserved_bytes = greatest(reserved_bytes - $3, 0)
where device_id = $1 and day = $2;

-- name: RefundCommitted :exec
update usage_daily
set committed_bytes = greatest(committed_bytes - $3, 0)
where device_id = $1 and day = $2;

-- name: DeleteOldUsage :execrows
delete from usage_daily where day < current_date - 30;

-- name: CreditBalance :one
select coalesce(sum(delta_cents), 0)::bigint as balance
from credit_ledger
where device_id = $1;

-- name: NotifyTransferEvent :exec
select pg_notify('transfer_events', @payload::text);
