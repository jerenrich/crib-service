-- A caregiver's "Resume when it's unlocked" request, refused near the
-- Listener's predicted iOS inactivity restart. The first Standby heartbeat
-- reporting an unlock after requested_at queues an ordinary Resume.
CREATE TABLE resume_on_unlock (
 listener_id TEXT PRIMARY KEY REFERENCES devices(id) ON DELETE CASCADE,
 parent_id TEXT NOT NULL REFERENCES devices(id) ON DELETE CASCADE,
 pair_created_at INTEGER NOT NULL,
 requested_at INTEGER NOT NULL,
 expires_at INTEGER NOT NULL
);
