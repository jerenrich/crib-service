-- The Listener's own clock when "Resume when it's unlocked" was requested: the
-- timestamp of its latest heartbeat, in milliseconds. A later heartbeat resumes
-- once it reports an unlock after that, so the Listener's clock is never
-- compared with the server's. NULL (a request made before this column, or no
-- heartbeat yet): requested_at.
ALTER TABLE resume_on_unlock ADD COLUMN listener_clock_at INTEGER;
