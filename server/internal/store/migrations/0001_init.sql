-- +goose Up
create table device (
  id                uuid primary key,
  auth_token_sha256 bytea not null unique,
  seal_pubkey       bytea not null,
  platform          text  not null,
  app_version       text  not null,
  created_at        timestamptz not null default now(),
  last_seen_at      timestamptz not null default now()
);

create table code (
  code       text primary key,
  device_id  uuid not null references device on delete cascade,
  kind       smallint not null,          -- 0 rotating, 1 permanent, 2 custom
  expires_at timestamptz not null,       -- permanent codes use the year-9999 sentinel
  created_at timestamptz not null default now()
);
create index code_device_idx on code (device_id);
create index code_expires_idx on code (expires_at);

create table transfer (
  id                uuid primary key,
  sender_id         uuid not null references device,
  recipient_id      uuid not null references device,
  status            smallint not null,   -- 0 pending_upload 1 ready 2 completed
                                         -- 3 declined 4 expired 5 failed
  object_key        text not null unique,
  ciphertext_size   bigint not null,
  ciphertext_sha256 bytea not null,
  sealed_header     bytea,
  expires_at        timestamptz not null,
  created_at        timestamptz not null default now(),
  ready_at          timestamptz,
  completed_at      timestamptz
);
create index transfer_inbox_idx  on transfer (recipient_id) where status = 1;
create index transfer_expiry_idx on transfer (expires_at)   where status in (0, 1);
-- at most one in-flight transfer per sender->recipient pair, enforced by the
-- database rather than a racy SELECT
create unique index transfer_inflight_uniq on transfer (sender_id, recipient_id)
  where status in (0, 1);

create table usage_daily (
  device_id       uuid not null references device on delete cascade,
  day             date not null,
  reserved_bytes  bigint not null default 0,
  committed_bytes bigint not null default 0,
  primary key (device_id, day)
);

create table credit_ledger (
  id              bigint generated always as identity primary key,
  device_id       uuid not null references device,
  delta_cents     integer not null,
  reason          text not null,
  stripe_event_id text unique,
  created_at      timestamptz not null default now()
);
create index credit_ledger_device_idx on credit_ledger (device_id);

-- +goose Down
drop table credit_ledger;
drop table usage_daily;
drop table transfer;
drop table code;
drop table device;
