-- Keyed hashes (never raw addresses) of the network each iPhone last used, one
-- per address family, so restart reminders can go to caregivers who are home:
-- on the same network as the Listener. IPv4 hashes the address, IPv6 its /64.
ALTER TABLE devices ADD COLUMN network_v4 TEXT;
ALTER TABLE devices ADD COLUMN network_v4_at INTEGER;
ALTER TABLE devices ADD COLUMN network_v6 TEXT;
ALTER TABLE devices ADD COLUMN network_v6_at INTEGER;
-- Last silent check-in push, so a caregiver's network is refreshed at most every 30 minutes.
ALTER TABLE devices ADD COLUMN network_check_in_at INTEGER;
-- Widen warning kinds for numbered at-home reminders (home:1..3).
CREATE TABLE restart_warnings_next (
 listener_id TEXT NOT NULL REFERENCES devices(id) ON DELETE CASCADE,
 recipient_id TEXT NOT NULL REFERENCES devices(id) ON DELETE CASCADE,
 predicted_restart_at TEXT NOT NULL,
 kind TEXT NOT NULL CHECK(kind IN ('heads_up','reminder','home:1','home:2','home:3')),
 status TEXT NOT NULL,
 created_at INTEGER NOT NULL,
 PRIMARY KEY(listener_id,recipient_id,predicted_restart_at,kind)
);
INSERT INTO restart_warnings_next SELECT listener_id,recipient_id,predicted_restart_at,kind,status,created_at FROM restart_warnings;
DROP TABLE restart_warnings;
ALTER TABLE restart_warnings_next RENAME TO restart_warnings;
