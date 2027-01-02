#!/usr/bin/env node
// Verifies a deployed backend using two temporary devices. Never registers a push
// token or sends a push. A marked test event is blocked without a token and then
// deleted. Writes fallback cleanup SQL containing only generated device UUIDs.
import {randomBytes, randomUUID} from 'node:crypto';
import {writeFile} from 'node:fs/promises';

const [origin, cleanupPath] = process.argv.slice(2);
if (!origin || !cleanupPath) throw new Error('Usage: node scripts/cloudflare-smoke.mjs HTTPS_ORIGIN CLEANUP_SQL_PATH');
const url = new URL(origin);
if (url.protocol !== 'https:' || url.pathname !== '/' || url.search || url.hash || url.username || url.password) {
    throw new Error('Provide an HTTPS origin without credentials or a path.');
}
const parent = {deviceId: randomUUID(), role: 'parent', secret: randomBytes(32).toString('base64')};
const listener = {deviceId: randomUUID(), role: 'listener', secret: randomBytes(32).toString('base64')};
const ids = `'${parent.deviceId}','${listener.deviceId}'`;
const cleanup = [
    `DELETE FROM monitoring_commands WHERE parent_id IN (${ids}) OR listener_id IN (${ids});`,
    `DELETE FROM resolved_episodes WHERE parent_id IN (${ids}) OR listener_id IN (${ids});`,
    `DELETE FROM alert_snoozes WHERE parent_id IN (${ids}) OR listener_id IN (${ids});`,
    `DELETE FROM timeline_events WHERE parent_id IN (${ids}) OR listener_id IN (${ids});`,
    `DELETE FROM connection_notices WHERE parent_id IN (${ids}) OR listener_id IN (${ids});`,
    `DELETE FROM connection_states WHERE listener_id IN (${ids});`,
    `DELETE FROM events WHERE parent_id IN (${ids}) OR listener_id IN (${ids});`,
    `DELETE FROM heartbeats WHERE listener_id IN (${ids});`,
    `DELETE FROM pairs WHERE parent_id IN (${ids}) OR listener_id IN (${ids});`,
    `DELETE FROM pairing_codes WHERE parent_id IN (${ids}) OR claimed_by IN (${ids});`,
    `DELETE FROM devices WHERE id IN (${ids});`
].join('\n') + '\n';
await writeFile(cleanupPath, cleanup, {mode: 0o600, flag: 'wx'});

async function request(path, device, payload, method = 'POST') {
    const headers = {'content-type': 'application/json'};
    if (device) headers.authorization = `Bearer ${device.deviceId}.${device.secret}`;
    const response = await fetch(new URL(`/v1/${path}`, url), {
        method, headers, body: method === 'GET' ? undefined : JSON.stringify(payload ?? {}),
        signal: AbortSignal.timeout(20000)
    });
    const body = await response.json();
    return {status: response.status, body, requestId: response.headers.get('x-request-id'), diagnostics: response.headers.get('x-diagnostics-status')};
}
function check(condition, message) {if (!condition) throw new Error(message); console.log(`PASS ${message}`);}
try {
    check((await request('listener/status', null, null, 'GET')).status === 401, 'unauthenticated access rejected');
    check((await request('device/register', null, parent)).status === 200, 'parent registration');
    check((await request('device/register', null, listener)).status === 200, 'listener registration');
    const code = await request('pairing/create', parent);
    check(code.status === 200 && /^\d{6}$/.test(code.body.code), 'pairing code created');
    check((await request('pairing/claim', listener, {code: code.body.code})).status === 200, 'secure pairing claim');
    check((await request('alert-test', null, null, 'GET')).status === 401, 'configured test status requires authentication');
    for (const device of [parent, listener]) {
        const testStatus = await request('alert-test', device, null, 'GET');
        check(testStatus.status === 200 && testStatus.body.session === null, `${device.role} can check configured test status`);
    }
    const testOptions = {alarmKit: false, phone: true, watch: false, repeatInterval: 5, count: 1,
        sharedCollapseIDs: false, distinctRequestIDs: false, coalesceRepeats: false,
        groupNotifications: true, phoneHeadStartMS: 0};
    check((await request('alert-test', parent, {id: randomUUID(), configuration: {...testOptions, phone: false}})).status === 400, 'configured test rejects empty delivery selection');
    for (let attempt = 1; attempt <= 61; attempt++) {
        check((await request('alert-test', parent, {id: randomUUID(), configuration: testOptions})).status === 409, `configured test attempt ${attempt} requires phone registration without hitting the old sixty-start limit`);
    }
    check((await request('alert-test', listener, {id: randomUUID(), configuration: {...testOptions, phone: false, watch: true}})).status === 409, 'configured test requires selected Watch registration');
    const stoppedTest = await request('alert-test/stop', parent, {id: randomUUID()});
    check(stoppedTest.status === 200 && stoppedTest.body.session === null, 'configured test stop is safe without a session');
    const alarmReceipt = {eventId: randomUUID(), episodeId: randomUUID(), cycleId: randomUUID()};
    check((await request('alarm/scheduled', null, alarmReceipt)).status === 401, 'alarm scheduling receipt requires authentication');
    check((await request('alarm/scheduled', listener, alarmReceipt)).status === 403, 'Listener cannot confirm Parent alarm scheduling');
    check((await request('alarm/scheduled', parent, alarmReceipt)).status === 409, 'unknown alarm scheduling cycle rejected');
    const defaults = await request('listener/status', parent, null, 'GET');
    check(defaults.body.configuration?.alertDuration === 5 && defaults.body.configuration?.snoozeDuration === 300, 'new-device five-second threshold and five-minute snooze');
    const config = {alertDuration: 5, quietResetDuration: 20, repeatInterval: 5, absoluteThreshold: -45, snoozeDuration: 120};
    check((await request('settings', parent, config)).status === 200, 'five-second shared settings accepted');
    check((await request('settings', parent, {...config, alertDuration: 4})).status === 400, 'durations below five seconds rejected');
    for (const absoluteThreshold of [-60.01, -9.99]) {
        check((await request('settings', parent, {...config, absoluteThreshold})).status === 400, `out-of-range sound threshold ${absoluteThreshold} rejected`);
    }
    const timelineRecord = {id: randomUUID(), kind: 'monitoring_started', occurredAt: new Date().toISOString()};
    const beat = {
        listenerId: listener.deviceId, timestamp: new Date().toISOString(), monitoring: true,
        powerConnected: false, state: 'quiet', episodes: [], appliedConfiguration: config, timelineEvents: [timelineRecord]
    };
    const heartbeat = await request('listener/heartbeat', listener, beat);
    check(heartbeat.status === 200 && heartbeat.body.alertDuration === 5, 'listener receives five-second configuration');
    check(heartbeat.body.repeatInterval === 5, 'listener receives five-second repeat schedule');
    check(heartbeat.body.absoluteThreshold === -45 && !('sensitivity' in heartbeat.body), 'listener receives fixed -45 dBFS threshold without sensitivity');
    const status = await request('listener/status', parent, null, 'GET');
    check(status.status === 200 && status.body.paired && status.body.listenerId === listener.deviceId && status.body.monitoring === true, 'parent status and listener identity');
    check(Date.parse(status.body.nextHeartbeatExpectedAt) - Date.parse(status.body.lastHeartbeat) === 15000, 'next heartbeat estimate is anchored 15 seconds after server receipt');
    check(Date.parse(status.body.serverTime) >= Date.parse(status.body.lastHeartbeat), 'server clock supplied for adaptive polling');
    const repeatedStatus = await request('listener/status', parent, null, 'GET');
    check(repeatedStatus.body.nextHeartbeatExpectedAt === status.body.nextHeartbeatExpectedAt, 'repeated polling does not postpone the expected heartbeat');
    const event = {
        eventId: randomUUID(), episodeId: randomUUID(), listenerId: listener.deviceId,
        type: 'sustained_cry', cryStartedAt: new Date().toISOString(), durationSeconds: 0,
        createdAt: new Date().toISOString(), isRepeat: false
    };
    const blocked = await request('listener/event', listener, event);
    check(blocked.status === 200 && blocked.body.status === 'blocked', 'cry alert is blocked without any push token');
    const relevant = await request('listener/status', parent, null, 'GET');
    check(relevant.body.notificationRelevance?.cryEpisodeIDs?.includes(event.episodeId), 'outstanding episode is relevant for notification cleanup');
    const settledBeat = {...beat, timestamp: new Date().toISOString(), episodes: [{id: event.episodeId,
        startedAt: event.cryStartedAt, endedAt: new Date().toISOString(), quietConfirmed: true}]};
    check((await request('listener/heartbeat', listener, settledBeat)).status === 200, 'confirmed quiet episode accepted');
    const settled = await request('listener/status', parent, null, 'GET');
    const resolved = settled.body.alerts?.find(alert => alert.eventId === event.eventId);
    check(resolved?.resolvedAt && !resolved.acknowledgedAt && !settled.body.alertsMutedUntil, 'settling resolves without snoozing or acknowledgement');
    check(!settled.body.notificationRelevance?.cryEpisodeIDs?.includes(event.episodeId), 'settled episode is removed from notification relevance');
    check((await request('listener/event', listener, event)).body.status === 'resolved', 'late outbox upload cannot revive a settled episode');
    const history = await request('timeline', parent, null, 'GET');
    check(history.status === 200 && history.body.paired && history.body.events?.some(event => event.id === timelineRecord.id), 'Parent timeline includes uploaded monitoring transition');
    check((await request('timeline', listener, null, 'GET')).status === 200, 'Listener can read shared timeline');
    check((await request('timeline', null, null, 'GET')).status === 401, 'timeline requires authentication');
    check(status.body.configuration?.alertDuration === 5, 'parent sees the same five-second configuration');
    check(status.body.listenerConfiguration?.alertDuration === 5, 'Listener applied-settings acknowledgement');
    check(status.body.configuration?.absoluteThreshold === -45 && status.body.listenerConfiguration?.absoluteThreshold === -45, 'Parent sees the selected and applied fixed threshold');
    check(/^[0-9a-f-]{36}$/i.test(status.requestId ?? '') && ['recorded', 'queued', 'sampled'].includes(status.diagnostics), 'live diagnostic request reference accepted');
    check(status.body.connectionAlertsEnabled === true, 'connection alerts default on');
    check(status.body.configuration?.snoozeDuration === 120 && status.body.listenerConfiguration?.snoozeDuration === 120, 'configurable snooze syncs to Listener and Parent');
    check((await request('connection-alerts', listener, {enabled: true})).status === 403, 'connection preferences restricted to Parent');
    check((await request('connection-alerts', parent, {enabled: true})).status === 200, 'connection alert opt-in');
    check((await request('listener/status', parent, null, 'GET')).body.connectionAlertsEnabled === true, 'connection alert preference persisted');
    check((await request('connection-alerts', parent, {enabled: false})).status === 200, 'connection alert opt-out');
    const watchTest = await request('watch-test', parent, null, 'GET');
    check(watchTest.status === 200 && watchTest.body.running === false, 'Watch test timer starts stopped');
    check((await request('watch-test', listener, {running: true, interval: 5})).status === 403, 'Watch test controls restricted to Parent');
    check((await request('watch-test', parent, {running: true, interval: 5})).status === 410, 'retired server Watch timer cannot restart');
    check((await request('watch-test/push', parent)).status === 409, 'Watch test requires registered Watch before starting');
    check((await request('watch-test', parent, {running: false})).body.running === false, 'Watch test Stop is idempotent');
    const test = await request('test-push', parent);
    check(test.status === 200 && test.body.status === 'blocked', 'marked real-test route blocked safely without push tokens');
    const testStatus = await request('listener/status', parent, null, 'GET');
    check(testStatus.body.alerts?.filter(alert => alert.isTest === true).length === 1, 'test event clearly marked in Parent status');
    const createdAt = new Date();
    const realAlert = {eventId: randomUUID(), episodeId: randomUUID(), listenerId: listener.deviceId, type: 'sustained_cry',
        cryStartedAt: new Date(createdAt.getTime() - 5000).toISOString(), durationSeconds: 5, createdAt: createdAt.toISOString(), isRepeat: false};
    const real = await request('listener/event', listener, realAlert);
    check(real.status === 200 && real.body.status === 'blocked', 'real alert schedules durable reminders without sending a push');
    check((await request('alert/acknowledge', parent, {eventId: realAlert.eventId})).status === 200, 'real alert acknowledgement starts configured snooze');
    const snoozed = await request('listener/status', parent, null, 'GET');
    const remaining = Date.parse(snoozed.body.alertsMutedUntil) - Date.now();
    check(remaining > 110000 && remaining <= 120000, 'selected two-minute snooze is active on the live backend');
    check((await request('alert/acknowledge', parent, {eventId: realAlert.eventId})).status === 200, 'duplicate real acknowledgement accepted safely');
    const repeatedAcknowledgement = await request('listener/status', parent, null, 'GET');
    check(repeatedAcknowledgement.body.alertsMutedUntil === snoozed.body.alertsMutedUntil, 'duplicate acknowledgement does not extend snooze');
    const acknowledgedHistory = await request('timeline', parent, null, 'GET');
    check(acknowledgedHistory.body.events?.filter(event => event.kind === 'alert_acknowledged' && event.episodeID === realAlert.episodeId).length === 1, 'real acknowledgement appears exactly once in timeline');
    check((await request('alert/acknowledge', parent, {eventId: testStatus.body.alerts.find(alert => alert.isTest === true).eventId})).status === 200, 'test acknowledgement accepted');
    const afterTest = await request('listener/status', parent, null, 'GET');
    check(afterTest.body.alertsMutedUntil === snoozed.body.alertsMutedUntil, 'test acknowledgement does not extend the real snooze');
    const expectedUntil = Date.parse(snoozed.body.alertsMutedUntil);
    check((await request('alert/resume', listener, {expectedUntil})).status === 200, 'paired Listener can end the shared snooze early');
    check((await request('alert/resume', parent, {expectedUntil})).status === 200, 'Parent can repeat the shared resume safely');
    const resumed = await request('listener/status', parent, null, 'GET');
    check(Date.parse(resumed.body.alertsMutedUntil) <= Date.now() && Date.parse(resumed.body.alertsMutedUntil) < expectedUntil, 'early resume is confirmed by authoritative status');
    const nextCreatedAt = new Date();
    const nextAlert = {...realAlert, eventId: randomUUID(), episodeId: randomUUID(),
        cryStartedAt: new Date(nextCreatedAt.getTime() - 5000).toISOString(), createdAt: nextCreatedAt.toISOString()};
    check((await request('listener/event', listener, nextAlert)).status === 200, 'subsequent cry accepted');
    check((await request('alert/acknowledge', parent, {eventId: nextAlert.eventId})).status === 200, 'subsequent acknowledgement creates a new snooze');
    const nextSnooze = await request('listener/status', parent, null, 'GET');
    check(Date.parse(nextSnooze.body.alertsMutedUntil) > expectedUntil, 'new snooze has a later deadline');
    check((await request('alert/resume', parent, {expectedUntil})).status === 200, 'stale resume is accepted idempotently');
    check((await request('listener/status', parent, null, 'GET')).body.alertsMutedUntil === nextSnooze.body.alertsMutedUntil, 'stale resume cannot cancel a newer snooze');
    const startID = randomUUID();
    const startRequest = await request('monitoring', parent, {id: startID, enabled: true});
    check(startRequest.status === 200 && startRequest.body.status === 'pending', 'remote Start waits for Listener confirmation');
    check((await request('listener/status', listener, null, 'GET')).body.monitoringCommand?.id === startID, 'paired Listener receives monitoring request');
    check((await request('monitoring/complete', parent, {id: startID, succeeded: true})).status === 403, 'Parent cannot impersonate Listener confirmation');
    check((await request('monitoring/complete', listener, {id: startID, succeeded: false})).status === 200, 'Listener can report a failed start');
    check((await request('listener/status', parent, null, 'GET')).body.monitoringCommand?.status === 'failed', 'failed remote Start is visible to Parent');
    const stopID = randomUUID();
    check((await request('monitoring', parent, {id: stopID, enabled: false})).body.status === 'pending', 'remote Stop is accepted');
    check((await request('monitoring/complete', listener, {id: stopID, succeeded: true})).status === 200, 'Listener confirms Stop');
    check((await request('listener/heartbeat', listener, {...beat, monitoring: false})).status === 200, 'Listener reports stopped microphone');
    const stopped = await request('listener/status', parent, null, 'GET');
    check(stopped.body.monitoring === false && stopped.body.monitoringCommand?.status === 'applied', 'Parent sees confirmed Stop and truthful microphone state');
    check((await request('listener/heartbeat', listener, {...beat, monitoring: false, microphoneActive: true})).status === 200, 'Listener reports standby with active microphone');
    const standby = await request('listener/status', parent, null, 'GET');
    check(standby.body.monitoring === false && standby.body.microphoneActive === true, 'Parent sees standby capture separately from detection');
    const localStartID = randomUUID();
    check((await request('monitoring', listener, {id: localStartID, enabled: true})).body.status === 'applied', 'local Listener controls remain supported');
    await request('monitoring', parent, {id: stopID, enabled: false});
    check((await request('listener/status', parent, null, 'GET')).body.monitoringCommand?.id === localStartID, 'retried Stop cannot override a newer local action');
    check((await request('pairing/remove', parent)).status === 200, 'authenticated unpair and shared-history cleanup');
    check((await request('listener/status', listener, null, 'GET')).body.paired === false, 'counterpart observes revoked pairing');
    check((await request('listener/heartbeat', listener, beat)).status === 409, 'revoked Listener cannot update old pair');
    const replacement = await request('pairing/create', parent);
    check(replacement.status === 200 && (await request('pairing/claim', listener, {code: replacement.body.code})).status === 200, 'replacement pairing succeeds');
    const fresh = await request('listener/status', parent, null, 'GET');
    check(fresh.body.alerts?.length === 0 && fresh.body.lastHeartbeat === null, 'old alerts and heartbeat do not reappear');
    check((await request('device/delete', listener)).status === 200, 'Listener registration and shared data deleted');
    check((await request('listener/status', listener, null, 'GET')).status === 401, 'deleted device credential revoked');
    check((await request('device/delete', parent)).status === 200, 'temporary Parent registration deleted');
    console.log('All temporary devices and shared metadata deleted through the authenticated API. No push tokens were registered and no push was sent. Fallback cleanup SQL is available.');
} catch (error) {
    console.error(`Smoke check failed: ${error instanceof Error ? error.message : 'unknown failure'}. Cleanup SQL remains available.`);
    process.exitCode = 1;
} finally {
    let cleanupFailed = false;
    for (const device of [listener, parent]) {
        try {
            const result = await request('device/delete', device);
            if (result.status !== 200 && result.status !== 401) cleanupFailed = true;
        } catch { cleanupFailed = true; }
    }
    if (cleanupFailed) {
        console.error(`Temporary-device cleanup incomplete. Apply the generated cleanup SQL: ${cleanupPath}`);
        process.exitCode = 1;
    } else console.log('PASS temporary-device cleanup completed');
}
