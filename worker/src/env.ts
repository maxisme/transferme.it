export interface Env {
  DB: D1Database;
  DEVICE_HUB: DurableObjectNamespace;
  LIMITER: DurableObjectNamespace;

  S3_ENDPOINT: string;
  S3_REGION: string;
  S3_BUCKET: string;
  S3_ACCESS_KEY: string;
  S3_SECRET_KEY: string;
  S3_PATH_STYLE: string;
  ORPHAN_GRACE_SECONDS: string;

  PRESIGN_TTL_SECONDS: string;
  TRANSFER_TTL_SECONDS: string;
  TRUST_PROXY: string;
}

export interface Device {
  id: string;
  auth_token_sha256: string;
  seal_pubkey: string;
  platform: string;
  app_version: string;
  created_at: number;
  last_seen_at: number;
}

export interface Transfer {
  id: string;
  sender_id: string;
  recipient_id: string;
  status: number;
  object_key: string;
  ciphertext_size: number;
  ciphertext_sha256: string;
  sealed_header: string | null;
  expires_at: number;
  created_at: number;
  ready_at: number | null;
  completed_at: number | null;
}
