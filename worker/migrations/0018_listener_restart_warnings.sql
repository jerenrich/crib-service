-- IANA time zone each iPhone reports (X-Crib-Time-Zone), so restart warnings
-- reach each caregiver in their own waking hours. NULL: never warn that device.
ALTER TABLE devices ADD COLUMN time_zone TEXT;
-- One row per warning per predicted Listener restart and caregiver iPhone, so a
-- warning is sent at most once. A newer unlock predicts a new restart time.
CREATE TABLE restart_warnings (
 listener_id TEXT NOT NULL REFERENCES devices(id) ON DELETE CASCADE,
 recipient_id TEXT NOT NULL REFERENCES devices(id) ON DELETE CASCADE,
 predicted_restart_at TEXT NOT NULL,
 kind TEXT NOT NULL CHECK(kind IN ('heads_up','reminder')),
 status TEXT NOT NULL,
 created_at INTEGER NOT NULL,
 PRIMARY KEY(listener_id,recipient_id,predicted_restart_at,kind)
);
