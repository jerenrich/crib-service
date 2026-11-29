import {sendRestartWarning,sendNetworkCheckIn,type PushResult,type RestartWarningKind} from './apns';
import {sameNetwork,networkSeenAt,homeFreshnessMs,type NetworkColumns} from './home-network';
import {recordDiagnostic,PushPreparationError} from './diagnostics';
import {Latency} from './latency';
import {APIError,requireRole,type Device,type Env,type Heartbeat,type InactivityRestartReport} from './types';
import {onlyKeys} from './security';
import {pairFor,sharedAccess} from './devices';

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

/** What the Parent's Resume gate compares with its 18-hour limit: the restart minus the margin. Boot placeholders count. */
export function restartDeadline(report:InactivityRestartReport|null|undefined):string|null {
 if(!report)return null;
 const unlock=Date.parse(report.lastUnlockAt);
 return Number.isFinite(unlock)?new Date(unlock+inactivityRestartMs-restartMarginMs).toISOString():null;
}

export const resumeOnUnlockMs=60*60_000;
type Pair={parent_id:string;listener_id:string;created_at:number};
export function resumeOnUnlockRepresentation(row:{requested_at:number;expires_at:number}|null|undefined,now=Date.now()) {
 return row&&row.expires_at>now?{requestedAt:new Date(row.requested_at).toISOString(),expiresAt:new Date(row.expires_at).toISOString()}:null;
}
/** Parent: arm or cancel "Resume when it's unlocked" for an hour. */
export async function resumeOnUnlock(env:Env,device:Device,value:Record<string,unknown>) {
 requireRole(device,'parent');onlyKeys(value,['enabled']);
 if(typeof value.enabled!=='boolean')throw new APIError(400,'Choose whether to resume on unlock.');
 const pair=await pairFor(env,device);if(!pair)throw new APIError(409,'Pair before controlling monitoring.');
 const access=sharedAccess(device),now=Date.now();
 if(!value.enabled){await env.DB.prepare(`DELETE FROM resume_on_unlock WHERE listener_id=? AND ${access.sql}`).bind(pair.listener_id,...access.args).run();return {resumeOnUnlock:null};}
 const row={requested_at:now,expires_at:now+resumeOnUnlockMs};
 // "Now" on the Listener's own clock is its latest heartbeat's timestamp. Only an
 // unlock it reports after that counts, so its clock is never compared with this
 // one, and an unlock it already reported (a real or a simulated one) never does.
 const last=await env.DB.prepare('SELECT metadata FROM heartbeats WHERE listener_id=?').bind(pair.listener_id).first<{metadata:string}>();
 let listenerClock=NaN;
 try{listenerClock=Date.parse((JSON.parse(last?.metadata??'{}') as {timestamp?:string}).timestamp??'');}catch{}
 const result=await env.DB.prepare(`INSERT INTO resume_on_unlock(listener_id,parent_id,pair_created_at,requested_at,expires_at,listener_clock_at)
  SELECT ?,?,?,?,?,? WHERE EXISTS(SELECT 1 FROM pairs WHERE parent_id=? AND listener_id=? AND created_at=?) AND ${access.sql}
  ON CONFLICT(listener_id) DO UPDATE SET parent_id=excluded.parent_id,pair_created_at=excluded.pair_created_at,requested_at=excluded.requested_at,expires_at=excluded.expires_at,listener_clock_at=excluded.listener_clock_at`)
  .bind(pair.listener_id,pair.parent_id,pair.created_at,row.requested_at,row.expires_at,Number.isFinite(listenerClock)?listenerClock:null,pair.parent_id,pair.listener_id,pair.created_at,...access.args).run();
 if(!result.meta.changes)throw new APIError(409,'Pairing changed.');
 return {resumeOnUnlock:resumeOnUnlockRepresentation(row,now)};
}
/** Heartbeat batch statements: a Standby heartbeat reporting an unlock after the
 * request (by the Listener's clock at the request, `listener_clock_at`) queues an
 * ordinary Resume (60 s to apply); monitoring, or expiry, ends it. */
export function resumeOnUnlockStatements(env:Env,pair:Pair,heartbeat:Heartbeat,now:number) {
 const standby=!heartbeat.monitoring&&heartbeat.microphoneActive===true&&heartbeat.detectionPaused===undefined;
 const report=heartbeat.inactivityRestart,unlock=report&&report.lastUnlockSource!=='boot'?Date.parse(report.lastUnlockAt):0;
 const ready=standby&&unlock>0?1:0;
 return [
  env.DB.prepare(`INSERT INTO monitoring_commands(id,claim_id,parent_id,listener_id,pair_created_at,enabled,status,created_at,expires_at)
   SELECT ?,?,r.parent_id,r.listener_id,r.pair_created_at,1,'pending',?,? FROM resume_on_unlock r
   WHERE r.listener_id=? AND r.parent_id=? AND r.pair_created_at=? AND r.expires_at>? AND ?=1 AND ?>COALESCE(r.listener_clock_at,r.requested_at)`)
   .bind(crypto.randomUUID(),crypto.randomUUID(),now,now+60_000,pair.listener_id,pair.parent_id,pair.created_at,now,ready,unlock),
  env.DB.prepare('DELETE FROM resume_on_unlock WHERE listener_id=? AND (expires_at<=? OR ?=1 OR (?=1 AND ?>COALESCE(listener_clock_at,requested_at)))')
   .bind(pair.listener_id,now,heartbeat.monitoring?1:0,ready,unlock)
 ];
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
/** The latest waking moment at least 3 h before the deadline and at most 24 h before it.
 * Snapped to the start of its minute: cron runs once a minute, so a moment inside the
 * last waking minute would otherwise have no run between it and quiet hours. */
export function headsUpAt(deadline:number,timeZone:string):number|null {
 for(let t=deadline-headsUpLeadMs;t>=deadline-headsUpHorizonMs;t-=stepMs)if(awake(t,timeZone))return t-t%60_000;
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

/** At-home reminders start this long before the deadline, matching the Parent's Resume gate. */
export const homeWindowMs=18*3600_000;
export const homeRepeatMs=2*3600_000,maxHomeReminders=3,checkInIntervalMs=30*60_000;
/** How long a caregiver seen at home keeps the away heads-up back. A backgrounded
 * app is seen only at each check-in, so this outlasts the check-in interval. */
export const presenceFreshnessMs=checkInIntervalMs+5*60_000;
/**
 * Whether a caregiver at home keeps the away heads-up back for a recipient in
 * `timeZone`. A sighting older than 15 minutes is only probable: that caregiver
 * may have left. It holds the heads-up back just while the recipient is still
 * awake once the doubt has settled, so it can never push the heads-up into quiet hours.
 */
export function heldBackByPresence(someoneHome:boolean,someoneProbablyHome:boolean,now:number,timeZone:string):boolean {
 return someoneHome||(someoneProbablyHome&&awake(now+presenceFreshnessMs-homeFreshnessMs,timeZone));
}
/** A claim still `sending` after this long was abandoned mid-send and may be sent again. */
export const staleClaimMs=2*60_000;
/**
 * Which warning one caregiver iPhone should get now, if any. Never outside waking
 * hours. A caregiver on the Listener's network gets up to 3 reminders, 2 hours
 * apart, from 18 hours before the deadline (the first one on arrival). Away
 * caregivers get the timed heads-up only when nobody is home. Everyone gets the
 * final-hour reminder: someone away can still call home.
 */
export function planRestartWarning(input:{now:number;restart:number;timeZone:string;home:boolean;someoneHome:boolean;sent:{kind:string;created_at:number}[]}):RestartWarningKind|null {
 const {now,restart,timeZone,home,someoneHome,sent}=input,deadline=restart-restartMarginMs;
 if(now>=deadline||!awake(now,timeZone))return null;
 const has=(kind:string)=>sent.some(row=>row.kind===kind);
 if(now>=deadline-reminderLeadMs)return has('reminder')?null:'reminder';
 const homeSent=sent.filter(row=>row.kind.startsWith('home:'));
 if(home){
  if(now<deadline-homeWindowMs||homeSent.length>=maxHomeReminders)return null;
  const last=Math.max(0,...homeSent.map(row=>row.created_at));
  return now-last>=homeRepeatMs?`home:${homeSent.length+1}` as RestartWarningKind:null;
 }
 if(someoneHome||homeSent.length||has('heads_up'))return null;
 return dueRestartWarning(now,restart,timeZone)==='heads_up'?'heads_up':null;
}

type Row=NetworkColumns&{listener_id:string;received_at:string;metadata:string;recipient_id:string;time_zone:string|null;push_token:string|null;network_check_in_at:number|null;
 l_v4:string|null;l_v4_at:number|null;l_v6:string|null;l_v6_at:number|null};
// Cron, once a minute. Only while actively monitoring: a paused Listener gets
// no warning because Resume refuses near a restart instead.
export async function flushRestartWarnings(env:Env,requestId=crypto.randomUUID(),now=Date.now()) {
 const rows=await env.DB.prepare(`SELECT p.listener_id,h.received_at,h.metadata,r.id AS recipient_id,r.time_zone,r.push_token,r.network_check_in_at,
   r.network_v4,r.network_v4_at,r.network_v6,r.network_v6_at,l.network_v4 AS l_v4,l.network_v4_at AS l_v4_at,l.network_v6 AS l_v6,l.network_v6_at AS l_v6_at
  FROM pairs p JOIN heartbeats h ON h.listener_id=p.listener_id JOIN devices l ON l.id=p.listener_id
  JOIN devices r ON r.id=p.parent_id OR r.id=(SELECT f.partner_id FROM caregiver_families f WHERE f.owner_id=p.parent_id AND f.pair_created_at=p.created_at)
  WHERE json_extract(h.metadata,'$.monitoring')=1 AND json_extract(h.metadata,'$.inactivityRestart.lastUnlockSource') IN ('observed','foreground')`).all<Row>();
 // `now` plus the time this run has taken so far.
 const started=Date.now(),clock=()=>now+Date.now()-started;
 const listeners=new Map<string,Row[]>();
 for(const row of rows.results)listeners.set(row.listener_id,[...(listeners.get(row.listener_id)??[]),row]);
 for(const [listenerId,recipients] of listeners){
  const first=recipients[0];
  // A silent Listener is the outage alarm's job, not a warning's.
  if(now-Date.parse(first.received_at)>5*60_000)continue;
  let report:InactivityRestartReport|undefined;
  try{report=(JSON.parse(first.metadata) as {inactivityRestart?:InactivityRestartReport}).inactivityRestart;}catch{continue;}
  const restart=predictedRestartMs(report);if(restart===null)continue;
  const deadline=restart-restartMarginMs;if(now>=deadline||now<deadline-Math.max(homeWindowMs,headsUpHorizonMs))continue;
  const listener:NetworkColumns={network_v4:first.l_v4,network_v4_at:first.l_v4_at,network_v6:first.l_v6,network_v6_at:first.l_v6_at};
  const home=new Map(recipients.map(row=>[row.recipient_id,sameNetwork(listener,row,now)]));
  // Only a caregiver who can be warned stands in for the away ones.
  const warnable=recipients.filter(row=>!!row.push_token&&!!validTimeZone(row.time_zone));
  const someoneHome=warnable.some(row=>home.get(row.recipient_id)===true);
  const someoneProbablyHome=warnable.some(row=>sameNetwork(listener,row,now,presenceFreshnessMs));
  const predicted=new Date(restart).toISOString();
  for(const row of recipients){
   const timeZone=validTimeZone(row.time_zone);if(!timeZone||!row.push_token)continue;
   const sent=(await env.DB.prepare(`SELECT kind,created_at FROM restart_warnings WHERE listener_id=? AND recipient_id=? AND predicted_restart_at=?
    AND NOT (status='sending' AND created_at<?)`)
    .bind(listenerId,row.recipient_id,predicted,clock()-staleClaimMs).all<{kind:string;created_at:number}>()).results;
   const kind=planRestartWarning({now,restart,timeZone,home:home.get(row.recipient_id)===true,someoneHome:heldBackByPresence(someoneHome,someoneProbablyHome,now,timeZone),sent});
   // The claim carries the time it is made, not the run's start, so a long run's claims are not born stale.
   if(kind){await sendWarning(env,requestId,row,listenerId,predicted,kind,restart,timeZone,clock());continue;}
   // Ask the iPhone to check in, so the server can tell whether it is home.
   if(now>=deadline-homeWindowMs&&awake(now,timeZone)&&now-networkSeenAt(row)>homeFreshnessMs&&now-(row.network_check_in_at??0)>=checkInIntervalMs&&networkSeenAt(listener)>0){
    const claimed=await env.DB.prepare('UPDATE devices SET network_check_in_at=? WHERE id=? AND COALESCE(network_check_in_at,0)<=?').bind(now,row.recipient_id,now-checkInIntervalMs).run();
    if(!claimed.meta.changes)continue;
    const started=Date.now(),latency=new Latency();latency.details.dispatch_source='network_check_in';
    let result:PushResult;
    try{result=await sendNetworkCheckIn(env,row.push_token,latency);}
    catch(error){latency.failure(error);result={status:'retry',reason:error instanceof PushPreparationError?error.code:'apns_configuration'};}
    await recordDiagnostic(env,{requestId,started,operation:'restart_warning',stage:'push',outcome:result.reason??result.status,target:'phone',httpStatus:result.httpStatus,details:latency.details});
   }
  }
 }
 await env.DB.prepare('DELETE FROM restart_warnings WHERE created_at<?').bind(now-7*86400_000).run();
}
async function sendWarning(env:Env,requestId:string,row:Row,listenerId:string,predicted:string,kind:RestartWarningKind,restart:number,timeZone:string,now:number) {
 const claimed=await env.DB.prepare(`INSERT INTO restart_warnings(listener_id,recipient_id,predicted_restart_at,kind,status,created_at)
  VALUES(?,?,?,?,'sending',?) ON CONFLICT(listener_id,recipient_id,predicted_restart_at,kind) DO UPDATE SET created_at=excluded.created_at
  WHERE restart_warnings.status='sending' AND restart_warnings.created_at<? RETURNING kind`).bind(listenerId,row.recipient_id,predicted,kind,now,now-staleClaimMs).first();
 if(!claimed||!row.push_token)return;
 const started=Date.now(),latency=new Latency();latency.details.dispatch_source='restart_warning';latency.details.restart_warning=kind.startsWith('home:')?'home':kind as 'heads_up'|'reminder';
 let result:PushResult;
 try{result=await sendRestartWarning(env,row.push_token,kind,restartClock(restart,timeZone),restart,latency);}
 catch(error){latency.failure(error);result={status:'retry',reason:error instanceof PushPreparationError?error.code:'apns_configuration'};}
 // A retryable failure frees the slot for the next minute; anything else is final.
 if(result.status==='retry')await env.DB.prepare('DELETE FROM restart_warnings WHERE listener_id=? AND recipient_id=? AND predicted_restart_at=? AND kind=?').bind(listenerId,row.recipient_id,predicted,kind).run();
 else await env.DB.prepare('UPDATE restart_warnings SET status=? WHERE listener_id=? AND recipient_id=? AND predicted_restart_at=? AND kind=?').bind(result.status,listenerId,row.recipient_id,predicted,kind).run();
 await recordDiagnostic(env,{requestId,started,operation:'restart_warning',stage:'push',outcome:result.reason??result.status,target:'phone',httpStatus:result.httpStatus,details:latency.details});
}
