-- Port of server/internal/store/migrations/0001_init.sql to SQLite.
-- uuid -> text, bytea -> text (base64), timestamptz -> integer (unix millis),
-- date -> text (YYYY-MM-DD).
create table device (
  id                text primary key,
  auth_token_sha256 text not null unique,
  seal_pubkey       text not null,
  platform          text not null,
  app_version       text not null,
  created_at        integer not null,
  last_seen_at      integer not null
);

create table code (
  code       text primary key,
  device_id  text not null references device on delete cascade,
  kind       integer not null,          -- 0 rotating, 1 permanent, 2 custom
  expires_at integer not null,          -- permanent codes use the year-9999 sentinel
  created_at integer not null
);
create index code_device_idx on code (device_id);
create index code_expires_idx on code (expires_at);

create table transfer (
  id                text primary key,
  sender_id         text not null references device,
  recipient_id      text not null references device,
  status            integer not null,   -- 0 pending_upload 1 ready 2 completed
                                        -- 3 declined 4 expired 5 failed
  object_key        text not null unique,
  ciphertext_size   integer not null,
  ciphertext_sha256 text not null,
  sealed_header     text,
  expires_at        integer not null,
  created_at        integer not null,
  ready_at          integer,
  completed_at      integer
);
create index transfer_inbox_idx  on transfer (recipient_id) where status = 1;
create index transfer_expiry_idx on transfer (expires_at)   where status in (0, 1);
-- at most one in-flight transfer per sender->recipient pair, enforced by the
-- database rather than a racy SELECT
create unique index transfer_inflight_uniq on transfer (sender_id, recipient_id)
  where status in (0, 1);

create table usage_daily (
  device_id       text not null references device on delete cascade,
  day             text not null,
  reserved_bytes  integer not null default 0,
  committed_bytes integer not null default 0,
  primary key (device_id, day)
);

create table credit_ledger (
  id              integer primary key autoincrement,
  device_id       text not null references device,
  delta_cents     integer not null,
  reason          text not null,
  stripe_event_id text unique,
  created_at      integer not null
);
create index credit_ledger_device_idx on credit_ledger (device_id);
