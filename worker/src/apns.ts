import type {PushSchedule} from './notification-coordination';
import {decryptToken} from './security';
import type {Alert,Env} from './types';
import {PushPreparationError,type Outcome} from './diagnostics';
import {Latency,appleReasons,type AppleReason} from './latency';
import {providerTokens} from './provider-token';

export type PushResult = {status:'sent'|'retry'|'blocked'|'uncertain'|'failed';reason?:Outcome;httpStatus?:number};
export interface PushIdentityOptions {distinctRequestID?:boolean;separateCollapseIDs?:boolean;collapseID?:string;threadID?:string;configuredTest?:boolean;alarmExtension?:boolean}
export async function apnsToken(env:Env,latency?:Latency):Promise<string> {
 return providerTokens.get(env,latency);
}
export function payload(alert:Alert) {
 const minutes=Math.floor(alert.durationSeconds/60);const seconds=Math.floor(alert.durationSeconds%60);
 const unit=(value:number,name:string)=>`${value} ${name}${value===1?'':'s'}`;
 const duration=minutes>0?`${unit(minutes,'minute')}${seconds?` ${unit(seconds,'second')}`:''}`:unit(seconds,'second');
 const disconnected=alert.type==='listener_disconnected',failed=alert.type==='monitoring_failed';
 const otherAudio=failed&&alert.reason==='other_audio',restarted=disconnected&&alert.reason==='inactivity_restart';
 const title=restarted?'Nursery iPhone restarted':disconnected?'Listener connection lost':otherAudio?'Crying detection paused':failed?'Nursery monitoring stopped':alert.isTest?'Test · Crib Service':alert.isRepeat?'Repeat alert · Check on baby':'Baby is crying';
 const body=restarted?'iOS restarted it because it had not been unlocked for 3 days. Monitoring is off until someone unlocks it with Face ID or its passcode. Snooze to pause alerts for the duration chosen in Settings.':
  disconnected?`No Listener update for at least ${duration}. Check the nursery phone’s power, internet and monitoring. Snooze to pause alerts for the duration chosen in Settings.`:
  otherAudio?'Another sound is playing on the nursery iPhone, so crying is not being detected. Detection resumes by itself when the sound stops. Snooze to pause alerts for the duration chosen in Settings.':
  failed?'The nursery iPhone stopped listening unexpectedly and is not detecting crying. Tap Start on it. Snooze to pause alerts for the duration chosen in Settings.':alert.isRepeat&&!alert.isTest?'Crying was detected. Acknowledge this alert to snooze alerts for the duration chosen in Settings.':alert.isTest&&alert.isRepeat?'Repeating Watch alert test. Use Stop Watch test in iPhone Settings to end the test.':alert.isTest?`Test notification from your Listener. Simulated the ${duration} alert threshold.`:`Crying-like sound has continued for ${duration}. Started at ${new Date(alert.cryStartedAt).toISOString().slice(11,16)} UTC. Acknowledge to snooze alerts for the duration chosen in Settings.`;
 // Keep alerting metadata identical so both devices request system sound/haptics.
 // Device Silent Mode can mute audio while preserving Watch notification taps.
 return {aps:{alert:{title,body},category:'BABY_CRY_ALERT','interruption-level':'time-sensitive',sound:'default'},type:alert.type,...(disconnected?{connectionState:'offline'}:{}),eventId:alert.eventId,episodeId:alert.episodeId,cryStartedAt:alert.cryStartedAt,createdAt:alert.createdAt,durationSeconds:alert.durationSeconds,...(alert.isTest?{isTest:true}:{}),...(alert.reason?{reason:alert.reason}:{})};
}
export async function sendPush(env:Env,encryptedToken:string,alert:Alert,target:'phone'|'watch'='phone',latency=new Latency(),silentCryAlarm=false,schedule?:PushSchedule,identity:PushIdentityOptions={},alarmCycle?:string):Promise<PushResult> {
 latency.details.alarm_wake_requested=silentCryAlarm&&target==='phone'&&!alert.isTest;
 const alarmExtension=identity.alarmExtension===true&&!alert.isTest;
 latency.details.alarm_extension_requested=alarmExtension&&target==='phone';
 const diagnosticRef=latency.eventRef,deliveryAttempt=latency.deliveryAttempt;
 const correlation=diagnosticRef&&/^[0-9a-f]{64}$/.test(diagnosticRef)&&deliveryAttempt!==undefined&&Number.isSafeInteger(deliveryAttempt)&&deliveryAttempt>0&&deliveryAttempt<=1_000_000?{diagnosticRef,deliveryAttempt}:{};
 const content=payload(alert);
 // Transport and notification identities are separate controls. The logical
 // payload identity remains shared so acknowledging either copy handles one event.
 const requestID=identity.distinctRequestID?crypto.randomUUID():alert.eventId;
 if(identity.distinctRequestID){latency.details.apns_id_mode='distinct_request';latency.details.apns_request_id=requestID;}
 // Every repeat is a new notification. Only retries of the same event share an
 // identity; episode-wide replacement could merge distinct reminders.
 const collapseBase=identity.collapseID??alert.eventId;
 const collapseID=identity.separateCollapseIDs?`${target}:${collapseBase}`:collapseBase;
 if(identity.separateCollapseIDs){latency.details.apns_collapse_mode='target_scoped';latency.details.apns_collapse_basis=collapseBase===alert.episodeId?'episode':'event';}
 return sendNotification(env,encryptedToken,requestID,{...content,...correlation,
  ...(identity.configuredTest?{configuredAlertTest:true,aps:{...content.aps,
   alert:{title:'Test · Crib Service',body:'Configured alert test. Stop further repetitions from Test alert on either iPhone.'},
   ...(identity.threadID?{'thread-id':identity.threadID}:{})}}:{}),
  // Keep both payloads identical for Apple's companion coordination, including
  // phone-only processing markers. Watch decoding ignores those markers; only
  // the iOS app/extension schedules AlarmKit. Normal sound/haptics stay enabled.
  ...(silentCryAlarm&&!alert.isTest?{silentCryAlarm:true,...(alarmCycle?{alarmCycleId:alarmCycle}:{}),aps:{...content.aps,'content-available':1}}:{}),
  // The Parent's notification extension schedules the same alarm without an app wake.
  ...(alarmExtension?{alarmExtension:true,aps:{...content.aps,...(silentCryAlarm?{'content-available':1}:{}),'mutable-content':1}}:{})
 // Real repeats keep the first alert's lifetime. While a device is offline APNs
 // stores only its newest notification, so a short-lived repeat would replace the
 // stored first alert and then expire, leaving nothing to deliver on reconnect.
 // Test repeats (Watch tests) stay short so a late test never reaches a parent.
 },target,identity.configuredTest?60:alert.isTest&&alert.isRepeat?15:3600,collapseID,latency,schedule);
}
// The single AlarmKit wake request for real and configured-test alerts. A test
// carries the same marker and takes the same Parent path; it is labelled and
// soundless so the test isolates the alarm from ordinary notification alerting.
export async function sendSilentCryAlarmPush(env:Env,encryptedToken:string,alert:Alert,latency=new Latency(),alarmCycle?:string,collapseID=alert.episodeId,
 methods:{appWake:boolean;extension:boolean}={appWake:true,extension:false}):Promise<PushResult> {
 latency.details.alarm_wake_requested=methods.appWake&&!alert.isTest;
 latency.details.alarm_extension_requested=methods.extension;
 const content=payload(alert);
 const aps=alert.isTest?{alert:{title:'Test · AlarmKit',body:'Configured test. The Parent will start a silent alarm for your Watch. Stop it there to end this round.'},
  category:content.aps.category,'interruption-level':content.aps['interruption-level']}:content.aps;
 // Separate APNs request ID, preserving event/episode identity for acknowledgement.
 // Each selected method has its own marker; the Parent keeps one alarm per episode.
 return sendNotification(env,encryptedToken,crypto.randomUUID(),{...content,...(alert.isTest?{configuredAlertTest:true}:{}),
  ...(methods.appWake?{silentCryAlarm:true,...(alarmCycle?{alarmCycleId:alarmCycle}:{})}:{}),...(methods.extension?{alarmExtension:true}:{}),
  aps:{...aps,...(methods.appWake?{'content-available':1}:{}),...(methods.extension?{'mutable-content':1}:{})}},'phone',60,collapseID,latency);
}
/** A plain, non-Time-Sensitive banner on a caregiver's iPhone only: Sleep Focus may hold it. */
export type RestartWarningKind='heads_up'|'reminder'|'home:1'|'home:2'|'home:3';
export async function sendRestartWarning(env:Env,encryptedToken:string,kind:RestartWarningKind,clock:string,restartMs:number,latency=new Latency()):Promise<PushResult> {
 const repeat=kind==='home:2'||kind==='home:3';
 const title=kind==='reminder'?`Nursery iPhone restarts around ${clock}`:repeat?`Reminder: unlock the nursery iPhone before ${clock}`:`Unlock the nursery iPhone before ${clock}`;
 const body=kind==='reminder'?'Unlock it with Face ID or its passcode now, or monitoring stops until someone does.'
  :repeat?`It still hasn’t been unlocked. Unlock it with Face ID or its passcode to keep monitoring past ${clock}.`
  :kind==='home:1'?`You’re on the home Wi-Fi. iOS will restart it around ${clock} because it hasn’t been unlocked for nearly 3 days, and monitoring stops until someone unlocks it.`
  :`It hasn’t been unlocked for nearly 3 days, so iOS will restart it around ${clock}. Monitoring stops then until someone unlocks it with Face ID or its passcode.`;
 const id=crypto.randomUUID(),expiration=Math.max(60,Math.floor((restartMs-Date.now())/1000));
 return sendNotification(env,encryptedToken,id,{aps:{alert:{title,body},'thread-id':'listener-restart','interruption-level':'active',sound:'default'},type:'listener_restart_warning'},'phone',expiration,id,latency);
}
/** Silent: wakes the Parent app for one status request, so the server sees its network. */
export async function sendNetworkCheckIn(env:Env,encryptedToken:string,latency=new Latency()):Promise<PushResult> {
 const id=crypto.randomUUID();
 return sendNotification(env,encryptedToken,id,{aps:{'content-available':1},networkCheckIn:true},'phone',15*60,id,latency,undefined,undefined,'background');
}
export async function sendConnectionPush(env:Env,encryptedToken:string,id:string,state:'offline'|'stopped',target:'phone'|'watch',latency=new Latency()):Promise<PushResult> {
 const title=state==='stopped'?'Listener monitoring stopped':'Listener connection lost';
 const body=state==='stopped'?'The Listener reports that monitoring has stopped. Check the nursery phone.':'No Listener update for at least 3 minutes. Check power, internet, and monitoring.';
 return sendNotification(env,encryptedToken,id,{aps:{alert:{title,body},'thread-id':'listener-connection','interruption-level':'time-sensitive',sound:'default'},connectionState:state},target,180,id,latency);
}
// Fixed, separate topic for the standalone proof of concept. Reuse the existing
// provider-token authority so the experiment cannot introduce JWT churn.
export async function sendWatchLatencyProbe(env:Env,encryptedToken:string,eventId:string,createdAt:string,latency:Latency):Promise<PushResult> {
 return sendNotification(env,encryptedToken,eventId,{aps:{alert:{title:'Test · Wrist Probe',body:'Standalone direct Watch notification'},
  sound:'default','interruption-level':'time-sensitive'},eventId,createdAt,isTest:true},'watch',60,eventId,latency,undefined,
  'com.jordanerenrich.cribservice.latencyprobe');
}
async function sendNotification(env:Env,encryptedToken:string,id:string,content:unknown,target:'phone'|'watch',expiration:number,collapseId=id,latency=new Latency(),schedule?:PushSchedule,topic?:string,pushType:'alert'|'background'='alert'):Promise<PushResult> {
 // Errors before fetch are known not to have sent a notification and can safely retry.
 let deviceToken:string,jwt:string;
 try {deviceToken=await latency.measure('token_decrypt_ms',()=>decryptToken(env,encryptedToken));}catch{throw new PushPreparationError('token_decryption');}
 try {jwt=await latency.measure('provider_sign_ms',()=>apnsToken(env,latency));}catch{throw new PushPreparationError('provider_signing');}
 if(!['development','production'].includes(env.APNS_ENVIRONMENT))throw new PushPreparationError('apns_environment');
 const configured=env.APNS_ENVIRONMENT as 'development'|'production';
 if(schedule?.beforeRequest)await schedule.beforeRequest();
 schedule?.requestStarted?.();
 const headers={authorization:`bearer ${jwt}`,'apns-topic':topic??env.APNS_BUNDLE_ID+(target==='watch'?'.watchkitapp':''),'apns-push-type':pushType,'apns-priority':pushType==='background'?'5':'10','apns-id':id,'apns-collapse-id':collapseId,'apns-expiration':String(Math.floor(Date.now()/1000)+expiration),'content-type':'application/json'};
 const body=JSON.stringify(content);
 const first=await post(configured,deviceToken,headers,body,latency);
 if(first.appleReason!=='BadDeviceToken')return first.result;
 // Apple also answers BadDeviceToken when the token belongs to the other APNs
 // environment (a production-signed build against a development Worker, or
 // the reverse). That rejection is definite, so one attempt on the other host
 // cannot duplicate a notification, and it keeps a valid token from deletion.
 latency.details.apns_environment_fallback=true;
 const other=await post(configured==='production'?'development':'production',deviceToken,headers,body,latency);
 // A signing key limited to one environment is refused by the other host. The
 // token is then genuinely bad for this Worker: keep the original rejection.
 return other.result.reason==='provider_configuration'?first.result:other.result;
}
async function post(environment:'development'|'production',deviceToken:string,headers:Record<string,string>,body:string,latency:Latency):Promise<{result:PushResult;appleReason?:AppleReason}> {
 const host=environment==='production'?'api.push.apple.com':'api.sandbox.push.apple.com';
 let response:Response;
 const signal=AbortSignal.timeout(10000);
 latency.details.apns_environment=environment;
 latency.details.apns_reason=undefined;
 latency.details.apns_started_at_ms=Date.now();
 try {
  response=await latency.measure('apns_fetch_ms',()=>fetch(`https://${host}/3/device/${deviceToken}`,{method:'POST',headers,body,signal}));
  latency.details.apns_response_at_ms=Date.now();
  latency.details.apns_unique_id=response.headers.get('apns-unique-id')??undefined;
 }catch{latency.details.transport=signal.aborted?'timeout':'network';return {result:{status:'uncertain',reason:'transport_unknown'}};}
 const httpStatus=response.status;
 if(response.status===200){
  // Acceptance is final. Release an unused response stream without letting
  // cleanup failure/delay change it into an ambiguous send or hold the alarm.
  try{void response.body?.cancel().catch(()=>{});}catch{/* Cleanup is best effort. */}
  return {result:{status:'sent',httpStatus}};
 }
 const reason=await latency.measure('apns_body_ms',()=>appleReason(response));
 latency.details.apns_reason=reason;
 const result=(value:PushResult)=>({result:value,appleReason:reason});
 if(response.status===429)return result({status:'retry',reason:'apns_429',httpStatus});
 if(response.status===500)return result({status:'retry',reason:'apns_500',httpStatus});
 if(response.status===503)return result({status:'retry',reason:'apns_503',httpStatus});
 if(['BadDeviceToken','DeviceTokenNotForTopic','Unregistered','ExpiredToken'].includes(reason))return result({status:'blocked',reason:'invalid_device_token',httpStatus});
 if(['ExpiredProviderToken','InvalidProviderToken','Forbidden','TopicDisallowed'].includes(reason))return result({status:'retry',reason:'provider_configuration',httpStatus});
 const reasons:Record<string,Outcome>={BadTopic:'bad_topic',MissingTopic:'missing_topic',BadPriority:'bad_priority',BadExpirationDate:'bad_expiration',PayloadEmpty:'bad_payload',PayloadTooLarge:'payload_too_large'};
 const safeReason=Object.hasOwn(reasons,reason)?reasons[reason]:'apns_rejected';
 return result({status:'failed',reason:safeReason,httpStatus});
}

// Rejection bodies are untrusted. Bound reads and keep only Apple's fixed codes.
async function appleReason(response:Response):Promise<AppleReason> {
 const reader=response.body?.getReader();if(!reader)return 'unreadable';
 try {
  let text='',size=0;const decoder=new TextDecoder();
  while(true){const {done,value}=await reader.read();if(done)break;size+=value.byteLength;if(size>4096)return 'unreadable';text+=decoder.decode(value,{stream:true});}
  text+=decoder.decode();
  const reason=(JSON.parse(text) as {reason?:unknown}).reason;
  return typeof reason==='string'&&appleReasons.includes(reason as AppleReason)?reason as AppleReason:'unknown';
 }catch{return 'unreadable';}finally{await reader.cancel().catch(()=>{});}
}
