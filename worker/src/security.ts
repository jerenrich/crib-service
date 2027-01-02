import {Latency,type Span} from './latency';
import {validateTimelineEvents} from './timeline';
import {APIError, defaultConfiguration, type Env, type Configuration, type Episode, type Alert, type Heartbeat, type DetectionPauseReason, detectionPauseReasons, type HeartbeatPauseReason, heartbeatPauseReasons, type InactivityRestartReport} from './types';
export const uuidPattern = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
export function uuid(value:unknown):string { if(typeof value!=='string'||!uuidPattern.test(value)) throw new APIError(400,'Invalid UUID.'); return value.toLowerCase(); }
export async function sha256(value:string):Promise<string> {const result = await crypto.subtle.digest('SHA-256',new TextEncoder().encode(value));return [...new Uint8Array(result)].map(b=>b.toString(16).padStart(2,'0')).join('');}
export function constantTimeEqual(a:string,b:string):boolean {let diff=a.length^b.length;for(let i=0;i<Math.max(a.length,b.length);i++) diff|=(a.charCodeAt(i)||0)^(b.charCodeAt(i)||0);return diff===0;}
export async function body(request:Request):Promise<Record<string,unknown>> {
 if (!request.headers.get('content-type')?.startsWith('application/json')) throw new APIError(415,'JSON required.');
 // Read bounded bytes even if Content-Length is omitted or false.
 const reader=request.body?.getReader(); if(!reader) throw new APIError(400,'JSON body required.');
 let size=0;const chunks:Uint8Array[]=[];
 while(true){const {done,value}=await reader.read();if(done)break;size+=value.length;if(size>65536){await reader.cancel();throw new APIError(413,'Body too large.');}chunks.push(value);}
 const bytes=new Uint8Array(size);let offset=0;for(const chunk of chunks){bytes.set(chunk,offset);offset+=chunk.length;}
 try { const parsed:unknown=JSON.parse(new TextDecoder().decode(bytes)); if(!parsed||typeof parsed!=='object'||Array.isArray(parsed))throw new Error(); return parsed as Record<string,unknown>; }
 catch { throw new APIError(400,'Invalid JSON object.'); }
}
export function onlyKeys(value:Record<string,unknown>, keys:string[]) {if(Object.keys(value).some(key=>!keys.includes(key))) throw new APIError(400,'Unexpected metadata field. Audio and features are not accepted.');}
export function date(value:unknown):string {if(typeof value!=='string'||!/^\d{4}-\d{2}-\d{2}T/.test(value)||!Number.isFinite(Date.parse(value)))throw new APIError(400,'Invalid timestamp.');return new Date(value).toISOString();}
export function configuration(value:Record<string,unknown>):Configuration {
 // Accept and discard the retired field in saved settings and older requests.
 onlyKeys(value,['alertDuration','quietResetDuration','sensitivity','repeatInterval','absoluteThreshold','snoozeDuration']);
 const {alertDuration,quietResetDuration,repeatInterval,absoluteThreshold}=value;
 const snoozeDuration=value.snoozeDuration??defaultConfiguration.snoozeDuration;
 if(typeof snoozeDuration!=='number'||!Number.isInteger(snoozeDuration)||snoozeDuration<60||snoozeDuration>900||snoozeDuration%60!==0)throw new APIError(400,'Invalid snooze duration.');
 if(typeof alertDuration!=='number'||!Number.isFinite(alertDuration)||alertDuration<5||alertDuration>3600||typeof quietResetDuration!=='number'||![10,20,30,60].includes(quietResetDuration)||(repeatInterval!=null&&!([2,5,15,120,300] as unknown[]).includes(repeatInterval))||typeof absoluteThreshold!=='number'||!Number.isFinite(absoluteThreshold)||absoluteThreshold < -60||absoluteThreshold > -10)throw new APIError(400,'Invalid monitoring configuration.');
 return {alertDuration,quietResetDuration,repeatInterval:repeatInterval===2?2:5,absoluteThreshold,snoozeDuration:snoozeDuration as number};
}
function episode(value:unknown):Episode {
 if(!value||typeof value!=='object'||Array.isArray(value))throw new APIError(400,'Invalid episode.');
 const v=value as Record<string,unknown>;onlyKeys(v,['id','startedAt','endedAt','alertSentAt','quietConfirmed']);
 const result:Episode={id:uuid(v.id),startedAt:date(v.startedAt)};
 if(v.endedAt!=null){result.endedAt=date(v.endedAt);if(Date.parse(result.endedAt)<Date.parse(result.startedAt))throw new APIError(400,'Invalid episode duration.');}
 if(v.quietConfirmed!==undefined){
  if(typeof v.quietConfirmed!=='boolean'||v.quietConfirmed&&!result.endedAt)throw new APIError(400,'Invalid quiet confirmation.');
  result.quietConfirmed=v.quietConfirmed;
 }
 if(v.alertSentAt!=null)result.alertSentAt=date(v.alertSentAt);
 return result;
}
function inactivityRestartReport(value:unknown):InactivityRestartReport {
 if(typeof value!=='object'||value===null||Array.isArray(value))throw new APIError(400,'Invalid unlock report.');
 const v=value as Record<string,unknown>;
 onlyKeys(v,['lastUnlockAt','lastUnlockSource','bootAt']);
 if(!['observed','foreground','boot'].includes(String(v.lastUnlockSource)))throw new APIError(400,'Invalid unlock report.');
 const result:InactivityRestartReport={lastUnlockAt:date(v.lastUnlockAt),lastUnlockSource:v.lastUnlockSource as InactivityRestartReport['lastUnlockSource']};
 if(v.bootAt!=null)result.bootAt=date(v.bootAt);
 return result;
}
export function heartbeat(value:Record<string,unknown>):Heartbeat {
 onlyKeys(value,['listenerId','timestamp','monitoring','microphoneActive','batteryLevel','powerConnected','state','currentEpisode','episodes','appliedConfiguration','timelineEvents','detectionPaused','inactivityRestart']);
 // A pause for other audio keeps the microphone on with detection off, exactly
 // like Standby. An audio interruption has lost the microphone while recovering.
 if(value.detectionPaused!==undefined&&(!heartbeatPauseReasons.includes(value.detectionPaused as HeartbeatPauseReason)||value.monitoring!==false
  ||value.microphoneActive!==(value.detectionPaused!=='audio_interrupted')))throw new APIError(400,'Invalid detection pause.');
 if(typeof value.monitoring!=='boolean'||typeof value.powerConnected!=='boolean'||!['quiet','possibleCry','crying'].includes(String(value.state))||!Array.isArray(value.episodes)||value.episodes.length>100||(value.batteryLevel!=null&&(typeof value.batteryLevel!=='number'||value.batteryLevel<0||value.batteryLevel>1)))throw new APIError(400,'Invalid heartbeat.');
 if(value.microphoneActive!==undefined&&(typeof value.microphoneActive!=='boolean'||value.monitoring===true&&value.microphoneActive===false))throw new APIError(400,'Invalid microphone state.');
 if(value.microphoneActive===true&&value.monitoring===false&&(value.state!=='quiet'||value.currentEpisode!=null))throw new APIError(400,'Standby cannot report active detection.');
 const timelineEvents=value.timelineEvents===undefined?undefined:validateTimelineEvents(value.timelineEvents);
 const result:Heartbeat={listenerId:uuid(value.listenerId), timestamp:date(value.timestamp),monitoring:value.monitoring,powerConnected:value.powerConnected,batteryLevel:value.batteryLevel as number|null|undefined,state:value.state as Heartbeat['state'],currentEpisode:value.currentEpisode==null?null:episode(value.currentEpisode),episodes:value.episodes.map(episode)};
 if(value.microphoneActive!==undefined)result.microphoneActive=value.microphoneActive as boolean;
 if(value.detectionPaused!==undefined)result.detectionPaused=value.detectionPaused as HeartbeatPauseReason;
 if(value.inactivityRestart!=null)result.inactivityRestart=inactivityRestartReport(value.inactivityRestart);
 if(timelineEvents)result.timelineEvents=timelineEvents;
 if(value.appliedConfiguration!=null){
  if(typeof value.appliedConfiguration!=='object'||Array.isArray(value.appliedConfiguration))throw new APIError(400,'Invalid applied configuration.');
  result.appliedConfiguration=configuration(value.appliedConfiguration as Record<string,unknown>);
 }
 return result;
}
/** Corrections applied while accepting an alert, for diagnostics only. */
export interface AlertCorrections {
 /** Reported minus accepted duration, in seconds. */
 duration_s?:number;
 /** Accepted minus reported cryStartedAt, in seconds; set only when it moved. */
 start_s?:number;
 /** Unknown fields discarded (never stored). */
 ignored_fields?:number;
 /** An unsupported monitoring_failed reason was discarded. */
 reason_ignored?:boolean;
}
const alertKeys=['eventId','episodeId','listenerId','type','cryStartedAt','durationSeconds','createdAt','isRepeat','isTest','reason'];
/** Validates an alert upload. Version skew between a Listener and a manually
 * deployed Worker (an unknown field or pause reason) is corrected, never
 * rejected: a rejected cry alert is never heard. Only values no correct client
 * can send are rejected, with code `alert_invalid` so the Listener stops
 * retrying. An unsupported type is rejected without it, so it stays queued for
 * a Worker that supports it. */
export function alert(value:Record<string,unknown>):{alert:Alert;corrections?:AlertCorrections} {
 const corrections:AlertCorrections={};
 // Unknown fields are discarded: the stored payload is built from known fields only.
 const ignored=Object.keys(value).filter(key=>!alertKeys.includes(key)).length;
 if(ignored)corrections.ignored_fields=ignored;
 if(!['sustained_cry','monitoring_failed'].includes(String(value.type)))throw new APIError(400,'Unsupported alert type.','alert_unsupported');
 let reason=value.reason;
 if(reason!==undefined&&(value.type!=='monitoring_failed'||!detectionPauseReasons.includes(reason as DetectionPauseReason))){reason=undefined;corrections.reason_ignored=true;}
 if(value.isTest!==undefined&&typeof value.isTest!=='boolean')throw new APIError(400,'Invalid test flag.');
 // monitoring_failed: the Listener stopped listening without a person's Stop
 // (microphone failure/stall, termination). Its "start" is the stop time.
 if(value.type==='monitoring_failed'&&value.isTest===true||typeof value.isRepeat!=='boolean'||typeof value.durationSeconds!=='number'||!Number.isFinite(value.durationSeconds)||value.durationSeconds<0||value.durationSeconds>604800)throw new APIError(400,'Invalid alert.');
 const result:Alert={eventId:uuid(value.eventId),episodeId:uuid(value.episodeId),listenerId:uuid(value.listenerId),type:value.type as Alert['type'],cryStartedAt:date(value.cryStartedAt),durationSeconds:value.durationSeconds,createdAt:date(value.createdAt),isRepeat:value.isRepeat};
 if(value.isTest!==undefined)result.isTest=value.isTest;
 if(reason!==undefined)result.reason=reason as DetectionPauseReason;
 // Never drop a cry alert over inconsistent timing metadata: a rejected upload
 // is never heard. Both timestamps come from the Listener's clock, so the
 // elapsed time between them is authoritative.
 const elapsed=(Date.parse(result.createdAt)-Date.parse(result.cryStartedAt))/1000;
 if(Math.abs(elapsed-result.durationSeconds)>2){
  const reported=result.durationSeconds,duration=Math.min(604800,Math.max(0,elapsed));
  // Keep createdAt - cryStartedAt = durationSeconds even when clamping.
  if(duration!==elapsed){
   const start=Date.parse(result.createdAt)-duration*1000;
   corrections.start_s=(start-Date.parse(result.cryStartedAt))/1000;
   result.cryStartedAt=new Date(start).toISOString();
  }
  result.durationSeconds=duration;
  corrections.duration_s=reported-duration;
 }
 return Object.keys(corrections).length?{alert:result,corrections}:{alert:result};
}
// Parameterized admission write. A supplied credential gate keeps unauthenticated
// requests from consuming another device's budget when batched with authentication.
export function rateLimitStatement(env:Env,key:string,window:number,credential?:{id:string;hash:string},ipBudget?:{key:string;window:number;limit:number}):D1PreparedStatement {
 const gates=[...(credential?['EXISTS(SELECT 1 FROM devices WHERE id=? AND secret_hash=?)']:[]),...(ipBudget?['EXISTS(SELECT 1 FROM rate_limits WHERE key=? AND window=? AND attempts<=?)']:[])];
 const gate=gates.length?' WHERE '+gates.join(' AND '):'';
 return env.DB.prepare(`INSERT INTO rate_limits(key,window,attempts) SELECT ?,?,1${gate}
 ON CONFLICT(key) DO UPDATE SET attempts=CASE WHEN window=excluded.window THEN attempts+1 ELSE 1 END, window=excluded.window RETURNING attempts`)
  .bind(key,window,...(credential?[credential.id,credential.hash]:[]),...(ipBudget?[ipBudget.key,ipBudget.window,ipBudget.limit]:[]));
}
export async function rateLimit(env:Env, scope:string, identifier:string, limit:number, windowSeconds:number,latency?:Latency,span:Span='device_rate_limit_ms'):Promise<void> {
 const key=await sha256(`${env.PAIRING_PEPPER}|${scope}|${identifier}`);const window=Math.floor(Date.now()/1000/windowSeconds);
 const statement=()=>env.DB.prepare('INSERT INTO rate_limits(key,window,attempts) VALUES (?,?,1) ON CONFLICT(key) DO UPDATE SET attempts=CASE WHEN window=excluded.window THEN attempts+1 ELSE 1 END, window=excluded.window RETURNING attempts').bind(key,window).all<{attempts:number}>();
 const [result]=latency?await latency.db<{attempts:number}>(span,statement):[await statement()];const row=result.results[0];
 if((row?.attempts??limit+1)>limit)throw new APIError(429,'Too many requests. Try again later.');
}
function fromBase64(value:string):Uint8Array {return Uint8Array.from(atob(value),c=>c.charCodeAt(0));}
function toBase64(value:Uint8Array):string {return btoa(String.fromCharCode(...value));}
async function encryptionKey(env:Env):Promise<CryptoKey> {
 let bytes:Uint8Array;try{bytes=fromBase64(env.TOKEN_ENCRYPTION_KEY);}catch{throw new Error('Token encryption configuration missing');}
 if(bytes.length!==32)throw new Error('Token encryption configuration invalid');
 return crypto.subtle.importKey('raw',bytes,'AES-GCM',false,['encrypt','decrypt']);
}
export async function encryptToken(env:Env, token:string):Promise<string> {
 const iv=crypto.getRandomValues(new Uint8Array(12));const encrypted=await crypto.subtle.encrypt({name:'AES-GCM',iv},await encryptionKey(env),new TextEncoder().encode(token));
 return `${toBase64(iv)}.${toBase64(new Uint8Array(encrypted))}`;
}
export async function decryptToken(env:Env, encrypted:string):Promise<string> {
 const [iv,ciphertext]=encrypted.split('.');const result=await crypto.subtle.decrypt({name:'AES-GCM',iv:fromBase64(iv)},await encryptionKey(env),fromBase64(ciphertext));return new TextDecoder().decode(result);
}
export async function pushTokenHash(env:Env, encrypted:string|null):Promise<string|null> {
 if(encrypted===null)return null;
 try{return await sha256(await decryptToken(env,encrypted));}catch{return null;}
}
