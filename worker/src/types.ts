import type {TimelineEvent} from './timeline';
export interface Env {
 CF_VERSION_METADATA?: {id:string};
 DB: D1Database;
 ALERT_REMINDERS: DurableObjectNamespace;
 ALERT_TESTS: DurableObjectNamespace;
 LIVE_SOUND: DurableObjectNamespace;
 APNS_PROVIDER_TOKENS: DurableObjectNamespace;
 APNS_KEY_ID: string;
 APNS_TEAM_ID: string;
 APNS_PRIVATE_KEY: string;
 APNS_BUNDLE_ID: string;
 APNS_ENVIRONMENT: 'development' | 'production';
 WATCH_PHONE_HEAD_START_PARENT_ID?:string;
 WATCH_PHONE_HEAD_START_MS?:string;
 PHONE_HEAD_START_TEST_PARENT_ID?:string;
 WATCH_LATENCY_PROBE_PARENT_ID?:string;
 WATCH_ONLY_PARENT_ID?:string;
 PHONE_ONLY_TEST_PARENT_ID?:string;
 DISTINCT_APNS_ID_TEST_PARENT_ID?:string;
 SEPARATE_COLLAPSE_ID_TEST_PARENT_ID?:string;
 TOKEN_ENCRYPTION_KEY: string;
 PAIRING_PEPPER: string;
}
export interface Device { id: string; role: 'parent' | 'listener'; secret_hash: string; push_token: string | null; config: string; time_zone?: string | null; network_v4?: string | null; network_v4_at?: number | null; network_v6?: string | null; network_v6_at?: number | null; network_check_in_at?: number | null; familyAuthorization?:{memberId:string;pairCreatedAt:number};listenerAuthorization?:{listenerId:string;pairCreatedAt:number} }
export interface Configuration { alertDuration: number; quietResetDuration: number; repeatInterval?: number | null; absoluteThreshold: number; snoozeDuration: number }
export const defaultConfiguration: Configuration = {alertDuration:5, quietResetDuration:20, repeatInterval:5, absoluteThreshold:-35, snoozeDuration:60};
export interface Episode {id:string; startedAt:string; endedAt?:string|null; alertSentAt?:string|null; quietConfirmed?:boolean}
export interface Heartbeat {listenerId:string; timestamp:string; monitoring:boolean; microphoneActive?:boolean; batteryLevel?:number|null; powerConnected:boolean; state:'quiet'|'possibleCry'|'crying'; currentEpisode?:Episode|null; episodes:Episode[]; appliedConfiguration?:Configuration;timelineEvents?:TimelineEvent[];detectionPaused?:HeartbeatPauseReason;inactivityRestart?:InactivityRestartReport}
/** When the Listener iPhone was last seen unlocked; iOS restarts it about 72 h later (inactivity reboot). */
export interface InactivityRestartReport {lastUnlockAt:string; lastUnlockSource:'observed'|'foreground'|'boot'; bootAt?:string}
export interface Alert { eventId:string; episodeId:string; listenerId:string; type:'sustained_cry'|'listener_disconnected'|'monitoring_failed'; cryStartedAt:string; durationSeconds:number; createdAt:string; isRepeat:boolean; isTest?:boolean;targetCaregiverId?:string;reason?:DetectionPauseReason|'inactivity_restart' }
/** Why a microphone-on Listener is not detecting: another app or system sound is
 playing on it, so its own speaker output would be scored as crying. */
export type DetectionPauseReason='other_audio';
export const detectionPauseReasons:readonly DetectionPauseReason[]=['other_audio'];
/** Heartbeat-only reason: the audio session was interrupted (a call, Siri, Find
 my) or capture stopped without a person's Stop, and the Listener is recovering.
 The microphone is off, but the nursery still counts as covered, so a Listener
 that then goes silent raises a connection-loss alert. */
export type HeartbeatPauseReason=DetectionPauseReason|'audio_interrupted';
export const heartbeatPauseReasons:readonly HeartbeatPauseReason[]=[...detectionPauseReasons,'audio_interrupted'];
/** Advertised on every response; Listeners send pause fields only when present.
 * `audio-interruption`: heartbeats may report `detectionPaused:'audio_interrupted'`.
 * `heartbeat-start`: a monitoring heartbeat after an applied Stop records a Start. */
export const serverFeatures='detection-pause,audio-interruption,heartbeat-start,unlock-tracking';
export interface StoredEvent {event_id:string; episode_id:string; listener_id:string; parent_id:string; payload:string; status:string; attempts:number; next_attempt:number; lease_until:number|null; created_at:number; sent_at:string|null; acknowledged_at:string|null; resolved_at:string|null; push_target:'phone'|'watch'|null; last_error:string|null;claim_id?:string|null;delivery_state?:string|null;delivery_mode?:'watch_only'|null;caregiver_plan?:string|null}
/** `code` is a stable machine-readable reason returned with the error message. */
export class APIError extends Error { constructor(public status:number, message:string, public code?:string) {super(message)} }
export function requireRole(device:Device, role:Device['role']) {if (device.role !== role) throw new APIError(403,'This device role cannot use this endpoint.');}
