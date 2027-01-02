import {APIError,requireRole,type Device,type Env} from './types';
import {onlyKeys,uuid} from './security';
import {pairFor,sharedAccess} from './devices';
import type {Latency} from './latency';

type Pair={parent_id:string;listener_id:string;created_at:number};
type Command={id:string;enabled:number;status:'pending'|'applied'|'failed';created_at:number;expires_at:number};
export function monitoringCommandRepresentation(command:Command) {
 return {id:command.id,enabled:command.enabled===1,status:command.status==='pending'&&command.expires_at<=Date.now()?'expired':command.status,
  createdAt:new Date(command.created_at).toISOString(),expiresAt:new Date(command.expires_at).toISOString()};
}
export async function latestMonitoringCommand(env:Env,pair:Pair,latency?:Latency) {
 const statement=env.DB.prepare('SELECT * FROM monitoring_commands WHERE parent_id=? AND listener_id=? AND pair_created_at=? ORDER BY sequence DESC LIMIT 1')
  .bind(pair.parent_id,pair.listener_id,pair.created_at);
 const row=latency?await latency.read<Command>('reminder_control_ms',statement):await statement.first<Command>();
 return row?monitoringCommandRepresentation(row):null;
}
// The latest Stop that was requested but never took effect: the Listener reported
// failure, or did not confirm before it expired. A later Start does not change
// that the microphone kept running. Yields the time after which a heartbeat proves
// it: a Stop can be applied until it expires, so an earlier heartbeat proves nothing.
// Binds the current time in milliseconds; NULL when the latest Stop applied or may still apply.
export const unconfirmedStopSQL=(pair='p')=>`(SELECT CASE WHEN m.status='failed' THEN m.created_at WHEN m.status='pending' AND m.expires_at<=? THEN m.expires_at END
 FROM monitoring_commands m WHERE m.parent_id=${pair}.parent_id AND m.listener_id=${pair}.listener_id AND m.pair_created_at=${pair}.created_at
 AND m.enabled=0 ORDER BY m.sequence DESC LIMIT 1)`;
export async function requestMonitoring(env:Env,device:Device,value:Record<string,unknown>) {
 onlyKeys(value,['id','enabled']);const id=uuid(value.id);
 if(typeof value.enabled!=='boolean')throw new APIError(400,'Monitoring must be true or false.');
 const pair=await pairFor(env,device);if(!pair)throw new APIError(409,'Pair before controlling monitoring.');
 const now=Date.now(),enabled=Number(value.enabled),claim=crypto.randomUUID(),access=sharedAccess(device);
 // Listener requests report a local action. Parent requests await actual microphone confirmation.
 const status=device.role==='listener'?'applied':'pending';
 await env.DB.batch([
  env.DB.prepare(`INSERT INTO monitoring_commands(id,claim_id,parent_id,listener_id,pair_created_at,enabled,status,created_at,expires_at)
   SELECT ?,?,?,?,?,?,?,?,? WHERE EXISTS(SELECT 1 FROM pairs WHERE parent_id=? AND listener_id=? AND created_at=?) AND ${access.sql} ON CONFLICT(id) DO NOTHING`)
   .bind(id,claim,pair.parent_id,pair.listener_id,pair.created_at,enabled,status,now,now+30000,pair.parent_id,pair.listener_id,pair.created_at,...access.args),
  // Retire outstanding crying alerts as soon as Stop is requested. Test notifications stay independent.
  env.DB.prepare(`UPDATE events SET acknowledged_at=COALESCE(acknowledged_at,?) WHERE parent_id=? AND listener_id=?
   AND COALESCE(json_extract(payload,'$.isTest'),0)=0 AND ?=0
   AND EXISTS(SELECT 1 FROM monitoring_commands WHERE id=? AND claim_id=? AND parent_id=? AND listener_id=? AND enabled=0)`)
   .bind(new Date(now).toISOString(),pair.parent_id,pair.listener_id,enabled,id,claim,pair.parent_id,pair.listener_id),
  // Both caregivers' phones cancel their alarm for a retired alert. If this Stop
  // never takes effect and the alert resumes, it must be able to request a new one.
  env.DB.prepare(`DELETE FROM silent_alarm_cycles WHERE listener_id=? AND pair_created_at=?
   AND EXISTS(SELECT 1 FROM monitoring_commands WHERE id=? AND claim_id=? AND enabled=0)`)
   .bind(pair.listener_id,pair.created_at,id,claim),
  // Dismiss the last observed heartbeat's outage, even before it becomes stale.
  // This remains effective
  // after an unconfirmed remote Pause expires, without claiming the mic stopped
  // or suppressing an outage after a later heartbeat.
  env.DB.prepare(`INSERT INTO connection_notices(id,listener_id,parent_id,state,observed_at,created_at,status,dismissed_by_pause)
   SELECT ?,p.listener_id,p.parent_id,'offline',h.received_at,?,'cancelled',1
   FROM pairs p JOIN heartbeats h ON h.listener_id=p.listener_id
   WHERE p.parent_id=? AND p.listener_id=? AND p.created_at=? AND ?=0
   AND ${coveringHeartbeatSQL()}
   AND EXISTS(SELECT 1 FROM monitoring_commands WHERE id=? AND claim_id=? AND enabled=0)
   ON CONFLICT(listener_id,state,observed_at) DO UPDATE SET status='cancelled',lease_until=NULL,dismissed_by_pause=1
   WHERE connection_notices.parent_id=excluded.parent_id`)
   .bind(crypto.randomUUID(),now,pair.parent_id,pair.listener_id,pair.created_at,enabled,id,claim),
  // A later Start asks for cover again, so the dismissed outage may alert as new.
  // The claim prevents a retried old Start from undoing a newer Pause.
  env.DB.prepare(`DELETE FROM connection_notices WHERE parent_id=? AND listener_id=? AND state='offline' AND dismissed_by_pause=1
   AND EXISTS(SELECT 1 FROM monitoring_commands WHERE id=? AND claim_id=? AND enabled=1)`)
   .bind(pair.parent_id,pair.listener_id,id,claim),
  env.DB.prepare(`UPDATE events SET resolved_at=COALESCE(resolved_at,?)
   WHERE parent_id=? AND listener_id=? AND json_extract(payload,'$.type')='listener_disconnected'
   AND json_extract(payload,'$.cryStartedAt')=(SELECT received_at FROM heartbeats WHERE listener_id=?)
   AND EXISTS(SELECT 1 FROM connection_notices n JOIN heartbeats h ON h.listener_id=n.listener_id
    WHERE n.parent_id=? AND n.listener_id=? AND n.state='offline' AND n.status='cancelled' AND n.observed_at=h.received_at)
   AND EXISTS(SELECT 1 FROM monitoring_commands WHERE id=? AND claim_id=? AND enabled=0)`)
   .bind(new Date(now).toISOString(),pair.parent_id,pair.listener_id,pair.listener_id,pair.parent_id,pair.listener_id,id,claim),
  // End the current shared snooze with this new pause, retaining its actual
  // interval so delayed uploads from that interval remain suppressed. The
  // claim prevents retries of an old command from clearing a newer snooze.
  env.DB.prepare(`UPDATE timeline_events SET payload=json_set(payload,'$.endAt',?)
   WHERE parent_id=? AND listener_id=? AND pair_created_at=? AND kind='alert_acknowledged'
   AND id IN (SELECT 'ack:'||event_id FROM alert_snoozes WHERE parent_id=? AND listener_id=? AND pair_created_at=? AND until_at>?)
   AND EXISTS(SELECT 1 FROM monitoring_commands WHERE id=? AND claim_id=? AND enabled=0)`)
   .bind(new Date(now).toISOString(),pair.parent_id,pair.listener_id,pair.created_at,pair.parent_id,pair.listener_id,pair.created_at,now,id,claim),
  env.DB.prepare(`UPDATE alert_snoozes SET until_at=? WHERE parent_id=? AND listener_id=? AND pair_created_at=? AND until_at>?
   AND EXISTS(SELECT 1 FROM monitoring_commands WHERE id=? AND claim_id=? AND enabled=0)`)
   .bind(now,pair.parent_id,pair.listener_id,pair.created_at,now,id,claim),
  env.DB.prepare(`UPDATE devices SET alerts_muted_until=? WHERE id=? AND alerts_muted_until>?
   AND EXISTS(SELECT 1 FROM monitoring_commands WHERE id=? AND claim_id=? AND enabled=0)`)
   .bind(now,pair.parent_id,now,id,claim)
 ]);
 const row=await env.DB.prepare('SELECT * FROM monitoring_commands WHERE id=? AND parent_id=? AND listener_id=? AND pair_created_at=?')
  .bind(id,pair.parent_id,pair.listener_id,pair.created_at).first<Command>();
 if(!row)throw new APIError(409,'Pairing changed.');
 if(row.enabled!==enabled)throw new APIError(409,'Monitoring request ID already used.');
 return monitoringCommandRepresentation(row);
}
export async function completeMonitoring(env:Env,device:Device,value:Record<string,unknown>) {
 requireRole(device,'listener');onlyKeys(value,['id','succeeded']);const id=uuid(value.id);
 if(typeof value.succeeded!=='boolean')throw new APIError(400,'Invalid monitoring result.');
 const pair=await pairFor(env,device);if(!pair)throw new APIError(409,'Listener is not paired.');
 const result=await env.DB.prepare(`UPDATE monitoring_commands SET status=? WHERE id=? AND parent_id=? AND listener_id=? AND pair_created_at=?
  AND sequence=(SELECT MAX(sequence) FROM monitoring_commands WHERE parent_id=? AND listener_id=? AND pair_created_at=?)
  AND status='pending' AND expires_at>?`)
  .bind(value.succeeded?'applied':'failed',id,pair.parent_id,pair.listener_id,pair.created_at,pair.parent_id,pair.listener_id,pair.created_at,Date.now()).run();
 return {ok:result.meta.changes>0};
}

/** A heartbeat that should be covered by connection-loss alerts: monitoring,
 * detection paused for other audio, or an audio interruption the Listener is
 * recovering from. Neither pause is a person's choice, so if the Listener then
 * goes silent (iOS usually suspends an interrupted Listener), the Parent must
 * still hear about it. */
export const coveringHeartbeatSQL=(alias='h')=>`(json_extract(${alias}.metadata,'$.monitoring')=1 OR json_extract(${alias}.metadata,'$.detectionPaused') IS NOT NULL)`;
export function coveringHeartbeat(metadata:string):boolean {
 const beat=JSON.parse(metadata) as {monitoring?:boolean;detectionPaused?:string};
 return beat.monitoring===true||beat.detectionPaused!=null;
}
// A monitoring_failed episode ends once the Listener reports monitoring again.
// Compare Listener timestamps with each other, never with server time, so a
// skewed clock cannot let the pre-failure heartbeat retire the new alert.
// Reminders copy cryStartedAt (the stop time) but stamp createdAt on the server.
export const monitoringResumedSQL=`json_extract(events.payload,'$.type')='monitoring_failed' AND EXISTS(SELECT 1 FROM heartbeats h
 WHERE h.listener_id=events.listener_id AND json_extract(h.metadata,'$.monitoring')=1
 AND julianday(json_extract(h.metadata,'$.timestamp'))>julianday(json_extract(events.payload,'$.cryStartedAt')))`;
// A monitoring heartbeat proves the Listener started again after an applied Stop,
// even when its own Start report is delayed or keeps failing. Record that Start,
// so the Stop stops suppressing new alerts (and reminders) and the Listener need
// not hold its outbox indefinitely. A Parent's Stop may be applied any time
// before it expires, and a heartbeat sent before that could arrive after it, so
// only a heartbeat received after the Stop's expiry counts. A pending Stop or any
// newer command is left alone. Alerts recorded before the Stop stay suppressed.
export function heartbeatStartStatement(env:Env,pair:Pair,now:number) {
 return env.DB.prepare(`INSERT INTO monitoring_commands(id,claim_id,parent_id,listener_id,pair_created_at,enabled,status,created_at,expires_at)
  SELECT ?,?,m.parent_id,m.listener_id,m.pair_created_at,1,'applied',?,? FROM monitoring_commands m JOIN pairs p
  ON p.parent_id=m.parent_id AND p.listener_id=m.listener_id AND p.created_at=m.pair_created_at
  WHERE m.parent_id=? AND m.listener_id=? AND m.pair_created_at=? AND m.enabled=0 AND m.status='applied' AND m.expires_at<?
  AND m.sequence=(SELECT MAX(sequence) FROM monitoring_commands WHERE parent_id=m.parent_id AND listener_id=m.listener_id AND pair_created_at=m.pair_created_at)`)
  .bind(crypto.randomUUID(),crypto.randomUUID(),now,now,pair.parent_id,pair.listener_id,pair.created_at,now);
}
// A pending Stop suppresses late uploads; an applied Stop remains in force until
// either phone starts again, or a later monitoring heartbeat records a Start
// (`heartbeatStartStatement`). Never claim that this proves the microphone stopped.
export function stoppedMonitoringForSQL(parentID:string,listenerID:string) {
 return `EXISTS(SELECT 1 FROM monitoring_commands m JOIN pairs p
 ON p.parent_id=m.parent_id AND p.listener_id=m.listener_id AND p.created_at=m.pair_created_at
 WHERE m.parent_id=${parentID} AND m.listener_id=${listenerID} AND m.enabled=0
 AND (m.status='applied' OR (m.status='pending' AND m.expires_at>?))
 AND m.sequence=(SELECT MAX(sequence) FROM monitoring_commands WHERE parent_id=m.parent_id AND listener_id=m.listener_id AND pair_created_at=m.pair_created_at))`;
}
export const stoppedMonitoringSQL=stoppedMonitoringForSQL('events.parent_id','events.listener_id');
// Late-upload suppression shared by the single-parent and family dispatch paths.
// Judges the alert by its recorded createdAt, not by when the server received it,
// so an offline outbox entry recorded during a mute, snooze or Stop stays silent.
// Binds two values, both the current time in milliseconds.
const payloadCreatedAtMS="CAST(ROUND((julianday(json_extract(events.payload,'$.createdAt'))-2440587.5)*86400000) AS INTEGER)";
export const lateUploadSuppressedSQL=`(
 EXISTS(SELECT 1 FROM devices d WHERE d.id=events.parent_id AND d.alerts_muted_until>0
 AND (d.alerts_muted_until>? OR ${payloadCreatedAtMS} BETWEEN d.alerts_muted_at AND d.alerts_muted_until))
 OR EXISTS(SELECT 1 FROM alert_snoozes s JOIN pairs p ON p.parent_id=s.parent_id AND p.listener_id=s.listener_id AND p.created_at=s.pair_created_at
 WHERE s.parent_id=events.parent_id AND s.listener_id=events.listener_id
 AND ${payloadCreatedAtMS} BETWEEN s.started_at AND s.until_at)
 OR ${stoppedMonitoringSQL}
 OR EXISTS(SELECT 1 FROM monitoring_commands m JOIN pairs p ON p.parent_id=m.parent_id AND p.listener_id=m.listener_id AND p.created_at=m.pair_created_at
 WHERE m.parent_id=events.parent_id AND m.listener_id=events.listener_id AND m.enabled=0
 AND ${payloadCreatedAtMS}<=m.created_at)
 OR (is_repeat=1 AND EXISTS(SELECT 1 FROM events prior WHERE prior.parent_id=events.parent_id AND prior.episode_id=events.episode_id AND prior.acknowledged_at IS NOT NULL AND prior.created_at>=events.created_at))
 )`;
