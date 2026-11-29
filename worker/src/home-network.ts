import type {Device,Env} from './types';

// Whether a caregiver is home, judged without location permission: their
// iPhone reaches the server from the same network as the Listener. Only a keyed
// hash of the network is stored, enough to compare two devices, not to recover
// the address. IPv4 uses the address (home NAT), IPv6 its /64 prefix.

export type NetworkFamily='v4'|'v6';
export type NetworkColumns=Pick<Device,'network_v4'|'network_v4_at'|'network_v6'|'network_v6_at'>;
/** A stored hash is rewritten when it changes, or at most every 2 minutes otherwise. */
export const networkWriteIntervalMs=2*60_000;
/** How recently both devices must have been seen on a network for it to count. */
export const homeFreshnessMs=15*60_000;

export function networkPrefix(ip:string|null|undefined):{family:NetworkFamily;prefix:string}|null {
 if(!ip)return null;
 const mapped=/^::ffff:(\d{1,3}(?:\.\d{1,3}){3})$/i.exec(ip);
 const v4=mapped?.[1]??ip;
 if(/^\d{1,3}(\.\d{1,3}){3}$/.test(v4)&&v4.split('.').every(part=>Number(part)<=255))return {family:'v4',prefix:v4};
 if(!/^[0-9a-f:]+$/i.test(ip)||!ip.includes(':'))return null;
 const halves=ip.toLowerCase().split('::');if(halves.length>2)return null;
 const head=halves[0]?halves[0].split(':'):[],tail=halves.length===2&&halves[1]?halves[1].split(':'):[];
 const missing=8-head.length-tail.length;if(missing<0||(halves.length===1&&missing!==0))return null;
 const groups=[...head,...Array(missing).fill('0'),...tail];
 if(groups.some(group=>group.length>4))return null;
 return {family:'v6',prefix:groups.slice(0,4).map(group=>group.padStart(4,'0')).join(':')};
}
export async function networkHash(env:Env,prefix:string):Promise<string> {
 const key=await crypto.subtle.importKey('raw',new TextEncoder().encode(`${env.PAIRING_PEPPER}|home-network`),{name:'HMAC',hash:'SHA-256'},false,['sign']);
 const mac=new Uint8Array(await crypto.subtle.sign('HMAC',key,new TextEncoder().encode(prefix)));
 return [...mac.slice(0,16)].map(byte=>byte.toString(16).padStart(2,'0')).join('');
}
/** Record which network this device is on. Cheap when nothing changed. */
export async function observeNetwork(env:Env,device:Device,ip:string|null,now=Date.now()):Promise<void> {
 const network=networkPrefix(ip);if(!network)return;
 const hash=await networkHash(env,network.prefix);
 const column=network.family==='v4'?'network_v4':'network_v6';
 if(device[column]===hash&&now-(device[`${column}_at`]??0)<networkWriteIntervalMs)return;
 await env.DB.prepare(`UPDATE devices SET ${column}=?,${column}_at=? WHERE id=?`).bind(hash,now,device.id).run();
}
function fresh(at:number|null|undefined,now:number,within:number) {return at!=null&&now-at<=within;}
/** Both devices were recently on the same network, in either address family. */
export function sameNetwork(a:NetworkColumns,b:NetworkColumns,now=Date.now(),within=homeFreshnessMs):boolean {
 return (['v4','v6'] as const).some(family=>{
  const hash=a[`network_${family}`];
  return !!hash&&hash===b[`network_${family}`]&&fresh(a[`network_${family}_at`],now,within)&&fresh(b[`network_${family}_at`],now,within);
 });
}
export function networkSeenAt(device:NetworkColumns):number {return Math.max(device.network_v4_at??0,device.network_v6_at??0);}
