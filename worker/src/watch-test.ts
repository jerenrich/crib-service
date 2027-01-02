import {APIError,requireRole,type Device,type Env,type Alert} from './types';
import {pairFor} from './devices';
import {sendPush,type PushResult} from './apns';
import {Latency} from './latency';
import {configuration} from './security';
import type {Family} from './caregivers';
import {eventReference,recordDiagnostic,PushPreparationError} from './diagnostics';

// Compatibility for the released server-timer UI. Starting it is no longer allowed.
export function retiredWatchTest(device:Device,value?:Record<string,unknown>) {
 requireRole(device,'parent');
 if(value?.running!==undefined&&value.running!==false)
  throw new APIError(410,'Update the iPhone app to use the phone-controlled Watch test.');
 return {running:false,interval:5};
}

// Exactly one phone-triggered attempt. No alarm, persisted event or retry outbox.
export async function sendWatchTest(env:Env,device:Device,latency=new Latency(),requestId=crypto.randomUUID()) {
 const started=Date.now();latency.details.dispatch_source='watch_test';latency.deliveryAttempt=1;
 requireRole(device,'parent');
 const pair=await latency.measure('pair_ms',()=>pairFor(env,device));
 if(!pair)throw new APIError(409,'Pair a Listener first.');
 const watch=await latency.read<{watch_push_token:string|null}>('destination_ms',env.DB.prepare(`SELECT d.watch_push_token FROM devices d JOIN pairs p ON p.parent_id=?
  WHERE d.id=? AND p.listener_id=? AND p.created_at=? AND (d.id=p.parent_id OR EXISTS(SELECT 1 FROM caregiver_families f WHERE f.owner_id=p.parent_id AND f.partner_id=d.id AND f.pair_created_at=p.created_at))`)
  .bind(pair.parent_id,device.id,pair.listener_id,pair.created_at));
 if(!watch?.watch_push_token)throw new APIError(409,'Open the Watch app and enable alerts first.');
 const now=new Date(Date.now()).toISOString();
 const alert:Alert={eventId:crypto.randomUUID(),episodeId:crypto.randomUUID(),listenerId:pair.listener_id,
  type:'sustained_cry',cryStartedAt:now,durationSeconds:0,createdAt:now,isRepeat:true,isTest:true};
 let eventRef:string|undefined;try{eventRef=await eventReference(env,alert.eventId);latency.eventRef=eventRef;}catch{/* Best effort. */}
 let result:PushResult;
 try{result=await sendPush(env,watch.watch_push_token,alert,'watch',latency);}
 catch(error){latency.failure(error);result={status:'retry',reason:error instanceof PushPreparationError?error.code:'apns_configuration'};}
 latency.details.push_outcome=result.status;
 await recordDiagnostic(env,{requestId,started,operation:'watch_test_dispatch',stage:'push',outcome:result.reason??result.status,eventRef,target:'watch',attempt:1,httpStatus:result.httpStatus,details:latency.details});
 if(result.status!=='sent')throw new APIError(503,'Watch test delivery could not be confirmed. The test has stopped; try again.');
 return {ok:true};
}

// A partner's own test: addressed to and confirmed by that caregiver, never the
// owner. Recorded for test history and acknowledgement. Like a configured test it
// is sent once and stays out of the retry outbox, which delivers to the owner.
export async function sendPartnerTest(env:Env,device:Device,family:Family,requestId=crypto.randomUUID(),latency=new Latency()) {
 requireRole(device,'parent');
 const target=await env.DB.prepare(`SELECT p.listener_id,o.config,d.push_token,d.watch_push_token FROM caregiver_families f
  JOIN pairs p ON p.parent_id=f.owner_id AND p.created_at=f.pair_created_at JOIN devices o ON o.id=f.owner_id JOIN devices d ON d.id=f.partner_id
  WHERE f.owner_id=? AND f.partner_id=?`).bind(family.owner_id,device.id).first<{listener_id:string;config:string;push_token:string|null;watch_push_token:string|null}>();
 if(!target)throw new APIError(409,'Pairing changed. Refresh and pair again.');
 const now=Date.now(),duration=configuration(JSON.parse(target.config)).alertDuration;
 const alert:Alert={eventId:crypto.randomUUID(),episodeId:crypto.randomUUID(),listenerId:target.listener_id,type:'sustained_cry',
  cryStartedAt:new Date(now-duration*1000).toISOString(),durationSeconds:duration,createdAt:new Date(now).toISOString(),isRepeat:false,isTest:true,targetCaregiverId:device.id};
 let eventRef:string|undefined;try{eventRef=await eventReference(env,alert.eventId);latency.eventRef=eventRef;}catch{/* Best effort. */}
 const destinations=([['phone',target.push_token],['watch',target.watch_push_token]] as const).filter(([,token])=>token!==null);
 if(!destinations.length)throw new APIError(409,'Enable notifications on this iPhone or its Watch before testing.');
 // A crash during the sends leaves the event uncertain, never pending.
 const inserted=await env.DB.prepare(`INSERT INTO events(event_id,episode_id,listener_id,parent_id,is_repeat,payload,status,attempts,created_at)
  SELECT ?,?,?,?,0,?,?,1,? WHERE EXISTS(SELECT 1 FROM caregiver_families f JOIN pairs p ON p.parent_id=f.owner_id AND p.created_at=f.pair_created_at
   WHERE f.owner_id=? AND f.partner_id=? AND p.listener_id=?)`)
  .bind(alert.eventId,alert.episodeId,alert.listenerId,family.owner_id,JSON.stringify(alert),'uncertain',now,family.owner_id,device.id,alert.listenerId).run();
 if(!inserted.meta.changes)throw new APIError(409,'Pairing changed. Refresh and pair again.');
 const results=await Promise.all(destinations.map(async([destination,token])=>{
  const timing=new Latency(),started=Date.now();timing.eventRef=eventRef;timing.deliveryAttempt=1;
  let result:PushResult;
  // Same notification identities as this caregiver's real alerts.
  try{result=await sendPush(env,token!,alert,destination,timing,false,undefined,{separateCollapseIDs:true});}
  catch(error){timing.failure(error);result={status:'failed',reason:error instanceof PushPreparationError?error.code:'apns_configuration'};}
  timing.details.push_outcome=result.status;
  if(result.reason==='invalid_device_token'){
   const column=destination==='phone'?'push_token':'watch_push_token';
   await env.DB.prepare(`UPDATE devices SET ${column}=NULL WHERE id=? AND ${column}=?`).bind(device.id,token).run();
  }
  await recordDiagnostic(env,{requestId,started,operation:'watch_test_dispatch',stage:'push',outcome:result.reason??result.status,eventRef,target:destination,attempt:1,httpStatus:result.httpStatus,details:timing.details});
  return result.status;
 }));
 const status=results.every(result=>result==='sent')?'sent':results.includes('sent')||results.includes('uncertain')?'uncertain':'failed';
 await env.DB.prepare('UPDATE events SET status=?,sent_at=? WHERE event_id=?').bind(status,status==='sent'?new Date().toISOString():null,alert.eventId).run();
 // Nothing retries this test, so never let the app wait for a device that was not sent one.
 const unsent=destinations.filter((_,index)=>!['sent','uncertain'].includes(results[index])).map(([destination])=>destination==='phone'?'iPhone':'Watch');
 if(unsent.length)throw new APIError(503,`The test notification could not be sent to your ${unsent.join(' or ')}. Try again.`);
 return {status};
}
