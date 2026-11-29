import {sendRestartWarning,type PushResult} from './apns';
import {recordDiagnostic,PushPreparationError} from './diagnostics';
import {Latency} from './latency';
import type {Env,InactivityRestartReport} from './types';

// iOS restarts an iPhone that has not been unlocked for about 72 hours. Until
// its first unlock after that the Listener joins no Wi-Fi and Crib cannot run
// (J14, 28 Nov 2026 23:10). The Listener reports its last unlock in heartbeats;
// this warns caregivers in their waking hours before the restart, and lets the
// outage alarm fire sooner, with an explanation, when the restart happens.

export const inactivityRestartMs=72*3600_000;
/** Warnings treat the restart as this much earlier than last unlock + 72 h. */
export const restartMarginMs=15*60_000;
/** A heartbeat that stops this close to the predicted restart is explained by it. */
export const restartSilenceWindowMs=20*60_000;
const headsUpLeadMs=3*3600_000,reminderLeadMs=3600_000,headsUpHorizonMs=24*3600_000,stepMs=5*60_000;
/** Waking hours in each caregiver's own time zone, as minutes after midnight. */
export const wakingMinutes={start:7*60+30,end:21*60+30};

/** Last unlock + 72 h, or null when no real unlock is known (a boot placeholder is only a lower bound). */
export function predictedRestartMs(report:InactivityRestartReport|null|undefined):number|null {
 if(!report||report.lastUnlockSource==='boot')return null;
 const unlock=Date.parse(report.lastUnlockAt);
 return Number.isFinite(unlock)?unlock+inactivityRestartMs:null;
}
/** SQL: the heartbeat `h` stopped within the window around its own predicted restart. */
export const restartExplainsSilenceSQL=(h='h')=>`(json_extract(${h}.metadata,'$.inactivityRestart.lastUnlockSource') IN ('observed','foreground')
 AND abs((julianday(${h}.received_at)-julianday(json_extract(${h}.metadata,'$.inactivityRestart.lastUnlockAt')))*86400000-${inactivityRestartMs})<=${restartSilenceWindowMs})`;
export function restartExplainsSilence(receivedAt:string,metadata:string):boolean {
 let report:InactivityRestartReport|undefined;
 try{report=(JSON.parse(metadata) as {inactivityRestart?:InactivityRestartReport}).inactivityRestart;}catch{return false;}
 const restart=predictedRestartMs(report);
 return restart!==null&&Math.abs(Date.parse(receivedAt)-restart)<=restartSilenceWindowMs;
}

export function validTimeZone(value:string|null|undefined):string|null {
 if(!value||value.length>64||!/^[A-Za-z0-9_+\-/]+$/.test(value))return null;
 try{new Intl.DateTimeFormat('en-US',{timeZone:value});return value;}catch{return null;}
}
function localParts(ms:number,timeZone:string) {
 const parts=new Intl.DateTimeFormat('en-GB',{timeZone,hour:'2-digit',minute:'2-digit',hourCycle:'h23'}).formatToParts(new Date(ms));
 const value=(type:string)=>Number(parts.find(part=>part.type===type)?.value);
 return {hour:value('hour'),minute:value('minute')};
}
export function awake(ms:number,timeZone:string):boolean {
 const {hour,minute}=localParts(ms,timeZone),minutes=hour*60+minute;
 return minutes>=wakingMinutes.start&&minutes<wakingMinutes.end;
}
/** The latest waking moment at least 3 h before the deadline and at most 24 h before it. */
export function headsUpAt(deadline:number,timeZone:string):number|null {
 for(let t=deadline-headsUpLeadMs;t>=deadline-headsUpHorizonMs;t-=stepMs)if(awake(t,timeZone))return t;
 return null;
}
/** Which warning is due now, if any. Nothing is ever due outside waking hours. */
export function dueRestartWarning(now:number,restart:number,timeZone:string):'heads_up'|'reminder'|null {
 const deadline=restart-restartMarginMs;
 if(now>=deadline||!awake(now,timeZone))return null;
 if(now>=deadline-reminderLeadMs)return 'reminder';
 if(now<deadline-headsUpHorizonMs)return null;
 const headsUp=headsUpAt(deadline,timeZone);
 return headsUp!==null&&now>=headsUp?'heads_up':null;
}
/** The deadline as local "HH:MM", rounded down to 5 minutes so it never reads later than it is. */
export function restartClock(restart:number,timeZone:string):string {
 const deadline=restart-restartMarginMs;
 const {hour,minute}=localParts(deadline-deadline%stepMs,timeZone);
 return `${String(hour).padStart(2,'0')}:${String(minute).padStart(2,'0')}`;
}

// Cron, once a minute. Only while actively monitoring: a paused Listener gets
// no warning because Resume refuses near a restart instead.
export async function flushRestartWarnings(env:Env,requestId=crypto.randomUUID(),now=Date.now()) {
 const rows=await env.DB.prepare(`SELECT p.listener_id,h.received_at,h.metadata,r.id AS recipient_id,r.time_zone,r.push_token
  FROM pairs p JOIN heartbeats h ON h.listener_id=p.listener_id
  JOIN devices r ON r.id=p.parent_id OR r.id=(SELECT f.partner_id FROM caregiver_families f WHERE f.owner_id=p.parent_id AND f.pair_created_at=p.created_at)
  WHERE json_extract(h.metadata,'$.monitoring')=1 AND json_extract(h.metadata,'$.inactivityRestart.lastUnlockSource') IN ('observed','foreground')`)
  .all<{listener_id:string;received_at:string;metadata:string;recipient_id:string;time_zone:string|null;push_token:string|null}>();
 for(const row of rows.results){
  // A silent Listener is the outage alarm's job, not a warning's.
  if(now-Date.parse(row.received_at)>5*60_000)continue;
  const timeZone=validTimeZone(row.time_zone);if(!timeZone||!row.push_token)continue;
  let report:InactivityRestartReport|undefined;
  try{report=(JSON.parse(row.metadata) as {inactivityRestart?:InactivityRestartReport}).inactivityRestart;}catch{continue;}
  const restart=predictedRestartMs(report);if(restart===null)continue;
  const kind=dueRestartWarning(now,restart,timeZone);if(!kind)continue;
  const predicted=new Date(restart).toISOString();
  const claimed=await env.DB.prepare(`INSERT INTO restart_warnings(listener_id,recipient_id,predicted_restart_at,kind,status,created_at)
   VALUES(?,?,?,?,'sending',?) ON CONFLICT DO NOTHING RETURNING kind`).bind(row.listener_id,row.recipient_id,predicted,kind,now).first();
  if(!claimed)continue;
  const started=Date.now(),latency=new Latency();latency.details.dispatch_source='restart_warning';latency.details.restart_warning=kind;
  let result:PushResult;
  try{result=await sendRestartWarning(env,row.push_token,kind,restartClock(restart,timeZone),restart,latency);}
  catch(error){latency.failure(error);result={status:'retry',reason:error instanceof PushPreparationError?error.code:'apns_configuration'};}
  // A retryable failure frees the slot for the next minute; anything else is final.
  if(result.status==='retry')await env.DB.prepare('DELETE FROM restart_warnings WHERE listener_id=? AND recipient_id=? AND predicted_restart_at=? AND kind=?').bind(row.listener_id,row.recipient_id,predicted,kind).run();
  else await env.DB.prepare('UPDATE restart_warnings SET status=? WHERE listener_id=? AND recipient_id=? AND predicted_restart_at=? AND kind=?').bind(result.status,row.listener_id,row.recipient_id,predicted,kind).run();
  await recordDiagnostic(env,{requestId,started,operation:'restart_warning',stage:'push',outcome:result.reason??result.status,target:'phone',httpStatus:result.httpStatus,details:latency.details});
 }
 await env.DB.prepare('DELETE FROM restart_warnings WHERE created_at<?').bind(now-7*86400_000).run();
}
