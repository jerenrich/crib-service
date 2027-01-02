ALTER TABLE connection_notices ADD COLUMN dismissed_by_pause INTEGER NOT NULL DEFAULT 0 CHECK(dismissed_by_pause IN (0,1));

-- Backfill current outages whose heartbeat was already dismissed by a retained Pause
-- that no later Start replaced.
UPDATE connection_notices AS n SET dismissed_by_pause=1
WHERE n.state='offline' AND n.status='cancelled' AND EXISTS(
 SELECT 1 FROM pairs p JOIN heartbeats h ON h.listener_id=p.listener_id
 JOIN monitoring_commands m ON m.parent_id=p.parent_id AND m.listener_id=p.listener_id AND m.pair_created_at=p.created_at
 WHERE p.parent_id=n.parent_id AND p.listener_id=n.listener_id AND h.received_at=n.observed_at
 AND (json_extract(h.metadata,'$.monitoring')=1 OR json_extract(h.metadata,'$.detectionPaused') IS NOT NULL)
 AND m.enabled=0 AND strftime('%Y-%m-%dT%H:%M:%fZ',m.created_at/1000.0,'unixepoch')>=h.received_at
 AND NOT EXISTS(SELECT 1 FROM monitoring_commands later WHERE later.parent_id=m.parent_id AND later.listener_id=m.listener_id
  AND later.pair_created_at=m.pair_created_at AND later.enabled=1 AND later.sequence>m.sequence)
);

DELETE FROM connection_notices AS n
WHERE n.state='offline' AND n.status='cancelled' AND n.dismissed_by_pause=0 AND EXISTS(
 SELECT 1 FROM pairs p JOIN heartbeats h ON h.listener_id=p.listener_id
 JOIN devices d ON d.id=p.parent_id
 JOIN monitoring_commands m ON m.parent_id=p.parent_id AND m.listener_id=p.listener_id AND m.pair_created_at=p.created_at
 WHERE p.parent_id=n.parent_id AND p.listener_id=n.listener_id AND h.received_at=n.observed_at
 AND d.connection_alerts=1
 AND (json_extract(h.metadata,'$.monitoring')=1 OR json_extract(h.metadata,'$.detectionPaused') IS NOT NULL)
 AND m.enabled=0 AND strftime('%Y-%m-%dT%H:%M:%fZ',m.created_at/1000.0,'unixepoch')>=h.received_at
 AND EXISTS(SELECT 1 FROM monitoring_commands later WHERE later.parent_id=m.parent_id AND later.listener_id=m.listener_id
  AND later.pair_created_at=m.pair_created_at AND later.enabled=1 AND later.sequence>m.sequence)
);
