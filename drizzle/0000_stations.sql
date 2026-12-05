CREATE TABLE IF NOT EXISTS stations (
  user_id TEXT PRIMARY KEY NOT NULL,
  encrypted_key TEXT NOT NULL,
  updated_at INTEGER NOT NULL
);
