-- Fast routine successes (heartbeats, status polls, cron completions) were 93% of
-- the journal and filled its 10,000-row bound in under a day, evicting alert,
-- dispatch and command evidence long before the seven-day expiry.
-- Only those routine rows now leave after 10,000 newer entries. Everything else
-- stays until the scheduled seven-day expiry, inside a wider hard bound.
-- Each insert retires the rows just leaving the routine window; the small range
-- covers skipped sequence numbers, and a missed row still meets the other bounds.
DROP TRIGGER diagnostics_bound;
CREATE TRIGGER diagnostics_bound AFTER INSERT ON diagnostics BEGIN
 DELETE FROM diagnostics WHERE sequence <= NEW.sequence - 70000;
 DELETE FROM diagnostics WHERE sequence BETWEEN NEW.sequence - 10031 AND NEW.sequence - 10000
  AND operation IN ('heartbeat','status','maintenance') AND outcome='ok' AND elapsed_ms < 2000;
END;
