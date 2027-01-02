import AVFoundation
import Foundation
import LocalAuthentication
import Observation
import UIKit

@MainActor @Observable final class AppModel {
    var role: DeviceRole?
    var safetyAccepted: Bool
    var configuration = MonitoringConfiguration()
    var backendURL: String
    var monitoring = false {
        didSet {
            guard monitoring != oldValue else { return }
            audio.setClassificationEnabled(monitoring)
            if !monitoring { log.resetClassifierRecovery() }
            log.soundAnalysis.monitoring(monitoring, at: currentTime())
        }
    }
    private(set) var microphoneActive = false
    private var detectionPaused = false
    @ObservationIgnored private var detectionStartedAt: Date?
    var standby: Bool { microphoneActive && detectionPaused }
    /// The microphone runs, but detection is paused while another sound plays on
    /// this iPhone. Unlike Standby nobody asked for it, so it alerts after a minute.
    private(set) var otherAudioPaused = false
    @ObservationIgnored private var otherAudioSince: Date?
    var starting = false
    var recoveringAudio = false
    var paired = false
    var error: String?
    var audioStatus = "Stopped"
    var deliveryStatus = "Not connected"
    /// The Worker's message for the latest rejected alert, until an alert is accepted.
    private var lastAlertRejection: String?
    var stoppingAlerts = false
    var resumingAlerts = false
    /// The longer snooze being requested, so its button can show progress.
    private(set) var extendingSnooze: TimeInterval?
    var acknowledgingAlert = false
    var retryingConnection = false
    var connectionRetryMessage: String?
    var sendingTestPush = false
    var testPushStatus: String?
    private(set) var watchTestRunning = false
    private(set) var watchTestInterval = 5.0
    @ObservationIgnored private var watchTestRequestTask: Task<Void, Never>?
    @ObservationIgnored private var nextWatchTestAt: Date?
    @ObservationIgnored private var watchTestGeneration = 0
    private(set) var watchTestError: String?
    var pairingError: String?
    var pairingCode: PairingCode?
    var parentStatus: ParentStatus? {
        didSet {
            if parentStatus?.paired == false || (parentMonitoringPairingID != nil && parentMonitoringPairingID != parentStatus?.pairingID && parentStatus != nil) {
                clearLiveSound()
            }
            if let status = parentStatus { parentMonitoringPairingID = status.paired ? status.pairingID : nil }
            if let status = parentStatus, status.paired, let monitoring = status.monitoring, let heartbeat = status.lastHeartbeat {
                let observedAt = status.serverTime.map { currentTime().addingTimeInterval(-max(0, $0.timeIntervalSince(heartbeat))) } ?? heartbeat
                if observedAt <= currentTime().addingTimeInterval(5) {
                    parentMonitoringEvidence.receiveHeartbeat(monitoring: monitoring, microphoneActive: status.microphoneActive == true,
                        version: heartbeat, observedAt: observedAt, receivedAt: currentTime())
                }
            }
        }
    }
    private var parentMonitoringEvidence = ParentMonitoringEvidence()
    private var parentMonitoringPairingID: String?
    private(set) var listenerPairStatus: ParentStatus?
    private(set) var listenerPairStatusReceivedAt: Date?
    @ObservationIgnored private var listenerAlertGeneration = 0
    var alertStatus: ParentStatus? { role == .listener ? listenerPairStatus : parentStatus }
    var timeline: TimelineResponse? { didSet { timelineStandbyStart = timeline?.standbyStart() } }
    /// Derived once per fetched timeline; the Monitor ring reads it every tick.
    private(set) var timelineStandbyStart: StandbyStart?
    /// Local time the request behind `timeline` started. Anything that happened
    /// on the Listener after it may be missing from that page.
    private(set) var timelineRequestedAt: Date?
    @ObservationIgnored private var timelineInFlightRequestedAt: Date?
    /// A page must have been requested at or after this local time to describe
    /// the current Standby: a resume and re-pause may have happened before it.
    private(set) var standbyFreshAfter = Date.distantPast
    /// The ring may show `timelineStandbyStart`: its page postdates the last
    /// moment Standby could have restarted unseen. While a sufficiently new
    /// request is in flight the previous answer stays up, so the ring doesn't blink.
    var standbyStartIsCurrent: Bool {
        if let requested = timelineRequestedAt, requested >= standbyFreshAfter { return true }
        return loadingTimeline && (timelineInFlightRequestedAt ?? .distantPast) >= standbyFreshAfter
    }
    /// Call when Standby may have restarted unseen (Standby began, the app
    /// returned to the foreground, Monitor appeared), then fetch a page that covers it.
    func refreshStandbyStart() async {
        // One second of slack lets a refresh started by the same event (such as
        // Activity's own foreground refresh) count, instead of fetching twice.
        standbyFreshAfter = currentTime().addingTimeInterval(-1)
        await refreshTimeline(notBefore: standbyFreshAfter)
    }
    var timelineClockOffset: TimeInterval = 0
    var timelineError: String?
    var loadingTimeline = false
    @ObservationIgnored private var timelineRefreshQueued = false
    var currentDBFS: Double = -100
    var meter: [Double] = Array(repeating: -100, count: SoundLevelFrame.barCount)
    /// The baby-cry score beside each reading in `meter`, for the chart's cry lane.
    var cryTrack = CryScoreTrack()
    var chartNotificationTimes: [Date] = []
    var chartSampledAt: Date?
    private(set) var remoteSound = RemoteSoundState()
    private(set) var liveSoundConnected = false
    private(set) var nurserySound = NurserySoundState()
    private(set) var remoteNurserySound = RemoteNurserySound()
    private(set) var changingNurserySound = false
    var nurserySoundError: String?
    @ObservationIgnored private var soundControlTokens = NurserySoundControlTokens()
    @ObservationIgnored private var handledSoundCommands: [UUID] = []
    @ObservationIgnored private var soundAcknowledgement: (id: UUID, failure: String?)?
    @ObservationIgnored private var pendingSoundCommand: UUID?
    @ObservationIgnored private var soundCommandTimeout: Task<Void, Never>?
    @ObservationIgnored private var soundCommandTask: Task<Void, Never>?
    @ObservationIgnored private var soundControlGeneration = 0
    @ObservationIgnored private var soundOperationID: UUID?
    @ObservationIgnored private var activeRemoteSoundCommand: UUID?
    @ObservationIgnored private var pendingSoundRequest: NurserySoundRequest?
    @ObservationIgnored private var pendingSoundStartedAt: ContinuousClock.Instant?
    @ObservationIgnored private var activeSoundDiagnosticID: UUID?
    @ObservationIgnored private var activeSoundRequest: NurserySoundRequest?
    @ObservationIgnored private var activeSoundStartedAt: ContinuousClock.Instant?
    var batteryLevel: Double?
    var powerConnected = false
    var now = Date()
    var needsRestart = false
    var requestingMonitoring = false
    var monitoringControlError: String?
    var monitoringControlMessage: String?
    private(set) var pendingMonitoringCommand: MonitoringCommand?
    @ObservationIgnored private var monitoringControlDeadline: Date?
    @ObservationIgnored private var controlGeneration = 0
    @ObservationIgnored private var localMonitoringReport: (id: UUID, enabled: Bool)?
    @ObservationIgnored private var reportingLocalMonitoring = false
    @ObservationIgnored private var nextLocalReportAt = Date.distantPast
    /// When the unsent local report was queued (or restored at launch).
    @ObservationIgnored private var localMonitoringReportQueuedAt: Date?
    /// The latest monitoring command the server reported, and when it was requested.
    @ObservationIgnored private var observedServerCommand: (command: MonitoringCommand?, requestedAt: Date)?
    /// Listener time of the newest monitoring heartbeat the server accepted.
    @ObservationIgnored private var monitoringHeartbeatAcceptedAt: Date?
    @ObservationIgnored private var holdReleaseLogged: UUID?
    /// Set while re-registering a credential the Worker rejected; the next attempt.
    @ObservationIgnored private var reregistrationRetryAt: Date?
    @ObservationIgnored private var monitoringFailureQueued = false
    @ObservationIgnored private var recoveringSince: Date?
    /// Standby lost the microphone at this time and has not reported it yet. Playing
    /// a nursery sound restarts audio for a moment; that is not an interruption.
    @ObservationIgnored private var standbyInterruptedAt: Date?
    private static let briefStandbyInterruption: TimeInterval = 2
    var managingDevice = false
    var changingConnectionAlerts = false
    private(set) var localConnectionWarningEnabled: Bool
    private(set) var keepScreenAwake: Bool
    private(set) var parentConnectionDeadline: Date?
    private(set) var parentConnectionWarningError: String?
    var calibration = SoundCalibration()
    var calibrationPhase = "idle"
    var calibrationMessage: String?
    private var calibrationActive: Bool { ["background", "sample", "waiting"].contains(calibrationPhase) }
    let connectivity: any ConnectivityProviding
    let notifications: any NotificationProviding
    let watch: PhoneWatchBridge
    let log: DiagnosticLog
    var calibrationAudio: CalibrationAudioRecording? { audio.calibrationAudio }
    let refreshExperiment: BackgroundRefreshController?
    private var engine = CrySessionManager()
    @ObservationIgnored private var store: MetadataStore?
    @ObservationIgnored private let audio: any AudioLevelProviding
    @ObservationIgnored private let liveSound: any LiveSoundStreaming
    @ObservationIgnored private var appActive = true
    @ObservationIgnored private let alerts = AlertCoordinator()
    /// Diagnostics A/B test of capture modes on the Listener.
    private(set) var captureTestStatus: String?
    /// Diagnostics: heartbeats report a restart about 20 minutes away until this time.
    private(set) var inactivityRestartTestUntil: Date?
    @ObservationIgnored private var inactivityRestartTestUnlockAt: Date?
    @ObservationIgnored private var inactivityRestartTestStartedAt: Date?
    private(set) var captureTestRunning = false
    @ObservationIgnored private var captureTestTask: Task<Void, Never>?
    /// The last foreground restore of voice-processing capture; tests await it.
    @ObservationIgnored private(set) var voiceProcessingRestoreTask: Task<Void, Never>?
    @ObservationIgnored var captureTestTiming = (segment: Duration.seconds(15), total: Duration.seconds(120))
    @ObservationIgnored var captureTestClock: @MainActor () -> ContinuousClock.Instant = { .now }
    @ObservationIgnored var nurserySoundConfirmationTimeout = Duration.seconds(8)
    var changingCaregiverDuty = false
    var caregiverInvite: PairingCode?
    var caregiverError: String?
    @ObservationIgnored private var credential: DeviceCredential?
    @ObservationIgnored private var loopTask: Task<Void, Never>?
    @ObservationIgnored private var audioTask: Task<Void, Never>?
    @ObservationIgnored private var networkTask: Task<Void, Never>?
    @ObservationIgnored private var immediateAlertTask: Task<Void, Never>?
    @ObservationIgnored private var alertDeliveryTask: Task<Void, Never>?
    @ObservationIgnored private var alertDeliveryRequested = false
    @ObservationIgnored private var settingsTask: Task<Void, Never>?
    @ObservationIgnored private var heartbeatTask: Task<Void, Never>?
    @ObservationIgnored private var listenerStatusTask: Task<Void, Never>?
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let keychain: any CredentialStoring
    @ObservationIgnored private let makeClient: (URL, DeviceCredential) -> any BackendServing
    @ObservationIgnored private let currentTime: () -> Date
    @ObservationIgnored private var settingsGeneration = 0
    @ObservationIgnored private var monitoringGeneration = 0
    @ObservationIgnored private let heartbeatJitter: () -> Double
    @ObservationIgnored private var lastConnectivityAvailable: Bool
    /// Predicts iOS's 72-hour inactivity restart; see `InactivityRestartTracker`.
    @ObservationIgnored private var inactivityRestart = InactivityRestartTracker()
    @ObservationIgnored private let tracksInactivityRestart: Bool
    @ObservationIgnored private var protectedDataObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var deviceConditionObservers: [NSObjectProtocol] = []
    @ObservationIgnored var powerObserved = false
    @ObservationIgnored private var reportedMonitoringCommand: UUID?
    private static let inactivityRestartKey = "inactivityRestart"
    private struct HeartbeatRequest {
        let id = UUID()
        let client: any BackendServing
        var value: Heartbeat
        let revision: Int
        var settingsGeneration: Int
        let observation: Int
        var failures = 0
        var nextAttemptAt = Date.distantPast
    }
    @ObservationIgnored private var pendingHeartbeats: [String: HeartbeatRequest] = [:]
    @ObservationIgnored private var lastSampleAt: Date?
    @ObservationIgnored private var lastSavedAt = Date.distantPast
    @ObservationIgnored private var lastHeartbeatAt = Date.distantPast
    @ObservationIgnored private var lastRefreshAt = Date.distantPast
    @ObservationIgnored private var nextParentRefreshAt = Date.distantPast
    /// After an upload, the Parent polls quickly until the Listener confirms it.
    @ObservationIgnored private var settingsConfirmationDeadline = Date.distantPast
    @ObservationIgnored private var parentRefreshTask: Task<Void, Never>?
    /// The Parent's APNs token and the token last accepted by this backend. Both
    /// persist, so a token that arrived during a background launch, or an upload
    /// that the system cut short, is still uploaded after a relaunch.
    private var uploadedToken: String? {
        get { defaults.string(forKey: uploadedPushTokenKey) }
        set { defaults.set(newValue, forKey: uploadedPushTokenKey) }
    }
    private var pushToken: String? {
        get { defaults.string(forKey: "parentPushToken") }
        set { defaults.set(newValue, forKey: "parentPushToken") }
    }
    private var uploadedPushTokenKey: String { "parentPushTokenUploaded|\(backendURL)" }
    @ObservationIgnored private var pushTokenUploadTask: Task<(any Error)?, Never>?
    @ObservationIgnored private var pendingWatchToken: String?
    @ObservationIgnored private var hasPendingWatchToken = false
    @ObservationIgnored private var lastWatchRetryAt = Date.distantPast
    @ObservationIgnored private var watchSyncInFlight = false
    @ObservationIgnored private var storageHealthy = true
    @ObservationIgnored private var storageFailure: (any Error)?
    @ObservationIgnored private var settingsDirty = false
    @ObservationIgnored private var environmentRevision = 0
    @ObservationIgnored private var latestTestEventID: UUID?
    @ObservationIgnored private var parentWarningTask: Task<Void, Never>?
    @ObservationIgnored private var parentWarningUpdatePending = false
    @ObservationIgnored private var parentWarningRetryAt: Date?
    private static let parentWarningDeadlineKey = "parentConnectionWarningDeadline"
    private static let parentWarningScopeKey = "parentConnectionWarningScope"
    private static let parentWarningScheduledKey = "parentConnectionWarningScheduledDeadline"

    init(defaults: UserDefaults = .standard, metadataStore: MetadataStore? = nil,
         log: DiagnosticLog = DiagnosticLog(),
         audio: any AudioLevelProviding = AudioLevelMonitor(),
         liveSound: (any LiveSoundStreaming)? = nil,
         connectivity: any ConnectivityProviding = ConnectivityMonitor(),
         notifications: any NotificationProviding = NotificationService(),
         keychain: any CredentialStoring = KeychainStore(),
         makeClient: @escaping (URL, DeviceCredential) -> any BackendServing = { BackendClient(baseURL: $0, credential: $1) },
         currentTime: @escaping () -> Date = Date.init,
          heartbeatJitter: @escaping () -> Double = { Double.random(in: 0.9...1.1) }, automaticallyStart: Bool = true) {
        self.refreshExperiment = automaticallyStart ? .shared : nil
        self.defaults = defaults; self.audio = audio; self.connectivity = connectivity; self.log = log
        self.liveSound = liveSound ?? LiveSoundStream(enabled: automaticallyStart)
        self.notifications = notifications; self.keychain = keychain; self.makeClient = makeClient
        self.watch = PhoneWatchBridge(enabled: automaticallyStart)
        self.currentTime = currentTime; self.heartbeatJitter = heartbeatJitter
        self.lastConnectivityAvailable = connectivity.available
        self.tracksInactivityRestart = automaticallyStart
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--uitesting-reset"), let bundle = Bundle.main.bundleIdentifier {
            defaults.removePersistentDomain(forName: bundle)
        }
        #endif
        role = defaults.string(forKey: "role").flatMap(DeviceRole.init)
        safetyAccepted = defaults.bool(forKey: "safetyAccepted")
        localConnectionWarningEnabled = defaults.bool(forKey: "localConnectionWarningEnabled")
        keepScreenAwake = defaults.bool(forKey: "keepScreenAwake")
        if let data = defaults.data(forKey: Self.inactivityRestartKey),
           let saved = try? JSONDecoder().decode(InactivityRestartTracker.self, from: data) { inactivityRestart = saved }
        backendURL = defaults.string(forKey: "backendURL") ?? (Bundle.main.object(forInfoDictionaryKey: "BackendURL") as? String ?? "")
        var interruptedMonitoringAt: Date?
        do {
            let store = try metadataStore ?? MetadataStore(); self.store = store
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--uitesting-reset"),
               ProcessInfo.processInfo.arguments.contains("--uitesting-offline") {
                try store.save(SessionSnapshot())
            }
            #endif
            let saved = try store.load(); needsRestart = saved.wasMonitoring
            if saved.wasMonitoring { interruptedMonitoringAt = [saved.lastObservedAt, saved.lastDetectionAt].compactMap { $0 }.max() }
            engine = CrySessionManager(snapshot: saved); engine.recoverAfterRelaunch()
            configuration = engine.snapshot.configuration
            try store.save(engine.snapshot)
        } catch { storageHealthy = false; storageFailure = error; self.error = "Local metadata storage failed: \(error.localizedDescription)"; log.record("metadata_load_failed", error: error) }
        settingsDirty = defaults.bool(forKey: "settingsDirty")
        UIDevice.current.isBatteryMonitoringEnabled = true
        // Start from the real state, so neither the timeline nor the first heartbeat
        // reports a relaunch on the charger as power being connected.
        let battery = UIDevice.current.batteryState
        if battery != .unknown { powerConnected = battery == .charging || battery == .full; powerObserved = true }
        audio.onStatus = { [weak self] status in self?.audioChanged(status) }
        audio.onClassification = { [weak self] event in
            self?.consumeClassification(event)
        }
        self.liveSound.onFrame = { [weak self] frame in
            guard let self, self.role == .parent, self.paired, self.appActive else { return }
            // A frame already in flight must not undo a requested Pause.
            guard self.pendingMonitoringCommand?.enabled != false, self.parentMonitoringEvidence.acceptsLive(at: self.currentTime()) else { return }
            self.now = self.currentTime()
            let previousState = self.remoteSound.frame?.state
            let previous = self.remoteSound.frame?.sampledAt
            self.remoteSound.receive(frame, at: self.now)
            if self.remoteSound.frame?.sampledAt != previous {
                let before = self.parentMonitoringDisplayState
                self.parentMonitoringEvidence.receiveLive(at: self.now)
                if before != self.parentMonitoringDisplayState || previousState != frame.state { self.publishWatch() }
            }
        }
        self.liveSound.onConnectionChange = { [weak self] connected in
            self?.liveSoundConnected = connected
            if connected { self?.remoteSound = RemoteSoundState() }
            else { self?.remoteSound.disconnected() }
            self?.remoteNurserySound.disconnect()
            self?.invalidateNurserySoundCommands(reason: connected ? "context_changed" : "connection_lost")
            if !connected, self?.pendingSoundCommand != nil {
                self?.finishNurserySoundCommand(error: "Connection lost. Sound change was not confirmed. Check the nursery iPhone.", phase: "cancelled", reason: "connection_lost")
            }
        }
        if let data = defaults.data(forKey: "nurserySoundSettings"),
           let saved = try? JSONDecoder().decode(NurserySoundSettings.self, from: data), saved.isValid {
            nurserySound.settings = saved
        }
        audio.onNurserySoundChange = { [weak self] state in
            guard let self else { return }
            var state = state
            if !state.playing, !self.nurserySound.playing, !self.changingNurserySound {
                state.settings = self.nurserySound.settings
            }
            let changed = state.playing != self.nurserySound.playing || state.settings != self.nurserySound.settings
            if changed { self.soundControlTokens = NurserySoundControlTokens() }
            self.nurserySound = state
            if changed { self.publishNurserySoundState(); self.synchronizeLiveSound() }
        }
        self.liveSound.onNurserySoundRequest = { [weak self] in self?.publishNurserySoundState() }
        self.liveSound.onNurserySoundUpdate = { [weak self] update in
            guard let self, self.role == .parent, self.paired, self.appActive, update.isValid else { return }
            self.remoteNurserySound.receive(update, at: self.currentTime())
            if let id = self.pendingSoundCommand, update.commandID == id {
                self.finishNurserySoundCommand(error: Self.nurserySoundFailureMessage(update.failure),
                    phase: update.failure == nil ? "confirmed" : "rejected", reason: update.failure)
            }
        }
        self.liveSound.onNurserySoundCommand = { [weak self] command in
            guard let self, self.role == .listener, self.paired, command.type == "nurserySoundCommand", command.request.settings.isValid else { return }
            if self.handledSoundCommands.contains(command.id) {
                self.logSoundCommand(phase: "duplicate", id: command.id, request: command.request, origin: "remote")
                self.publishNurserySoundState(); return
            }
            let receivedAt = ContinuousClock.now
            self.logSoundCommand(phase: "received", id: command.id, request: command.request, origin: "remote")
            guard self.soundControlTokens.accepts(command.controlToken, at: self.currentTime()) else {
                self.logSoundCommand(phase: "rejected", id: command.id, request: command.request, origin: "remote", reason: "expired")
                self.soundAcknowledgement = (command.id, "expired"); self.publishNurserySoundState(); return
            }
            guard !self.changingNurserySound, !self.managingDevice, !self.calibrationActive, !self.recoveringAudio, self.safetyAccepted else {
                self.logSoundCommand(phase: "rejected", id: command.id, request: command.request, origin: "remote", reason: "unavailable")
                self.soundAcknowledgement = (command.id, "unavailable"); self.publishNurserySoundState(); return
            }
            self.handledSoundCommands.append(command.id)
            self.handledSoundCommands = Array(self.handledSoundCommands.suffix(64))
            // Reserve before scheduling; a second callback cannot overtake this one.
            self.changingNurserySound = true; self.activeRemoteSoundCommand = command.id
            self.activeSoundDiagnosticID = command.id; self.activeSoundRequest = command.request; self.activeSoundStartedAt = receivedAt
            let control = self.soundControlGeneration, revision = self.environmentRevision
            self.soundCommandTask = Task { [weak self] in
                guard let self, !Task.isCancelled, control == self.soundControlGeneration,
                      revision == self.environmentRevision, self.role == .listener, self.paired else { return }
                // Revalidate at execution, not just when the packet was received.
                guard self.soundControlTokens.accepts(command.controlToken, at: self.currentTime()) else {
                    self.changingNurserySound = false; self.activeRemoteSoundCommand = nil
                    self.logSoundCommand(phase: "rejected", id: command.id, request: command.request, origin: "remote", reason: "expired", startedAt: receivedAt)
                    self.activeSoundDiagnosticID = nil; self.activeSoundRequest = nil; self.activeSoundStartedAt = nil
                    self.soundAcknowledgement = (command.id, "expired"); self.publishNurserySoundState(); return
                }
                await self.applyNurserySound(command.request, commandID: command.id, receivedAt: receivedAt)
            }
        }
        (notifications as? NotificationService)?.log = log
        if #available(iOS 26.0, *) {
            SilentCryAlarmService.shared.log = log
            if defaults === UserDefaults.standard { SilentCryAlarmService.shared.observeAlarmStates() }
        }
        watch.log = log
        (audio as? AudioLevelMonitor)?.log = log
        (self.liveSound as? LiveSoundStream)?.log = log
        log.record("nursery_sound_pipeline_ready", code: 1)
        notifications.onToken = { [weak self] token in
            // iOS repeats the token on every registration; log only a new one. It is still re-uploaded.
            if token != self?.pushToken { self?.log.record("push_token_received") }
            self?.pushToken = token; self?.uploadedToken = nil
            // Registration also runs during background launches. Upload now, under
            // background time, instead of waiting for the app to be opened: until
            // then the Worker cannot reach this iPhone.
            Task { [weak self] in await self?.uploadPushTokenIfNeeded() }
        }
        notifications.onAlert = { [weak self] in self?.log.record("push_received"); Task { await self?.refreshParent() } }
        if automaticallyStart {
            NotificationService.onCheckIn = { [weak self] in
                self?.log.record("network_check_in_received"); await self?.refreshParent()
            }
        }
        notifications.onAcknowledge = { [weak self] id in await self?.acknowledge(id) }
        watch.onCommand = { [weak self] command in
            guard let self else { return WatchSnapshot() }
            return await self.handleWatch(command)
        }
        audioTask = Task { [weak self, levels = audio.levels] in
            for await sample in levels {
                guard !Task.isCancelled else { break }; self?.consume(sample)
            }
        }
        if automaticallyStart {
            log.record("app_launched", code: DiagnosticLog.maximumLines)
            log.record("alert_pipeline_ready", code: 8)
            log.record("classifier_alert_pipeline_ready", code: 1)
            log.checkpointCoverage()
            if needsRestart { log.record("monitoring_recovered_after_relaunch") }
            startInactivityRestartTracking()
            // Local health and freshness must advance even while a request is suspended.
            loopTask = Task { [weak self] in
                while !Task.isCancelled {
                    self?.updateLocalState()
                    do { try await Task.sleep(for: .seconds(1)) } catch { break }
                }
            }
            networkTask = Task { [weak self] in
                while !Task.isCancelled {
                    await self?.tick()
                    do { try await Task.sleep(for: .seconds(1)) } catch { break }
                }
            }
        }
        loadCredential()
        // Resend only an unsent local action, unchanged. A relaunch is not a Stop:
        // reporting one would retire unacknowledged crying alerts and end reminders.
        if role == .listener, paired, let id = defaults.string(forKey: localMonitoringReportKey).flatMap(UUID.init(uuidString:)) {
            localMonitoringReport = (id, defaults.object(forKey: localMonitoringReportKey + "|enabled") as? Bool ?? false)
            localMonitoringReportQueuedAt = currentTime()
        }
        if role == .parent { monitoringControlError = defaults.string(forKey: monitoringControlPendingKey + "|error") }
        // Left by the removed "Resume when it's unlocked" request.
        for key in ["armedResumeOnUnlock|\(backendURL)", "armedResumeOnUnlock|\(backendURL)|lapsed"] { defaults.removeObject(forKey: key) }
        if role == .parent, let data = defaults.data(forKey: monitoringControlPendingKey),
           let command = try? JSONDecoder().decode(MonitoringCommand.self, from: data) {
            pendingMonitoringCommand = command
            monitoringControlDeadline = defaults.object(forKey: monitoringControlPendingKey + "|deadline") as? Date ?? .distantPast
            monitoringControlMessage = "Waiting for nursery monitoring confirmation…"
            checkMonitoringControlDeadline()
        }
        if automaticallyStart {
            let state = UIApplication.shared.applicationState
            log.launchContext(appState: state == .active ? "active" : state == .background ? "background" : "inactive",
                              protectedDataAvailable: UIApplication.shared.isProtectedDataAvailable, role: role?.rawValue, paired: paired,
                              monitoringInterruptedAt: needsRestart ? interruptedMonitoringAt ?? currentTime() : nil,
                              lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
                              thermalState: ProcessInfo.processInfo.thermalState.rawValue)
            startDeviceConditionLogging()
        }
        if needsRestart, role == .listener {
            engine.recordTimeline("monitoring_unverified", at: interruptedMonitoringAt ?? currentTime()); persist()
            // Relaunched without a person present: this heartbeat ends any server
            // connection-loss alert, so replace it with a monitoring-stopped alert.
            if automaticallyStart, UIApplication.shared.applicationState == .background { reportUnexpectedStop() }
        }
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--refresh-experiment-start"), role == .parent {
            startBackgroundBenchmark()
            Task { await refreshExperiment?.setEnabled(true) }
        }
        if ProcessInfo.processInfo.arguments.contains("--benchmark-start"), role == .parent {
            startBackgroundBenchmark()
            if let argument = ProcessInfo.processInfo.arguments.first(where: { $0.hasPrefix("--benchmark-scenario=") }),
               let scenario = BackgroundBenchmark.Scenario(rawValue: String(argument.dropFirst("--benchmark-scenario=".count))) {
                log.benchmark.mark(scenario)
            }
        }
        if ProcessInfo.processInfo.arguments.contains("--uitesting-timeline") {
            seedTimelineForUITest()
            if ProcessInfo.processInfo.arguments.contains("--uitesting-monitoring-rejected") {
                parentStatus?.monitoring = false; parentStatus?.microphoneActive = true
            }
        }
        if ProcessInfo.processInfo.arguments.contains("--uitesting-live-sound") {
            safetyAccepted = true; paired = true
            role = ProcessInfo.processInfo.arguments.contains("--uitesting-listener") ? .listener : .parent
            configuration.absoluteThreshold = -45
            meter = (0..<SoundLevelFrame.barCount).map { -80 + Double(($0 * 17) % 65) }
            currentDBFS = meter.last ?? -100
            cryTrack = Self.uiTestCryTrack
            let paused = ProcessInfo.processInfo.arguments.contains("--uitesting-standby")
            microphoneActive = role == .listener
            detectionPaused = paused && role == .listener
            monitoring = role == .listener && !paused
            var status = ParentStatus(paired: true, pairingID: "ui-test-pair", watchPushRegistered: true, phonePushRegistered: true,
                lastHeartbeat: now, monitoring: !paused, batteryLevel: 1, powerConnected: true,
                state: .quiet, configuration: configuration, microphoneActive: true)
            if ProcessInfo.processInfo.arguments.contains("--uitesting-microphone-off") {
                status.monitoring = false; status.microphoneActive = false
                if role == .listener { monitoring = false; microphoneActive = false }
            }
            if ProcessInfo.processInfo.arguments.contains("--uitesting-listener-stale") {
                status.lastHeartbeat = now.addingTimeInterval(-180)
            }
            if ProcessInfo.processInfo.arguments.contains("--uitesting-caregivers") {
                let me = UUID(), partner = UUID()
                status.caregiverDuty = CaregiverDuty(myId: me, primaryId: me, revision: 1, escalationSeconds: 120,
                    caregivers: [.init(id: me, name: "Sam", secondaryEnabled: true, phoneRegistered: true, watchRegistered: true),
                                 .init(id: partner, name: "Alex", secondaryEnabled: true, phoneRegistered: true, watchRegistered: true)])
            }
            if ProcessInfo.processInfo.arguments.contains("--uitesting-active-alert") || ProcessInfo.processInfo.arguments.contains("--uitesting-test-alert") {
                status.alerts = [RemoteAlert(eventId: UUID(), episodeId: UUID(), cryStartedAt: now.addingTimeInterval(-60),
                    durationSeconds: 60, createdAt: now, status: "sent", acknowledgedAt: nil,
                    isTest: ProcessInfo.processInfo.arguments.contains("--uitesting-test-alert"))]
            }
            if ProcessInfo.processInfo.arguments.contains("--uitesting-snoozed") { status.alertsMutedAt = now.addingTimeInterval(-4); status.alertsMutedUntil = now.addingTimeInterval(296) }
            if ProcessInfo.processInfo.arguments.contains("--uitesting-restart-soon") { status.listenerRestartAt = now.addingTimeInterval(15 * 3600) }
            if ProcessInfo.processInfo.arguments.contains("--uitesting-low-battery") {
                // 10% is short of 20% at the end of any sleep, night or nap.
                status.batteryLevel = 0.1; status.powerConnected = false
                if role == .listener { batteryLevel = 0.1; powerConnected = false; powerObserved = true }
            }
            if role == .parent { parentStatus = status }
            else { listenerPairStatus = status; listenerPairStatusReceivedAt = now }
            if paused && role == .parent {
                // Lets the Monitor ring show when Standby began.
                timeline = TimelineResponse(paired: true, serverTime: now, availableSince: now.addingTimeInterval(-13 * 3600), events: [
                    TimelineEvent(kind: "monitoring_started", occurredAt: now.addingTimeInterval(-3 * 3600)),
                    TimelineEvent(kind: "monitoring_paused", occurredAt: now.addingTimeInterval(-40 * 60))], truncated: false)
                timelineRequestedAt = now
            }
            seedLiveSoundFrameForUITest()
            if ProcessInfo.processInfo.arguments.contains("--uitesting-chart-paused") { remoteSound.disconnected() }
            if ProcessInfo.processInfo.arguments.contains("--uitesting-keep-awake") { keepScreenAwake = true }
        }
        #endif
        // Restore a warning only after explicit opt-in; clear legacy deadlines on
        // upgrade. Relaunch/network availability must never postpone a deadline.
        if localConnectionWarningEnabled, role == .parent, paired,
           defaults.string(forKey: Self.parentWarningScopeKey) == parentWarningScope,
           let deadline = defaults.object(forKey: Self.parentWarningDeadlineKey) as? Date {
            parentConnectionDeadline = deadline
            if deadline > currentTime() || defaults.object(forKey: Self.parentWarningScheduledKey) as? Date != deadline {
                setParentConnectionDeadline(deadline, force: true)
            }
        } else if defaults.object(forKey: Self.parentWarningDeadlineKey) != nil || defaults.object(forKey: Self.parentWarningScheduledKey) != nil {
            setParentConnectionDeadline(nil, force: true)
        }
        publishWatch()
    }
    deinit {
        soundCommandTimeout?.cancel(); soundCommandTask?.cancel()
        watchTestRequestTask?.cancel()
        loopTask?.cancel(); networkTask?.cancel(); audioTask?.cancel(); immediateAlertTask?.cancel(); alertDeliveryTask?.cancel()
        settingsTask?.cancel(); heartbeatTask?.cancel()
        listenerStatusTask?.cancel(); parentRefreshTask?.cancel()
    }
    var snapshot: SessionSnapshot { engine.snapshot }
    var state: CryState { engine.state }
    var threshold: Double { configuration.absoluteThreshold }
    var listenerID: String { credential?.deviceId.uuidString ?? "Not registered" }
    var shouldKeepScreenAwake: Bool { safetyAccepted && role == .parent && keepScreenAwake }
    var parentOnline: Bool {
        guard pendingMonitoringCommand == nil, monitoringControlError == nil else { return false }
        guard let status = parentStatus, status.monitoring == true, let last = status.lastHeartbeat else { return false }
        return (-5...150).contains(now.timeIntervalSince(last))
    }
    var parentMonitoringDisplayState: ParentMonitoringDisplayState {
        guard paired else { return .unpaired }
        if let command = pendingMonitoringCommand { return command.enabled ? .starting : .pausing }
        if monitoringControlError != nil { return .unverified }
        return parentMonitoringEvidence.state(at: now, statusAvailable: parentStatus?.lastHeartbeat != nil && parentStatus?.monitoring != nil)
    }
    var parentDisplaysMonitoring: Bool { parentMonitoringDisplayState == .monitoring }
    /// The nursery microphone is on and detection is paused for another sound on
    /// that iPhone. It looks like Standby on the wire, but nobody asked for it and
    /// it resumes by itself, so controls offer Pause rather than Start.
    var parentDetectionPaused: Bool {
        role == .parent && parentMonitoringDisplayState == .standby && parentStatus?.detectionPaused == CryAlert.otherAudioReason
    }
    /// The Listener-side equivalent: detection paused for other audio, not Standby.
    var listenerDetectionPaused: Bool { role == .listener && otherAudioPaused && !standby }
    var parentHasLiveMonitoring: Bool { parentDisplaysMonitoring && remoteSound.isLive(at: now) }
    var parentDisplaysActiveMicrophone: Bool { [.monitoring, .standby].contains(parentMonitoringDisplayState) }
    var canStartMonitoringRemotely: Bool {
        role == .parent && paired && parentStatus?.paired == true &&
        (!connectivity.checked || connectivity.available) &&
        parentMonitoringEvidence.canResume(at: now, statusAvailable: parentStatus?.lastHeartbeat != nil && parentStatus?.monitoring != nil) &&
        parentMonitoringDisplayState == .standby && !parentDetectionPaused
    }
    var nurseryConnection: String { parentMonitoringDisplayState.rawValue }
    var settingsSyncStatus: String {
        if !paired { return "Saved on this iPhone · Pair to sync" }
        if settingsDirty { return "Saving settings…" }
        if role == .listener { return "Applied on this Listener" }
        guard let applied = parentStatus?.listenerConfiguration else { return "Waiting for Listener confirmation" }
        return applied == configuration && parentOnline ? "Applied on Listener" : "Waiting for Listener"
    }
    var listenerPowerReadiness: ListenerPowerReadiness {
        ListenerPowerReadiness(batteryLevel: parentStatus?.batteryLevel, powerConnected: parentStatus?.powerConnected,
                               fresh: listenerPowerFresh(at: now), now: now)
    }
    /// The Listener sends heartbeats in Standby too, so its power report is
    /// current before monitoring starts (`parentOnline` needs monitoring).
    private func listenerPowerFresh(at date: Date) -> Bool {
        guard let last = parentStatus?.lastHeartbeat else { return false }
        return (-5...150).contains(date.timeIntervalSince(last))
    }
    var recentConfirmedTest: RemoteAlert? {
        parentStatus?.alerts?.first {
            $0.isTest == true && $0.acknowledgedAt != nil && (-5...1800).contains(now.timeIntervalSince($0.createdAt))
        }
    }

    func retryConnection() async {
        guard role == .parent, !retryingConnection else { return }
        retryingConnection = true; connectionRetryMessage = nil
        defer { retryingConnection = false }
        liveSound.disconnect()
        remoteSound.disconnected()
        await refreshParent()
        synchronizeLiveSound()
        connectionRetryMessage = parentOnline
            ? "Monitoring confirmed. Waiting for live sound readings."
            : "Monitoring is not confirmed. Check internet on both phones, then reopen Crib Service on the nursery iPhone."
    }

    /// Includes snoozed episodes so Stop also prevents them resuming later.
    var stoppableAlertIDs: [UUID] {
        var episodes = Set<UUID>()
        return (alertStatus?.alerts ?? []).filter {
            $0.isTest != true && $0.resolvedAt == nil && episodes.insert($0.episodeId).inserted
        }.map(\.eventId)
    }

    @discardableResult func stopAlerts() async -> Bool {
        let ids = stoppableAlertIDs
        guard role != nil, paired, !ids.isEmpty, !stoppingAlerts, !acknowledgingAlert, !resumingAlerts, extendingSnooze == nil, !managingDevice else { return false }
        stoppingAlerts = true; defer { stoppingAlerts = false }
        let revision = environmentRevision
        let episodes = Set((alertStatus?.alerts ?? []).filter { ids.contains($0.eventId) }.map(\.episodeId))
        do {
            let client = try await registeredClient()
            guard revision == environmentRevision else { return false }
            try await client.stopAlerts(eventIDs: ids)
            guard revision == environmentRevision else { return false }
            if #available(iOS 26.0, *), defaults === UserDefaults.standard {
                SilentCryAlarmService.shared.cancelEpisodes(episodes)
            }
            await notifications.dismissCryingAlerts(testEventID: nil)
            try await refreshAlertStatus(using: client)
            guard revision == environmentRevision else { return false }
            return true
        } catch {
            guard revision == environmentRevision else { return false }
            self.error = "Could not confirm alerts stopped. Retry when connected. \(error.localizedDescription)"
            log.record("stop_alerts_failed", error: error)
            return false
        }
    }

    @discardableResult func resumeAlerts(until expected: Date? = nil) async -> Bool {
        guard role != nil, paired, !resumingAlerts, extendingSnooze == nil, !acknowledgingAlert, !stoppingAlerts, !managingDevice,
              let until = expected ?? alertStatus?.alertsMutedUntil, until > currentTime() else { return false }
        resumingAlerts = true; defer { resumingAlerts = false }
        let revision = environmentRevision
        do {
            let client = try await registeredClient()
            guard revision == environmentRevision else { return false }
            try await client.resumeAlerts(until: until)
            guard revision == environmentRevision else { return false }
            try await refreshAlertStatus(using: client)
            guard revision == environmentRevision else { return false }
            return alertStatus != nil && (alertStatus?.alertsMutedUntil ?? .distantPast) <= currentTime()
        } catch {
            guard revision == environmentRevision else { return false }
            self.error = "Could not confirm alerts resumed. Retry when connected. \(error.localizedDescription)"
            log.record("resume_alerts_failed", error: error)
            return false
        }
    }

    /// Snooze for `duration` from now instead of what is left of the running snooze.
    /// If it fails, the shorter snooze stands, so alerts come back sooner, not later.
    @discardableResult func extendSnooze(by duration: TimeInterval, until expected: Date? = nil) async -> Bool {
        guard role == .parent, paired, extendingSnooze == nil, !resumingAlerts, !acknowledgingAlert, !stoppingAlerts, !managingDevice,
              MonitoringConfiguration.snoozeExtensions.contains(duration),
              let until = expected ?? alertStatus?.alertsMutedUntil, until > currentTime() else { return false }
        extendingSnooze = duration; defer { extendingSnooze = nil }
        let revision = environmentRevision
        var requested: (any BackendServing)?
        do {
            let client = try await registeredClient()
            guard revision == environmentRevision else { return false }
            requested = client
            try await client.extendSnooze(until: until, duration: duration)
            guard revision == environmentRevision else { return false }
            try await refreshAlertStatus(using: client)
            guard revision == environmentRevision else { return false }
            return true
        } catch {
            // The service may have applied it although the reply was lost. Show what it
            // holds now: a retry that names the old deadline would only be refused.
            if let requested, revision == environmentRevision { try? await refreshAlertStatus(using: requested) }
            guard revision == environmentRevision else { return false }
            if let status = alertStatus, let now = status.alertsMutedUntil, now != until,
               abs(now.timeIntervalSince(status.serverTime ?? currentTime()) - duration) <= 60 { return true }
            self.error = "Could not confirm the longer snooze. Check the countdown and try again. \(error.localizedDescription)"
            log.record("extend_snooze_failed", error: error)
            return false
        }
    }

    @ObservationIgnored private var notificationsCheckedAt: Date?

    /// Test delivery must not replace nursery status or monitoring controls.
    var activeAlert: RemoteAlert? {
        alertStatus?.alerts?.first { $0.isTest != true && $0.acknowledgedAt == nil && $0.resolvedAt == nil }
    }
    /// Keep existing Watch test presentation independent of Monitor's real alerts.
    private var watchAlert: RemoteAlert? {
        activeAlert ?? parentStatus?.alerts?.first {
            $0.isTest == true && $0.acknowledgedAt == nil && $0.resolvedAt == nil && now.timeIntervalSince($0.createdAt) <= 1800
        }
    }
    func acceptSafety() { safetyAccepted = true; defaults.set(true, forKey: "safetyAccepted") }
    func selectRole(_ value: DeviceRole) {
        guard !managingDevice else { return }
        if value != .parent, #available(iOS 26.0, *), defaults === UserDefaults.standard { SilentCryAlarmService.shared.disableLocally(source: .roleChange) }
        clearLiveSound()
        setParentConnectionDeadline(nil)
        cancelCalibration()
        stop(reason: "role_change"); flushLocalMonitoringReportBeforeReset()
        environmentRevision += 1; role = value; defaults.set(value.rawValue, forKey: "role")
        resetMonitoringControl()
        timeline = nil; timelineError = nil
        parentStatus = nil; pairingCode = nil; caregiverInvite = nil; caregiverError = nil; credential = nil; uploadedToken = nil; loadCredential()
        nextParentRefreshAt = .distantPast
        testPushStatus = nil; latestTestEventID = nil
        stopWatchTest(); watchTestError = nil
        hasPendingWatchToken = false; pendingWatchToken = nil
        publishWatch()
        if value == .parent { Task { await notifications.register(); await refreshParent() } }
    }
    func setBackend(_ value: String) {
        guard !changingNurserySound else { error = "Wait for the nursery sound change to finish before changing the backend."; return }
        guard !microphoneActive, !monitoring, !starting, !recoveringAudio, snapshot.pending.isEmpty else { error = "Stop the microphone and deliver pending alerts before changing the backend."; return }
        guard let url = URL(string: value.trimmingCharacters(in: .whitespacesAndNewlines)), url.scheme == "https",
              url.host != nil, url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              url.path.isEmpty || url.path == "/" else { error = "Enter the HTTPS origin of your deployed Worker."; return }
        if #available(iOS 26.0, *), defaults === UserDefaults.standard { SilentCryAlarmService.shared.disableLocally(source: .backendChanged) }
        setParentConnectionDeadline(nil)
        flushLocalMonitoringReportBeforeReset()
        resetMonitoringControl()
        environmentRevision += 1; backendURL = url.absoluteString
        if nurserySound.playing { audio.stop() }
        clearLiveSound()
        defaults.set(backendURL, forKey: "backendURL")
        timeline = nil; timelineError = nil
        credential = nil; parentStatus = nil; pairingCode = nil; caregiverInvite = nil; caregiverError = nil; uploadedToken = nil
        nextParentRefreshAt = .distantPast
        testPushStatus = nil; latestTestEventID = nil
        stopWatchTest(); watchTestError = nil
        hasPendingWatchToken = false; pendingWatchToken = nil
        loadCredential()
        publishWatch()
    }
    private var pairingKey: String { "paired|\(backendURL)|\(role?.rawValue ?? "")" }
    private func loadCredential() {
        listenerPairStatus = nil; listenerPairStatusReceivedAt = nil
        paired = defaults.bool(forKey: pairingKey)
        guard let role else { return }
        do {
            credential = try keychain.load(role: role, environment: backendURL)
            if credential == nil {
                let created = try keychain.create(role: role)
                try keychain.save(created, environment: backendURL); credential = created
            }
            if let credential { engine.scopeTimeline(to: "\(backendURL)|\(credential.deviceId)"); persist() }
            // A paired, unregistered credential was rejected before a relaunch.
            reregistrationRetryAt = paired && credential?.registered == false ? .distantPast : nil
        } catch { self.error = error.localizedDescription; log.record("credential_failed", error: error) }
    }
    private func client() throws -> any BackendServing {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--uitesting-monitoring-rejected") {
            throw BackendError.response(409, "Monitoring request rejected by the test service.")
        }
        if ProcessInfo.processInfo.arguments.contains("--uitesting-offline") { throw URLError(.notConnectedToInternet) }
        #endif
        guard let credential, let url = URL(string: backendURL), !backendURL.isEmpty else {
            throw BackendError.message("The connection service is not configured. Contact the app provider for a configured build.")
        }
        let value = makeClient(url, credential)
        if var backend = value as? BackendClient { backend.log = log; return backend }
        return value
    }
    /// The Worker no longer recognizes this credential (its registration was lost):
    /// register the same credential again on the next request instead of failing
    /// every heartbeat and alert upload until someone reinstalls the app.
    private func noteAuthenticationFailure(_ error: Error, client: any BackendServing) {
        guard error is DeviceAuthenticationRejected, var saved = credential, saved.registered,
              saved.deviceId == client.credential.deviceId else { return }
        saved.registered = false
        do { try keychain.save(saved, environment: backendURL) } catch { log.record("credential_save_failed", error: error) }
        credential = saved; reregistrationRetryAt = .distantPast
        log.record("device_registration_rejected")
    }
    private func registeredClient() async throws -> any BackendServing {
        let client = try client()
        if credential?.registered != true {
            // Re-registering after a rejection must never hold back an alert: if it
            // fails (registration is rate limited), send with this credential anyway.
            if let retry = reregistrationRetryAt, currentTime() < retry { return client }
            let revision = environmentRevision
            do { try await client.register() } catch {
                guard reregistrationRetryAt != nil else { throw error }
                reregistrationRetryAt = currentTime().addingTimeInterval(60)
                log.record("device_reregistration_failed", error: error)
                return client
            }
            guard revision == environmentRevision, credential?.deviceId == client.credential.deviceId else { throw CancellationError() }
            var saved = client.credential; saved.registered = true
            try keychain.save(saved, environment: backendURL); credential = saved
            if reregistrationRetryAt != nil { reregistrationRetryAt = nil; log.record("device_reregistered") }
        }
        return client
    }
    func createPairing() async {
        let revision = environmentRevision
        do {
            let client = try await registeredClient(); let created = try await client.createPairing()
            guard revision == environmentRevision else { return }; pairingCode = created; pairingError = nil; log.record("pairing_created")
        }
        catch { self.pairingError = error.localizedDescription; log.record("pairing_failed", error: error) }
    }
    func claimPairing(_ code: String) async {
        guard code.count == 6, code.allSatisfy(\.isNumber) else { pairingError = "Enter the six-digit code shown on the Parent iPhone."; return }
        let revision = environmentRevision
        do {
            let client = try await registeredClient(); try await client.claim(code)
            guard revision == environmentRevision else { return }
            environmentRevision += 1
            paired = true; defaults.set(true, forKey: pairingKey)
            log.record("paired_successfully"); pairingError = nil
        } catch {
            // 409 means the server already holds a pair for this Listener. A second parent joins
            // that pair's family instead, so point at the invitation rather than echo the server.
            if case BackendError.response(409, _) = error { pairingError = Self.listenerAlreadyPairedMessage }
            else { pairingError = error.localizedDescription }
            log.record("pairing_failed", error: error)
        }
    }
    static let listenerAlreadyPairedMessage = "This nursery iPhone is already paired with a Parent iPhone. To add another parent, open Caregivers & duty on that Parent iPhone and create a partner invitation."
    func start(remote: Bool = false, deadline: Date? = nil, commandID: UUID? = nil, ignoringPowerGate: Bool = false) async {
        guard !starting, !monitoring, !recoveringAudio, !calibrationActive, !managingDevice, role == .listener else { return }
        // A Parent's command passed its own gate; here the screen offers only the hold.
        if !remote, !ignoringPowerGate, paired, powerGate(at: currentTime()) != nil {
            now = currentTime()
            log.monitoringCommand(phase: "gated", role: "listener", enabled: true); return
        }
        if !remote { controlGeneration += 1 }
        let control = controlGeneration
        let revision = environmentRevision, generation = settingsGeneration
        starting = true
        defer {
            starting = false
            // A failed Start is not a Stop request; the server keeps the actual prior state.
            if !remote, monitoring || recoveringAudio, revision == environmentRevision, control == controlGeneration {
                queueLocalMonitoringReport(true)
            }
        }
        guard safetyAccepted else {
            log.record("monitoring_start_blocked_safety")
            error = "Review and accept the safety information before monitoring."; return
        }
        guard storageHealthy else {
            log.record("monitoring_start_blocked_storage", error: storageFailure)
            error = "Local monitoring data is unavailable. Close and reopen the app, then check Diagnostics if the problem continues."; return
        }
        guard paired else { error = "Pair this Listener with a Parent before monitoring."; return }
        if !microphoneActive {
            guard await audio.requestPermission() else { error = "Microphone permission denied. Enable Microphone in iPhone Settings → Crib Service."; log.record("microphone_permission_denied"); return }
        }
        guard revision == environmentRevision, control == controlGeneration, role == .listener else { return }
        do {
            if connectivity.available {
                do {
                    let client = try await registeredClient(); let status = try await client.status()
                    guard revision == environmentRevision, control == controlGeneration else { return }
                    observePairing(status)
                    guard status.paired else {
                        throw BackendError.message("Pairing no longer exists. Pair again before monitoring.")
                    }
                    if let commandID, status.monitoringCommand?.id != commandID { return }
                    if !settingsDirty, generation == settingsGeneration { applyRemote(status.configuration) }
                } catch let failure as BackendError {
                    if case .response(let status, _) = failure, status >= 500 {
                        deliveryStatus = "Monitoring locally. Backend unavailable; alerts will retry."
                    } else { throw failure }
                } catch let failure as URLError {
                    deliveryStatus = "Monitoring locally. Internet unavailable (\(failure.code.rawValue)); alerts will retry."
                }
            }
            guard revision == environmentRevision, control == controlGeneration, role == .listener, storageHealthy else { return }
            guard deadline.map({ currentTime() < $0 }) ?? true else { return }
            // Standby already owns a live audio session. Reopening it here would
            // lose the ability to resume while the nursery phone is locked.
            detectionPaused = false
            if microphoneActive { audioChanged(.active) }
            // Start ready for remote nursery sound: a locked Listener cannot
            // switch into voice processing later. In the background iOS may
            // refuse it; capture then runs in measurement until the app is open.
            else { try await audio.start(idleVoiceProcessing: true) }
            guard revision == environmentRevision, control == controlGeneration,
                  deadline.map({ currentTime() < $0 }) ?? true else { audio.stop(); return }
            engine.markMonitoring(true); persist()
            guard storageHealthy else { return }
            lastSampleAt = currentTime(); needsRestart = false; error = nil
            log.monitoring("started", source: remote ? "remote" : "local", commandID: commandID)
            recordBatterySample()
        } catch is CancellationError { return }
        catch { self.error = error.localizedDescription; log.record("monitoring_start_failed", error: error) }
    }
    func stop(remote: Bool = false, reason: String = "user") {
        invalidateNurserySoundCommands(cancelLocal: true, reason: "microphone_stop")
        if !remote { controlGeneration += 1 }
        clearMonitoringFailure()
        if !remote, role == .listener, paired { queueLocalMonitoringReport(false) }
        haltMonitoring(source: remote ? "remote" : "local", reason: reason)
    }
    /// Pause from either iPhone keeps capture available for remote resume, but
    /// no sample reaches detection or live sound. Stop releases the microphone.
    func pauseMonitoring(remote: Bool = false, commandID: UUID? = nil) {
        guard role == .listener, !starting, !managingDevice else { return }
        if !remote {
            controlGeneration += 1
            if paired { queueLocalMonitoringReport(false) }
        }
        clearMonitoringFailure()
        let wasMonitoring = monitoring
        detectionPaused = microphoneActive || recoveringAudio
        monitoring = false; detectionStartedAt = nil
        monitoringGeneration += 1; lastHeartbeatAt = .distantPast
        engine.suspend()
        if wasMonitoring { engine.recordTimeline("monitoring_paused", at: currentTime()) }
        meter = Array(repeating: -100, count: SoundLevelFrame.barCount); currentDBFS = -100; cryTrack.reset()
        chartNotificationTimes.removeAll(); chartSampledAt = nil
        if standby { audioStatus = "Standby · Microphone on · Cry alerts off" }
        persist(); synchronizeLiveSound(); queueHeartbeat(); recordBatterySample()
        log.monitoring("paused", source: remote ? "remote" : "local", commandID: commandID)
    }
    /// Monitoring stopped without a person's Stop or Pause: the nursery is no longer
    /// covered. Send one persistent alert through the durable outbox; the server
    /// repeats it until this Listener reports monitoring again or a person stops it.
    private func reportUnexpectedStop(reason: String? = nil) {
        // Healthy storage is not required: a failed save is itself a reason the
        // nursery is no longer covered, and the alert is delivered from memory.
        guard role == .listener, paired, let credential, store != nil, !monitoringFailureQueued else { return }
        monitoringFailureQueued = true
        guard let alert = engine.queueMonitoringFailure(listenerId: credential.deviceId, at: currentTime(), reason: reason) else { return }
        persist()
        log.alertPersisted(alert, at: currentTime(), elapsedMS: 0)
        log.record("monitoring_failure_alert_queued")
        requestImmediateAlertDelivery()
    }
    private func clearMonitoringFailure() {
        let pending = snapshot.pending.contains { $0.alert.isMonitoringFailure }
        guard monitoringFailureQueued || pending else { return }
        monitoringFailureQueued = false
        if pending { engine.clearMonitoringFailures(); persist() }
        log.record("monitoring_failure_alert_cleared")
    }
    /// Ends capture without reporting a Stop. Only a person's Stop may retire
    /// crying alerts; a stall or lost pairing must leave reminders running.
    private func haltMonitoring(source: String, reason: String) {
        let wasActive = monitoring || recoveringAudio || microphoneActive
        detectionPaused = false; detectionStartedAt = nil
        audio.stop(); engine.suspend(); persist()
        if wasActive { log.monitoring("stopped", source: source, reason: reason) }
        recordBatterySample()
    }
    private var localMonitoringReportKey: String { pairingKey + "|localMonitoringReport" }
    private var monitoringControlPendingKey: String { pairingKey + "|pendingMonitoringCommand" }
    private func persistMonitoringControl() {
        defaults.set(pendingMonitoringCommand.flatMap { try? JSONEncoder().encode($0) }, forKey: monitoringControlPendingKey)
        defaults.set(monitoringControlDeadline, forKey: monitoringControlPendingKey + "|deadline")
        defaults.set(monitoringControlError, forKey: monitoringControlPendingKey + "|error")
    }
    private func queueLocalMonitoringReport(_ enabled: Bool) {
        localMonitoringReport = (UUID(), enabled); localMonitoringReportQueuedAt = currentTime()
        defaults.set(localMonitoringReport?.id.uuidString, forKey: localMonitoringReportKey)
        defaults.set(enabled, forKey: localMonitoringReportKey + "|enabled")
        lastRefreshAt = .distantPast; nextLocalReportAt = .distantPast
    }
    private func clearLocalMonitoringReport() {
        localMonitoringReport = nil; localMonitoringReportQueuedAt = nil
        defaults.removeObject(forKey: localMonitoringReportKey)
        defaults.removeObject(forKey: localMonitoringReportKey + "|enabled")
    }
    /// Record a local Start/Stop before uploading alerts, so the server never
    /// judges a new alert against an older remote Stop.
    private func flushLocalMonitoringReport(using client: any BackendServing) async {
        guard paired, let report = localMonitoringReport, !reportingLocalMonitoring,
              currentTime() >= nextLocalReportAt else { return }
        reportingLocalMonitoring = true; defer { reportingLocalMonitoring = false }
        let revision = environmentRevision
        do {
            _ = try await client.setMonitoring(report.enabled, id: report.id)
            guard revision == environmentRevision, localMonitoringReport?.id == report.id else { return }
            clearLocalMonitoringReport()
        } catch {
            nextLocalReportAt = currentTime().addingTimeInterval(3)
            log.record("monitoring_control_failed", error: error)
            noteAuthenticationFailure(error, client: client)
        }
    }
    /// A role or backend change discards the in-memory report. Send it first with
    /// the Listener identity it belongs to: an unsent Stop would leave the server
    /// repeating crying reminders that only a person's Stop may end.
    private func flushLocalMonitoringReportBeforeReset() {
        guard role == .listener, paired, let report = localMonitoringReport, let client = try? client() else { return }
        let key = localMonitoringReportKey
        Task { [weak self, defaults, log] in
            do {
                _ = try await client.setMonitoring(report.enabled, id: report.id)
                // Leave a newer report from a later Listener session in place.
                if defaults.string(forKey: key) == report.id.uuidString {
                    defaults.removeObject(forKey: key); defaults.removeObject(forKey: key + "|enabled")
                }
                if let self, self.role == .listener, self.localMonitoringReport?.id == report.id { self.clearLocalMonitoringReport() }
            } catch { log.record("monitoring_control_failed", error: error) }
        }
    }
    private func resetMonitoringControl() {
        controlGeneration += 1
        localMonitoringReport = nil; localMonitoringReportQueuedAt = nil; pendingMonitoringCommand = nil
        observedServerCommand = nil; monitoringHeartbeatAcceptedAt = nil
        monitoringControlDeadline = nil; monitoringControlError = nil; monitoringControlMessage = nil
    }
    /// The Parent's Start gate: while the Listener's iOS inactivity restart is
    /// under 18 hours away, the Parent shows why and starts only from a
    /// deliberate hold (`requestMonitoring(true, ignoringRestartGate: true)`).
    /// Unlocking the nursery iPhone moves the restart days away and lifts it.
    /// A deadline already past still gates: a wrong prediction is an early one,
    /// so the restart is still ahead.
    static let restartGateWindow: TimeInterval = 18 * 3600
    var listenerRestartAt: Date? { role == .parent ? parentStatus?.listenerRestartAt : nil }
    var restartGateAt: Date? { restartGate(at: currentTime()) }
    /// Views pass the observed `now`, so the gate appears as time passes, not
    /// only when a status arrives.
    func restartGate(at date: Date) -> Date? {
        guard let restart = listenerRestartAt, restart.timeIntervalSince(date) < Self.restartGateWindow else { return nil }
        return restart
    }
    /// The battery Start gate, on both phones: while the Listener is on battery
    /// and estimated below 20% by the end of the sleep (07:00, or a 2-hour
    /// daytime nap), Start becomes a deliberate hold
    /// (`start(ignoringPowerGate: true)`, `requestMonitoring(true, ignoringPowerGate: true)`).
    /// Unknown power status does not gate: the Parent then has no fresh status
    /// to start from, and a real iPhone always reports its battery.
    func powerGate(at date: Date) -> ListenerPowerReadiness? {
        let readiness = role == .listener
            ? ListenerPowerReadiness(batteryLevel: batteryLevel, powerConnected: powerObserved ? powerConnected : nil, fresh: true, now: date)
            : ListenerPowerReadiness(batteryLevel: parentStatus?.batteryLevel, powerConnected: parentStatus?.powerConnected, fresh: listenerPowerFresh(at: date), now: date)
        return readiness.needsPower ? readiness : nil
    }
    func requestMonitoring(_ enabled: Bool, ignoringRestartGate: Bool = false, ignoringPowerGate: Bool = false) async {
        guard role == .parent, paired, !requestingMonitoring, !managingDevice else { return }
        if enabled, (!ignoringRestartGate && restartGateAt != nil) || (!ignoringPowerGate && powerGate(at: currentTime()) != nil) {
            // The screen offers only the hold near the restart or on a low battery;
            // refuse anything else. A screen a second behind redraws now with the
            // notice and the hold.
            now = currentTime()
            log.monitoringCommand(phase: "gated", role: "parent", enabled: true); return
        }
        requestingMonitoring = true; defer { requestingMonitoring = false }
        if !enabled { remoteSound.disconnected(); parentMonitoringEvidence.pause(at: currentTime()) }
        let revision = environmentRevision, id = UUID()
        pendingMonitoringCommand = MonitoringCommand(id: id, enabled: enabled, status: "pending",
            createdAt: currentTime(), expiresAt: currentTime().addingTimeInterval(30))
        monitoringControlDeadline = currentTime().addingTimeInterval(30)
        monitoringControlError = nil
        persistMonitoringControl()
        log.monitoringCommand(phase: "requested", role: "parent", enabled: enabled, commandID: id)
        monitoringControlMessage = enabled ? "Start requested · Waiting for the nursery microphone…" : "Pause requested · Waiting for nursery confirmation…"
        do {
            let client = try await registeredClient()
            let command = try await client.setMonitoring(enabled, id: id)
            guard revision == environmentRevision, pendingMonitoringCommand?.id == id else { return }
            pendingMonitoringCommand = command
            persistMonitoringControl()
            log.monitoringCommand(phase: "accepted", role: "parent", enabled: enabled, commandID: id)
            nextParentRefreshAt = .distantPast
            Task { await refreshParent() }
        } catch {
            guard revision == environmentRevision else { return }
            // A lost response can follow a successful request. Keep checking the
            // microphone until the deadline instead of presenting a false failure.
            monitoringControlMessage = "Connection interrupted · Checking nursery monitoring…"
            if case BackendError.response(let code, _) = error, (400..<500).contains(code) {
                monitoringControlDeadline = .distantPast
            }
            log.monitoringCommand(phase: "failed", role: "parent", enabled: enabled, commandID: id, error: error)
            persistMonitoringControl()
        }
        checkMonitoringControlDeadline()
    }
    private func checkMonitoringControlDeadline() {
        guard let command = pendingMonitoringCommand, let deadline = monitoringControlDeadline, currentTime() >= deadline else { return }
        log.monitoringCommand(phase: "timed_out", role: "parent", enabled: command.enabled, commandID: command.id)
        monitoringControlError = command.enabled
            ? "Monitoring could not be started or verified. Open Crib Service on the nursery phone, check microphone permission and internet access, then try again. Do not rely on alerts until Monitoring is confirmed."
            : "Monitoring pause could not be verified. Check the nursery phone. Detection may still be active. If the service received your request, it stopped the current crying and connection-loss alerts. Crying alerts resume if the nursery phone still reports sustained crying."
        monitoringControlMessage = nil; pendingMonitoringCommand = nil; monitoringControlDeadline = nil
        persistMonitoringControl()
    }
    private func reconcileMonitoringControl(_ status: ParentStatus) {
        guard let pending = pendingMonitoringCommand else {
            // A heartbeat may arrive after an earlier timeout or startup failure.
            // Recover persisted warnings as soon as the actual state is verified.
            if monitoringControlError != nil, let command = status.monitoringCommand {
                _ = confirmMonitoringControl(command, status: status)
            }
            return
        }
        guard status.paired else {
            monitoringControlError = "Monitoring could not be changed because the phones are no longer paired."
            log.monitoringCommand(phase: "unpaired", role: "parent", enabled: pending.enabled, commandID: pending.id)
            pendingMonitoringCommand = nil; monitoringControlDeadline = nil; monitoringControlMessage = nil
            persistMonitoringControl()
            return
        }
        guard let command = status.monitoringCommand, command.id == pending.id else {
            checkMonitoringControlDeadline(); return
        }
        // Audio-route recovery can outlive the initial command callback. A fresh
        // post-request heartbeat proves the requested state even if that callback
        // reported failure or its acknowledgement was lost.
        if !confirmMonitoringControl(command, status: status) { checkMonitoringControlDeadline() }
    }
    @discardableResult private func confirmMonitoringControl(_ command: MonitoringCommand, status: ParentStatus) -> Bool {
        guard status.paired, status.monitoring == command.enabled, status.detectionPaused == nil,
              let heartbeat = status.lastHeartbeat, let serverTime = status.serverTime,
              heartbeat >= command.createdAt, (0...30).contains(serverTime.timeIntervalSince(heartbeat)) else { return false }
        monitoringControlMessage = command.enabled ? "Monitoring confirmed on nursery phone" : status.microphoneActive == true ? "Standby confirmed · Nursery microphone remains active" : "Monitoring stopped on nursery phone"
        if !command.enabled {
            remoteSound.disconnected(); parentMonitoringEvidence.pause(at: currentTime())
        }
        log.monitoringCommand(phase: "confirmed", role: "parent", enabled: command.enabled, commandID: command.id)
        monitoringControlError = nil; pendingMonitoringCommand = nil; monitoringControlDeadline = nil
        persistMonitoringControl()
        return true
    }
    private func applyMonitoringCommand(_ command: MonitoringCommand?, serverTime: Date?, fetchedAt: Date, using client: any BackendServing) async {
        guard let command, command.status == "pending", !starting, !managingDevice, localMonitoringReport == nil else { return }
        let remaining = command.expiresAt.timeIntervalSince(serverTime ?? command.expiresAt)
        let deadline = fetchedAt.addingTimeInterval(remaining)
        guard currentTime() < deadline else { return }
        let revision = environmentRevision, control = controlGeneration
        let handledKey = pairingKey + "|handledMonitoringCommand"
        // Persist before execution so a lost acknowledgement never replays a Start.
        if defaults.string(forKey: handledKey) != command.id.uuidString {
            defaults.set(command.id.uuidString, forKey: handledKey)
            log.monitoringCommand(phase: "received", role: "listener", enabled: command.enabled, commandID: command.id)
            if command.enabled { await start(remote: true, deadline: deadline, commandID: command.id) }
            else { pauseMonitoring(remote: true, commandID: command.id) }
        }
        guard revision == environmentRevision, control == controlGeneration, role == .listener else { return }
        // A route change can cancel the original audio.start() while recovery
        // continues. Leave this command pending and confirm on the next poll.
        guard !recoveringAudio else { return }
        let succeeded = command.enabled ? monitoring : !monitoring
        if reportedMonitoringCommand != command.id {
            reportedMonitoringCommand = command.id
            log.monitoringCommand(phase: succeeded ? "applied" : "not_applied", role: "listener", enabled: command.enabled, commandID: command.id)
        }
        do {
            try await client.completeMonitoring(command.id, succeeded: succeeded)
            guard revision == environmentRevision, control == controlGeneration else { return }
            queueHeartbeat()
        } catch { log.record("monitoring_control_failed", error: error) }
    }
    func configuredAlertTest(start id: UUID? = nil, configuration: AlertTestConfiguration? = nil,
                             stop stopID: UUID? = nil) async throws -> AlertTestSession? {
        guard paired, !managingDevice else { throw BackendError.message("Pair both iPhones before testing.") }
        let revision = environmentRevision
        let client = try await registeredClient()
        guard revision == environmentRevision else { throw CancellationError() }
        let response: AlertTestResponse
        if let stopID { response = try await client.stopAlertTest(id: stopID) }
        else if let id, let configuration {
            guard configuration.isValid else { throw BackendError.message("Choose at least one delivery and valid repeat options.") }
            response = try await client.startAlertTest(id: id, configuration: configuration)
        } else { response = try await client.alertTest() }
        guard revision == environmentRevision else { throw CancellationError() }
        return response.session
    }

    func setAlarmMethods(appWake: Bool, extensionMethod: Bool) async {
        guard role == .parent, #available(iOS 26.0, *) else { return }
        do {
            let backend = try await registeredClient()
            await SilentCryAlarmService.shared.setMethods(appWake: appWake, extensionMethod: extensionMethod, using: backend)
        } catch { SilentCryAlarmService.shared.settingUnavailable() }
    }
    func setSilentWatchAlarms(_ enabled: Bool) async {
        guard role == .parent else { return }
        if #available(iOS 26.0, *) {
            let service = SilentCryAlarmService.shared
            if !enabled { service.disableLocally(source: .user) }
            do { let backend = try await registeredClient(); await service.setEnabled(enabled, using: backend) }
            catch { service.settingUnavailable() }
        }
    }
    func sendTestPush() async {
        guard !sendingTestPush, role == .listener, paired else { return }
        guard safetyAccepted, storageHealthy, let credential else {
            error = "Resolve local storage and device registration before sending a test push."; return
        }
        sendingTestPush = true; defer { sendingTestPush = false }
        let alert = engine.queueTestAlert(listenerId: credential.deviceId)
        persist()
        guard storageHealthy else { return }
        latestTestEventID = alert.eventId
        let queuedStatus = connectivity.available ? "Test push queued. Contacting the Parent…" : "Test push queued. It will send when internet returns."
        testPushStatus = queuedStatus
        log.record("test_push_queued")
        await tick()
        if latestTestEventID == alert.eventId, testPushStatus == queuedStatus,
           engine.snapshot.pending.contains(where: { $0.alert.eventId == alert.eventId }) {
            testPushStatus = "Test push queued for retry. \(deliveryStatus)"
        }
    }
    private func audioChanged(_ status: AudioCaptureStatus) {
        if calibrationActive {
            switch status {
            case .active: audioStatus = "Checking sound · Monitoring paused"
            case .stopped: break
            case .recovering, .failed, .otherAudio:
                calibrationMessage = "Sound check interrupted. Start again when the microphone is available."
                calibrationPhase = "idle"; audio.stop()
            }
            return
        }
        let wasActive = monitoring || recoveringAudio || microphoneActive
        let wasStandby = standby
        let wasRecovering = recoveringAudio
        let wasMonitoring = monitoring
        let wasOtherAudio = otherAudioPaused
        monitoringGeneration += 1; lastHeartbeatAt = .distantPast
        monitoring = false; recoveringAudio = false; microphoneActive = false; detectionStartedAt = nil
        otherAudioPaused = false
        if case .otherAudio = status {} else { otherAudioSince = nil }
        switch status {
        case .active:
            log.record("audio_active")
            recoveringSince = nil; clearMonitoringFailure()
            meter = Array(repeating: -100, count: SoundLevelFrame.barCount); currentDBFS = -100; cryTrack.reset()
            chartNotificationTimes.removeAll(); chartSampledAt = nil
            microphoneActive = true; monitoring = !detectionPaused
            detectionStartedAt = monitoring ? currentTime() : nil
            audioStatus = standby ? "Standby · Microphone on · Cry alerts off" : "Microphone active"
            engine.markMonitoring(monitoring); lastSampleAt = currentTime(); lastHeartbeatAt = .distantPast
            needsRestart = false; error = nil
            reportStandbyInterruptionIfDue()
            let uninterruptedStandby = standby && standbyInterruptedAt != nil
            standbyInterruptedAt = nil
            if !uninterruptedStandby, !wasActive || wasRecovering || monitoring != wasMonitoring {
                engine.recordTimeline(standby ? "monitoring_paused" : wasOtherAudio ? "detection_resumed" : wasRecovering ? "audio_resumed" : "monitoring_started", at: currentTime()); persist()
            }
            queueHeartbeat()
        case .stopped:
            recoveringSince = nil; standbyInterruptedAt = nil
            detectionPaused = false
            audioStatus = "Stopped"
            if wasActive { engine.recordTimeline("monitoring_stopped", at: currentTime()) }
            engine.suspend(); persist()
            if wasActive { queueHeartbeat() }
        case .recovering(let message):
            // Route changes and resumable interruptions need no user action.
            // Suspend detection so the missing audio never extends an episode.
            recoveringAudio = true; audioStatus = message; needsRestart = false
            if !wasRecovering { recoveringSince = currentTime() }
            if wasStandby { standbyInterruptedAt = currentTime() }
            else if wasActive && !wasRecovering { engine.recordTimeline("audio_interrupted", at: currentTime()) }
            engine.suspend(); persist()
            log.record("audio_recovering")
            // Standby reports a lost microphone only once it lasts; see `tick`.
            if standbyInterruptedAt == nil { queueHeartbeat() }
        case .failed(let message):
            audioStatus = message
            if wasActive { engine.recordTimeline("audio_interrupted", at: standbyInterruptedAt ?? currentTime()) }
            standbyInterruptedAt = nil
            engine.suspend(); persist()
            error = message; needsRestart = true; recoveringSince = nil
            log.record("audio_interrupted")
            if wasMonitoring || (wasRecovering && !detectionPaused) || (wasOtherAudio && !detectionPaused) { reportUnexpectedStop() }
            queueHeartbeat()
        case .otherAudio:
            // Keep the microphone (and Standby) as they are; only detection pauses.
            // Heartbeats continue, reporting the reason to servers that accept it.
            recoveringSince = nil; standbyInterruptedAt = nil
            microphoneActive = true; otherAudioPaused = true
            if !wasOtherAudio { otherAudioSince = currentTime() }
            meter = Array(repeating: -100, count: SoundLevelFrame.barCount); currentDBFS = -100; cryTrack.reset()
            chartNotificationTimes.removeAll(); chartSampledAt = nil
            audioStatus = standby ? "Standby · Microphone on · Cry alerts off" : AudioLevelMonitor.otherAudioMessage
            lastSampleAt = currentTime(); needsRestart = false
            if wasMonitoring, !detectionPaused { engine.recordTimeline("detection_paused", at: currentTime()) }
            engine.suspend(); persist()
            queueHeartbeat()
        }
        synchronizeLiveSound()
    }
    private func reportStandbyInterruptionIfDue() {
        guard let since = standbyInterruptedAt, currentTime().timeIntervalSince(since) >= Self.briefStandbyInterruption else { return }
        standbyInterruptedAt = nil
        engine.recordTimeline("audio_interrupted", at: since); persist(); queueHeartbeat()
    }
    private func consume(_ sample: AudioLevelSample) {
        guard sample.isValid else { return }
        if calibrationActive {
            guard sample.dbFS.isFinite else { return }
            currentDBFS = sample.dbFS
            if calibrationPhase != "waiting" { calibration.record(sample.dbFS, background: calibrationPhase == "background") }
            return
        }
        // Standby samples only prove capture is healthy. Never retain, detect,
        // or publish their levels, including samples queued before a resume.
        if microphoneActive, sample.dbFS.isFinite { lastSampleAt = currentTime() }
        guard detectionStartedAt.map({ sample.timestamp >= $0 }) ?? false else { return }
        guard monitoring, let credential, storageHealthy, sample.dbFS.isFinite else { return }
        // Full-scale clipping is the loudest sound, not an invalid reading.
        let sample = AudioLevelSample(timestamp: sample.timestamp, dbFS: min(0, max(-100, sample.dbFS)), window: sample.window)
        currentDBFS = sample.dbFS
        meter.append(sample.dbFS); meter = Array(meter.suffix(SoundLevelFrame.barCount))
        cryTrack.append(readingAt: sample.timestamp)
        chartSampledAt = sample.timestamp
        let before = state; let quietBefore = engine.quietSince
        let events = engine.consume(sample, listenerId: credential.deviceId)
        log.soundAnalysis.level(sample, configuration: configuration, state: state,
            alertQueued: !events.isEmpty, episode: snapshot.current,
            nurserySound: nurserySound.playing ? nurserySound.settings.sound : nil, appActive: appActive)
        completeDetection(events, previousState: before, previousQuiet: quietBefore, at: sample.timestamp)
        // Publish the actual chart window and applied threshold, rather than
        // rebuilding or interpolating a different chart on the Parent.
        if monitoring, (0...1).contains(currentTime().timeIntervalSince(sample.timestamp)) {
            liveSound.publish(SoundLevelFrame(sampledAt: sample.timestamp.timeIntervalSince1970, levels: meter,
                threshold: threshold, state: state,
                episodeStartedAt: snapshot.current?.startedAt.timeIntervalSince1970,
                alertDuration: configuration.alertDuration,
                notificationTimes: chartNotificationTimes.filter { $0 <= sample.timestamp }.map(\.timeIntervalSince1970),
                cryScores: cryTrack.scores))
        }
    }
    private func consumeClassification(_ event: SoundClassificationEvent) {
        guard monitoring else { return }
        if case .result(let score) = event {
            guard let start = detectionStartedAt, score.windowStart >= start else { return }
        }
        cryTrack.receive(event, at: currentTime())
        let before = state; let quietBefore = engine.quietSince
        let events: [CryAlert]
        if role == .listener, let credential, storageHealthy, !calibrationActive {
            events = engine.consumeClassification(event, at: currentTime(), listenerId: credential.deviceId)
            if let inputAt = engine.latestClassifierInputAt {
                // Use capture time, not callback arrival: stale, mismatched or
                // rejected results cannot postpone a genuine microphone stall.
                let evidence = min(inputAt, currentTime())
                lastSampleAt = max(lastSampleAt ?? evidence, evidence)
            }
        } else { events = [] }
        let active = UIApplication.shared.applicationState == .active
        log.soundAnalysis.classification(event, appActive: active, alert: events.first,
                                         runningTotal: engine.lastAlertTrigger == .classifierTotal, handledAt: currentTime())
        log.classifierEvent(event, appActive: active, at: currentTime())
        completeDetection(events, previousState: before, previousQuiet: quietBefore, at: currentTime())
        // Classifier-only alerts need the same current episode in the heartbeat
        // as in the durable outbox, so server reminders and quiet resolution work.
        if !events.isEmpty { queueHeartbeat() }
    }
    private func completeDetection(_ events: [CryAlert], previousState: CryState,
                                   previousQuiet: Date?, at date: Date) {
        if !events.isEmpty { chartNotificationTimes.append(date) }
        chartNotificationTimes.removeAll { date.timeIntervalSince($0) > SoundLevelFrame.windowDuration }
        if state != previousState {
            log.record(state == .crying ? "crying_started" : state == .possibleCry ? "possible_cry" : "crying_ended")
        }
        if state == .crying, engine.quietSince != previousQuiet {
            log.record(engine.quietSince == nil ? "crying_resumed" : "quiet_gap_started")
        }
        if !events.isEmpty {
            log.record("alert_threshold_reached")
            if engine.lastAlertTrigger != .volume { log.record("classifier_alert_threshold_reached") }
        }
        let persistenceStarted = ContinuousClock.now
        if !events.isEmpty || previousState != state || date.timeIntervalSince(lastSavedAt) >= 5 {
            persist(); lastSavedAt = date
        }
        if !events.isEmpty, store != nil {
            if storageHealthy {
                let duration = persistenceStarted.duration(to: .now).components
                let elapsedMS = Int(duration.seconds * 1000 + duration.attoseconds / 1_000_000_000_000_000)
                for event in events { log.alertPersisted(event, at: currentTime(), elapsedMS: elapsedMS) }
            }
            // Deliver even when the save failed: the server deduplicates by event ID,
            // so an in-memory alert is safe to send and never worse than holding it.
            requestImmediateAlertDelivery()
        }
        if previousState == .crying, state != .crying { queueHeartbeat() }
    }
    /// Heat and Low Power Mode can throttle or end background work. The launch line
    /// has the starting values; these add each later change.
    private func startDeviceConditionLogging() {
        let center = NotificationCenter.default
        deviceConditionObservers = [
            center.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.log.record("thermal_state", code: ProcessInfo.processInfo.thermalState.rawValue) }
            },
            center.addObserver(forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.log.record("low_power_mode", code: ProcessInfo.processInfo.isLowPowerModeEnabled ? 1 : 0) }
            }
        ]
    }
    private func startInactivityRestartTracking() {
        recordInactivityRestart(inactivityRestart.launched(bootAt: Self.systemBootTime(), at: currentTime()))
        let center = NotificationCenter.default
        protectedDataObservers = [
            center.addObserver(forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.recordInactivityRestart([self.inactivityRestart.unlocked(at: self.currentTime(), source: .observed)].compactMap { $0 })
                    // A real unlock resets the real timer, so the simulation is over: say so in Diagnostics too.
                    if self.inactivityRestartTestUntil != nil { self.stopInactivityRestartTest() }
                    // Report it now: the Parent lifts its restart warning on its next status.
                    if self.role == .listener { self.queueHeartbeat() }
                }
            },
            center.addObserver(forName: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.recordInactivityRestart([self.inactivityRestart.locked(at: self.currentTime())])
                }
            }
        ]
    }
    private var inactivityRestartReport: InactivityRestartReport? {
        // A real unlock after the test started resets the real timer, so it ends the simulation.
        if let until = inactivityRestartTestUntil, until > currentTime(), let unlockAt = inactivityRestartTestUnlockAt,
           let started = inactivityRestartTestStartedAt, (inactivityRestart.lastUnlockAt ?? .distantPast) <= started {
            return InactivityRestartReport(lastUnlockAt: unlockAt, lastUnlockSource: .observed, bootAt: inactivityRestart.bootAt)
        }
        return inactivityRestart.report
    }
    /// Reports an unlock 71 h 40 min ago for 40 minutes, so the server predicts a
    /// restart 20 minutes from now. The real unlock record is unchanged, and a
    /// relaunch ends the test.
    func startInactivityRestartTest() {
        let now = currentTime()
        inactivityRestartTestUnlockAt = now.addingTimeInterval(20 * 60 - InactivityRestartTracker.interval)
        inactivityRestartTestUntil = now.addingTimeInterval(40 * 60); inactivityRestartTestStartedAt = now
        log.record("inactivity_restart_test_started"); queueHeartbeat()
    }
    func stopInactivityRestartTest() {
        inactivityRestartTestUntil = nil; inactivityRestartTestUnlockAt = nil; inactivityRestartTestStartedAt = nil
        log.record("inactivity_restart_test_stopped"); queueHeartbeat()
    }
    private func recordInactivityRestart(_ events: [InactivityRestartEvent]) {
        guard !events.isEmpty else { return }
        if let data = try? JSONEncoder().encode(inactivityRestart) { defaults.set(data, forKey: Self.inactivityRestartKey) }
        for event in events {
            // A Parent iPhone locks and unlocks all day. Only the Listener's are worth the log space.
            switch event {
            case .unlocked, .locked, .active: if role != .listener { continue }
            case .booted, .state: break
            }
            log.inactivityRestart(event)
        }
    }
    /// Tests set these; nil reads the system.
    @ObservationIgnored var passcodeSetOverride: Bool?
    @ObservationIgnored var applicationActiveOverride: Bool?
    /// Whether this iPhone had no passcode when Crib was last opened. iOS then
    /// reports no locks or unlocks, and Crib being on screen stands in for them.
    @ObservationIgnored private var deviceHasNoPasscode = false
    private var devicePasscodeSet: Bool { passcodeSetOverride ?? Self.systemPasscodeSet() }
    /// Asks only whether a passcode exists: nothing is shown and nothing is unlocked.
    /// Any answer but a definite "no passcode" keeps the ordinary tracking.
    private nonisolated static func systemPasscodeSet() -> Bool {
        var error: NSError?
        if LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) { return true }
        return !(error?.domain == LAErrorDomain && error?.code == LAError.Code.passcodeNotSet.rawValue)
    }
    /// While Crib stays on screen on an iPhone without a passcode, the iPhone is
    /// unlocked: renew the unlock (at most hourly, see the tracker) so no restart
    /// is predicted for an iPhone in use. Skipped during the Diagnostics restart test.
    private func renewUnlockWhileOpenWithoutPasscode() {
        guard tracksInactivityRestart, role == .listener, deviceHasNoPasscode, appActive,
              (inactivityRestartTestUntil ?? .distantPast) <= currentTime(),
              applicationActiveOverride ?? (UIApplication.shared.applicationState == .active),
              let renewed = inactivityRestart.activeWithoutPasscode(at: currentTime(), opened: false) else { return }
        recordInactivityRestart([renewed])
    }
    /// Wall-clock time of the current boot, including time asleep.
    private nonisolated static func systemBootTime() -> Date? {
        var value = timeval(), size = MemoryLayout<timeval>.stride
        guard sysctlbyname("kern.boottime", &value, &size, nil, 0) == 0, value.tv_sec > 0 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(value.tv_sec) + TimeInterval(value.tv_usec) / 1_000_000)
    }
    func setAppActive(_ active: Bool) {
        audio.setClassificationAppActive(active)
        appActive = active
        if active, role == .parent { Task { await notifications.refreshWakeReadiness() } }
        if !active { stopWatchTest() }
        // A locked recovery may have rebuilt capture in measurement. Opening
        // the app is the chance to get remote Play working while locked again,
        // in Standby too, since its microphone stays live.
        if active, role == .listener, microphoneActive, !nurserySound.playing, !captureTestRunning {
            voiceProcessingRestoreTask = Task { [audio] in await audio.restoreIdleVoiceProcessing() }
        }
        synchronizeLiveSound()
        observeBackgroundBenchmark()
        if active, role == .parent, defaults === UserDefaults.standard, #available(iOS 26.0, *) {
            SilentCryAlarmService.shared.observeReadiness(source: .foreground, force: true)
        }
    }
    func startBackgroundBenchmark() {
        guard role == .parent else { return }
        log.benchmark.start()
        observeBackgroundBenchmark()
    }
    private func observeBackgroundBenchmark() {
        let active = UIApplication.shared.applicationState == .active
        refreshExperiment?.maintain(parent: role == .parent, foreground: active)
        guard role == .parent else { log.benchmark.stop(); return }
        if defaults === UserDefaults.standard, #available(iOS 26.0, *) {
            SilentCryAlarmService.shared.observeReadiness(source: .appLoop)
        }
        let device = UIDevice.current
        log.benchmark.observe(.init(active: active,
            powered: device.batteryState == .unknown ? nil : device.batteryState == .charging || device.batteryState == .full,
            lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled, networkAvailable: connectivity.available,
            battery: device.batteryLevel >= 0 ? Double(device.batteryLevel) : nil))
    }
    var displayedNurserySound: NurserySoundState {
        _ = now
        return role == .parent ? remoteNurserySound.state(at: currentTime()) ?? NurserySoundState() : nurserySound
    }
    var nurserySoundIsLive: Bool {
        // Observe the periodic clock for expiry, but compare against the actual
        // current time: an update may arrive after the last clock tick.
        _ = now
        return remoteNurserySound.isLive(at: currentTime())
    }
    var canControlNurserySound: Bool {
        _ = now
        return !changingNurserySound && !managingDevice && !starting && !calibrationActive &&
        (role == .listener ? !recoveringAudio : paired && liveSoundConnected && nurserySoundIsLive)
    }
    var nurserySoundConnectionText: String {
        _ = now
        if changingNurserySound { return role == .parent ? "Waiting for nursery confirmation…" : "Updating nursery sound…" }
        if role == .listener { return "Plays on this nursery iPhone" }
        return nurserySoundIsLive ? "Plays on the nursery iPhone · Confirmed" : "Sound controls disconnected · Open the nursery app to reconnect"
    }
    func changeNurserySound(_ request: NurserySoundRequest) async {
        guard !Task.isCancelled, canControlNurserySound, request.settings.isValid else { return }
        nurserySoundError = nil
        if role == .listener {
            // A local action supersedes commands that were already in flight.
            invalidateNurserySoundCommands(cancelLocal: true, reason: "superseded")
            let id = UUID()
            logSoundCommand(phase: "requested", id: id, request: request, origin: "local")
            await applyNurserySound(request, commandID: id)
        } else {
            guard let update = remoteNurserySound.update else { return }
            let command = NurserySoundCommand(id: UUID(), controlToken: update.controlToken, request: request)
            changingNurserySound = true; pendingSoundCommand = command.id
            pendingSoundRequest = request; pendingSoundStartedAt = .now
            logSoundCommand(phase: "requested", id: command.id, request: request, origin: "remote")
            soundCommandTimeout?.cancel()
            soundCommandTimeout = Task { [weak self, timeout = nurserySoundConfirmationTimeout] in
                do { try await Task.sleep(for: timeout) } catch { return }
                guard self?.pendingSoundCommand == command.id else { return }
                self?.finishNurserySoundCommand(error: "Sound change was not confirmed. Check the nursery iPhone before trying again.", phase: "timed_out", reason: "confirmation_timeout")
            }
            do {
                try await liveSound.sendNurserySoundCommand(command)
                if pendingSoundCommand == command.id {
                    logSoundCommand(phase: "sent", id: command.id, request: request, origin: "remote", startedAt: pendingSoundStartedAt)
                }
            }
            catch {
                if pendingSoundCommand == command.id {
                    finishNurserySoundCommand(error: "Could not reach the nursery. Sound change was not confirmed.", phase: "failed", reason: "transport", underlyingError: error)
                }
            }
        }
    }
    /// Parent-side text for a Listener's sound rejection; nil when it succeeded.
    nonisolated static func nurserySoundFailureMessage(_ failure: String?) -> String? {
        switch failure {
        case nil: return nil
        case "backgroundBlocked":
            return "The nursery iPhone is locked, and iOS would not let it start sound. Open the app on the nursery iPhone, or start the sound there; Play from here then works while it stays locked."
        default: return "The nursery could not apply that sound change. Try again on the nursery iPhone."
        }
    }
    private func applyNurserySound(_ request: NurserySoundRequest, commandID: UUID, receivedAt: ContinuousClock.Instant? = nil) async {
        guard !Task.isCancelled, request.settings.isValid, safetyAccepted, role == .listener else { return }
        changingNurserySound = true
        nurserySoundError = nil
        let operation = UUID(); soundOperationID = operation
        let origin = activeRemoteSoundCommand == commandID ? "remote" : "local"
        let started = receivedAt ?? .now
        activeSoundDiagnosticID = commandID; activeSoundRequest = request; activeSoundStartedAt = started
        logSoundCommand(phase: "applying", id: commandID, request: request, origin: origin, startedAt: started)
        let revision = environmentRevision
        var failure: String?
        do {
            try await audio.setNurserySound(request, commandID: commandID)
            guard !Task.isCancelled, soundOperationID == operation, revision == environmentRevision, role == .listener else { return }
            defaults.set(try JSONEncoder().encode(request.settings), forKey: "nurserySoundSettings")
            logSoundCommand(phase: "applied", id: commandID, request: request, origin: origin, state: nurserySound, startedAt: started)
        } catch {
            guard soundOperationID == operation, revision == environmentRevision else { return }
            let blocked = (error as? NurseryAudioFailure)?.blockedInBackground == true
            failure = blocked ? "backgroundBlocked" : "playbackFailed"
            logSoundCommand(phase: "failed", id: commandID, request: request, origin: origin,
                            reason: blocked ? "background_blocked" : "playback_failed", startedAt: started, error: error)
            nurserySoundError = blocked
                ? "iOS would not start nursery sound while this iPhone was locked. Opening the app here usually lets Play from the Parent work while locked; if it fails again, start the sound here."
                : "Could not play nursery sound. Check the speaker on the nursery iPhone and try again."
        }
        changingNurserySound = false; soundOperationID = nil; activeRemoteSoundCommand = nil
        activeSoundDiagnosticID = nil; activeSoundRequest = nil; activeSoundStartedAt = nil
        // A capability authorizes edits to the state it accompanied. Revoke
        // earlier snapshots after every operation, including same-duration resets.
        soundControlTokens = NurserySoundControlTokens()
        soundAcknowledgement = origin == "remote" ? (commandID, failure) : nil
        publishNurserySoundState(); synchronizeLiveSound()
    }
    private func invalidateNurserySoundCommands(cancelLocal: Bool = false, reason: String = "context_changed") {
        soundControlGeneration += 1; soundControlTokens = NurserySoundControlTokens()
        soundCommandTask?.cancel(); soundCommandTask = nil
        if let id = activeRemoteSoundCommand { soundAcknowledgement = (id, "unavailable") }
        if cancelLocal || activeRemoteSoundCommand != nil {
            if let id = activeSoundDiagnosticID {
                logSoundCommand(phase: "cancelled", id: id, request: activeSoundRequest,
                    origin: activeRemoteSoundCommand == nil ? "local" : "remote", reason: reason, startedAt: activeSoundStartedAt)
            }
            activeSoundDiagnosticID = nil; activeSoundRequest = nil; activeSoundStartedAt = nil
            soundOperationID = nil; changingNurserySound = false
        }
        activeRemoteSoundCommand = nil
    }
    private func publishNurserySoundState() {
        guard role == .listener, paired else { return }
        let token = soundControlTokens.issue(at: currentTime())
        liveSound.publishNurserySound(NurserySoundUpdate(state: nurserySound, controlToken: token,
            commandID: soundAcknowledgement?.id, failure: soundAcknowledgement?.failure))
    }
    private func finishNurserySoundCommand(error: String?, phase: String, reason: String? = nil, underlyingError: (any Error)? = nil) {
        if let id = pendingSoundCommand {
            logSoundCommand(phase: phase, id: id, request: pendingSoundRequest, origin: "remote", reason: reason,
                            startedAt: pendingSoundStartedAt, error: underlyingError)
        }
        soundCommandTimeout?.cancel(); soundCommandTimeout = nil
        pendingSoundRequest = nil; pendingSoundStartedAt = nil
        pendingSoundCommand = nil; changingNurserySound = false; nurserySoundError = error
    }
    private func logSoundCommand(phase: String, id: UUID, request: NurserySoundRequest?, origin: String,
                                 state: NurserySoundState? = nil, reason: String? = nil,
                                 startedAt: ContinuousClock.Instant? = nil, error: (any Error)? = nil) {
        let settings = request?.settings ?? state?.settings
        log.nurserySound(phase: phase, role: role?.rawValue, origin: origin, commandID: id,
            action: request?.action.rawValue, sound: settings?.sound.rawValue, timerMinutes: settings?.timerMinutes,
            volume: settings?.volume, playing: state?.playing, remainingSeconds: state?.remainingSeconds, reason: reason,
            elapsedMS: startedAt.map { DiagnosticTiming.elapsedMS(since: $0) }, error: error)
    }
    private func clearLiveSound() {
        invalidateNurserySoundCommands()
        liveSound.disconnect(); remoteSound = RemoteSoundState(); liveSoundConnected = false
        remoteNurserySound = RemoteNurserySound(); soundControlTokens = NurserySoundControlTokens()
        soundAcknowledgement = nil; handledSoundCommands.removeAll()
        if pendingSoundCommand != nil { finishNurserySoundCommand(error: "Sound change was not confirmed. Check the nursery iPhone.", phase: "cancelled", reason: "context_changed") }
        parentMonitoringEvidence = ParentMonitoringEvidence(); parentMonitoringPairingID = nil
    }
    private func synchronizeLiveSound() {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--uitesting-offline") { return }
        #endif
        // Keep the Parent's current chart ready across tab changes. Backgrounding
        // still closes the display channel and invalidates the last live reading.
        let needed = role == .listener ? microphoneActive || recoveringAudio || nurserySound.playing || appActive : role == .parent && appActive
        guard needed, paired, !managingDevice, connectivity.available,
              let credential, credential.registered, let url = URL(string: backendURL) else {
            liveSound.disconnect(); return
        }
        liveSound.connect(baseURL: url, credential: credential)
    }
    private func persist() {
        guard let store, storageHealthy else { return }
        if let credential { engine.scopeTimeline(to: "\(backendURL)|\(credential.deviceId)") }
        do { try store.save(engine.snapshot) }
        catch {
            let wasMonitoring = monitoring
            storageHealthy = false; storageFailure = error; monitoring = false; audio.stop()
            self.error = "Monitoring stopped: metadata could not be saved. \(error.localizedDescription)"
            log.record("metadata_write_failed", error: error)
            // Tell the Parent the nursery is no longer covered; alerts already in
            // memory, including one queued by this save, are still delivered.
            if wasMonitoring { reportUnexpectedStop() }
        }
    }
    func saveSettings(_ config: MonitoringConfiguration) {
        guard config.isValid else { error = "Check alert timing, quiet reset, repeat interval, and sound threshold (−60 to −10 dBFS)."; return }
        configuration = config; engine.configure(config); persist()
        settingsGeneration += 1
        settingsDirty = true; defaults.set(true, forKey: "settingsDirty")
        requestSettingsUpload()
    }
    /// Uploads now rather than on the next network loop pass, which can be held
    /// up by a slow status refresh or Watch sync.
    private func requestSettingsUpload() {
        guard settingsDirty, paired, settingsTask == nil, !managingDevice, connectivity.available else { return }
        let revision = environmentRevision
        Task { [weak self] in
            guard let self, let client = try? await self.registeredClient(),
                  revision == self.environmentRevision else { return }
            self.synchronizeSettings(using: client)
        }
    }
    private func applyRemote(_ config: MonitoringConfiguration) {
        guard config.isValid else { return }
        configuration = config; engine.configure(config); persist()
    }
    private func updateLocalState() {
        scheduleWatchTestIfDue()
        observeBackgroundBenchmark()
        let displayBefore = parentMonitoringDisplayState
        now = currentTime(); let device = UIDevice.current
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--uitesting-live-sound") && !ProcessInfo.processInfo.arguments.contains("--uitesting-chart-paused") && !ProcessInfo.processInfo.arguments.contains("--uitesting-live-once") { seedLiveSoundFrameForUITest() }
        #endif
        batteryLevel = device.batteryLevel >= 0 ? Double(device.batteryLevel) : nil
        var powered = device.batteryState == .charging || device.batteryState == .full
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--uitesting-low-battery") { batteryLevel = 0.1; powered = false; powerObserved = true }
        #endif
        // The first reading after launch is the starting state, not a change: a
        // relaunch on the charger must not add "connected to power" to the timeline.
        if powerObserved, powerConnected != powered, role == .listener, paired {
            engine.recordTimeline(powered ? "power_connected" : "power_disconnected", at: now); persist()
        }
        if device.batteryState != .unknown { powerObserved = true }
        powerConnected = powered
        if microphoneActive, let lastSampleAt, now.timeIntervalSince(lastSampleAt) > 3 {
            let wasCovering = monitoring || (otherAudioPaused && !detectionPaused)
            log.record("audio_stalled")
            // Queue the stop alert and begin its upload (under background time)
            // before releasing audio: without capture, iOS soon suspends the app.
            if wasCovering { reportUnexpectedStop() }
            haltMonitoring(source: "automatic", reason: "audio_stalled"); error = "Monitoring stopped: microphone samples stopped arriving."; needsRestart = true
        }
        // Detection has been off for a minute without anyone pausing it. Once the
        // sound has stopped, detection is only waiting out its resume delay; an
        // alert then would arrive after the problem ended (and wake AlarmKit).
        // Sampled every tick so the check consumes what the monitor heard.
        let otherAudioHeard = audio.otherAudioHeardSinceLastCheck()
        if otherAudioPaused, !detectionPaused, otherAudioHeard,
           let since = otherAudioSince, now.timeIntervalSince(since) >= 60 {
            reportUnexpectedStop(reason: CryAlert.otherAudioReason)
        }
        // An interruption that never ends (or never reports its end) leaves the
        // nursery unmonitored. Keep waiting to resume, but tell the Parent.
        if recoveringAudio, !detectionPaused, let since = recoveringSince, now.timeIntervalSince(since) >= 60 {
            reportUnexpectedStop()
        }
        synchronizeLiveSound()
        recordBatterySample()
        scheduleHeartbeatIfDue()
        checkMonitoringControlDeadline()
        if displayBefore != parentMonitoringDisplayState { publishWatch() }
        if let retry = parentWarningRetryAt, now >= retry, parentWarningTask == nil {
            parentWarningUpdatePending = true
            dispatchParentConnectionWarning()
        }
    }
    #if DEBUG
    /// The same cry lane on both phones, rising into the alert range at the end.
    static let uiTestCryTrack = CryScoreTrack(scores: (0..<SoundLevelFrame.barCount).map { $0 < 8 ? nil : min(0.92, Double($0 / 4) * 0.035) })
    private func seedLiveSoundFrameForUITest() {
        if role == .parent,
           ProcessInfo.processInfo.arguments.contains("--uitesting-listener-started") ||
           (parentStatus?.monitoring == true && !ProcessInfo.processInfo.arguments.contains("--uitesting-listener-stale")) {
            remoteSound.receive(SoundLevelFrame(sampledAt: now.timeIntervalSince1970, levels: meter,
                threshold: threshold, state: .quiet, alertDuration: configuration.alertDuration,
                cryScores: Self.uiTestCryTrack.scores), at: now)
            parentMonitoringEvidence.receiveLive(at: now)
        }
    }
    #endif
    private func recordBatterySample() {
        guard role == .listener else { return }
        let device = UIDevice.current
        log.battery(batteryLevel: device.batteryLevel >= 0 ? Double(device.batteryLevel) : nil,
                    powerConnected: device.batteryState == .unknown ? nil : device.batteryState == .charging || device.batteryState == .full,
                    monitoring: monitoring || (recoveringAudio && !detectionPaused), audioActive: microphoneActive,
                    lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
                    appActive: UIApplication.shared.applicationState == .active, at: currentTime())
    }
    private var parentWarningScope: String { "\(backendURL)|\(credential?.deviceId.uuidString ?? "none")" }
    private func setParentConnectionDeadline(_ deadline: Date?, force: Bool = false) {
        guard force || deadline != parentConnectionDeadline else { return }
        parentConnectionDeadline = deadline
        if let deadline {
            defaults.set(deadline, forKey: Self.parentWarningDeadlineKey)
            defaults.set(parentWarningScope, forKey: Self.parentWarningScopeKey)
        } else {
            defaults.removeObject(forKey: Self.parentWarningDeadlineKey)
            defaults.removeObject(forKey: Self.parentWarningScopeKey)
        }
        parentWarningUpdatePending = true
        parentWarningRetryAt = nil
        dispatchParentConnectionWarning()
    }
    private func dispatchParentConnectionWarning() {
        guard parentWarningTask == nil else { return }
        parentWarningTask = Task { [weak self] in
            guard let self else { return }
            while self.parentWarningUpdatePending {
                let deadline = self.parentConnectionDeadline
                self.parentWarningUpdatePending = false
                do {
                    try await self.notifications.setParentConnectionDeadline(deadline)
                    if let deadline { self.defaults.set(deadline, forKey: Self.parentWarningScheduledKey) }
                    else { self.defaults.removeObject(forKey: Self.parentWarningScheduledKey) }
                    if !self.parentWarningUpdatePending {
                        self.parentConnectionWarningError = nil; self.parentWarningRetryAt = nil
                    }
                    self.log.record(deadline == nil ? "parent_connection_warning_cancelled" : "parent_connection_warning_armed")
                } catch {
                    if !self.parentWarningUpdatePending {
                        self.parentConnectionWarningError = error.localizedDescription
                        self.parentWarningRetryAt = self.currentTime().addingTimeInterval(15)
                    }
                    self.log.record("parent_connection_warning_failed", error: error)
                }
            }
            self.parentWarningTask = nil
        }
    }
    func tick() async {
        scheduleWatchTestIfDue()
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--uitesting-offline") { return }
        #endif
        guard !managingDevice else { return }
        checkMonitoringControlDeadline()
        renewUnlockWhileOpenWithoutPasscode()
        reportStandbyInterruptionIfDue()
        scheduleHeartbeatIfDue()
        guard connectivity.available else {
            deliveryStatus = connectivity.checked ? "Internet unavailable. Alerts cannot currently be delivered." : "Checking connectivity…"
            return
        }
        guard !backendURL.isEmpty, role != nil else { return }
        do {
            let revision = environmentRevision
            let client = try await registeredClient()
            guard revision == environmentRevision else { return }
            synchronizeSettings(using: client)
            guard revision == environmentRevision else { return }
            if role == .parent {
                // iOS freezes requests when it suspends the app, leaving them to time out
                // minutes later. In the background only Watch acknowledgements, which must
                // not wait, are uploaded; polling resumes in the foreground. A new push
                // token is uploaded from registration and refresh, under background time;
                // this foreground pass retries one whose upload failed.
                if appActive, let pushToken, pushToken != uploadedToken { try await uploadPushToken(pushToken) }
                if now.timeIntervalSince(lastWatchRetryAt) >= 15 {
                    lastWatchRetryAt = now
                    if watch.activated, !watch.installed, parentStatus?.watchPushRegistered == true {
                        pendingWatchToken = nil; hasPendingWatchToken = true
                    }
                    await syncWatchCommands()
                }
                if appActive, currentTime() >= nextParentRefreshAt { await refreshParent() }
            } else if role == .listener {
                await flushLocalMonitoringReport(using: client)
                guard revision == environmentRevision, role == .listener else { return }
                refreshListenerPairing(using: client)
                guard paired else { return }
                scheduleHeartbeatIfDue()
                guard revision == environmentRevision, role == .listener else { return }
                await deliverAlerts(using: client, revision: revision)
            }
        } catch {
            deliveryStatus = "Backend unavailable: \(error.localizedDescription)"; log.record("backend_unavailable", error: error)
            if let current = try? self.client() { noteAuthenticationFailure(error, client: current) }
        }
    }
    private func retryBackedOffAlerts() {
        guard role == .listener, paired, engine.retryBackedOffAlerts(at: currentTime()) else { return }
        persist(); log.record("alert_retry_after_recovery")
        requestImmediateAlertDelivery()
    }
    private func requestImmediateAlertDelivery() {
        alertDeliveryRequested = true
        guard immediateAlertTask == nil else { return }
        // Alerts are often queued as capture ends (an interruption, a stall), when
        // iOS is about to suspend a locked Listener. Hold background time from now.
        let grant = BackgroundTimeGrant.begin("alert-delivery") { [weak self] in self?.log.record("background_time_expired") }
        immediateAlertTask = Task { [weak self] in
            defer { grant.end() }
            guard let self else { return }
            defer { self.immediateAlertTask = nil }
            let revision = self.environmentRevision
            guard !self.managingDevice, self.role == .listener, self.paired,
                  self.connectivity.available else { return }
            do {
                let client = try await self.registeredClient()
                await self.deliverAlerts(using: client, revision: revision)
            } catch { self.log.record("backend_unavailable", error: error) }
        }
    }
    private func deliverAlerts(using client: any BackendServing, revision: Int) async {
        alertDeliveryRequested = true
        if let alertDeliveryTask { await alertDeliveryTask.value; return }
        let grant = BackgroundTimeGrant.begin("alert-delivery") { [weak self] in self?.log.record("background_time_expired") }
        let task = Task { [weak self] in
            defer { grant.end() }
            guard let self else { return }
            defer { self.alertDeliveryTask = nil }
            while self.alertDeliveryRequested {
                self.alertDeliveryRequested = false
                guard !Task.isCancelled, revision == self.environmentRevision, !self.managingDevice,
                      self.role == .listener, self.paired, self.connectivity.available else { return }
                // The server acknowledges (and the Listener then drops) an upload judged
                // against an older applied Stop. Hold the outbox until this Start is
                // recorded; the one-second tick retries the report and then the alerts.
                // The hold ends early once the server shows no such Stop applies, as
                // after it records a Start from this Listener's monitoring heartbeats.
                await self.flushLocalMonitoringReport(using: client)
                guard revision == self.environmentRevision else { return }
                if let report = self.localMonitoringReport, report.enabled, !self.snapshot.pending.isEmpty {
                    guard self.serverIgnoresEarlierStop else { self.log.record("alert_held_for_monitoring_report"); return }
                    if self.holdReleaseLogged != report.id { self.holdReleaseLogged = report.id; self.log.record("alert_hold_released_server_started") }
                }
                await self.flushAlerts(using: client, revision: revision)
            }
        }
        alertDeliveryTask = task
        await task.value
    }
    /// Whether the server would judge a new alert without an older Stop, although
    /// this Listener's Start report has not been recorded. Either the server's
    /// latest command, requested after that Start, suppresses nothing; or a server
    /// that records a Start from monitoring heartbeats accepted one sent after the
    /// Stop could have expired (30 seconds after it, plus margin).
    private var serverIgnoresEarlierStop: Bool {
        guard let queuedAt = localMonitoringReportQueuedAt else { return false }
        if let observed = observedServerCommand, observed.requestedAt >= queuedAt,
           !(observed.command.map(Self.suppressesAlerts) ?? false) { return true }
        guard ServerFeatures.shared.heartbeatStart, let accepted = monitoringHeartbeatAcceptedAt else { return false }
        return accepted >= queuedAt.addingTimeInterval(35)
    }
    /// Mirrors the Worker: an applied Stop, or a pending one, silences new alerts.
    private static func suppressesAlerts(_ command: MonitoringCommand) -> Bool {
        !command.enabled && (command.status == "applied" || command.status == "pending")
    }
    private func flushAlerts(using client: any BackendServing, revision: Int) async {
        await alerts.deliverReady(snapshot.pending, listenerId: client.credential.deviceId, now: currentTime(), sender: client,
                                  willSend: { [self] alert, attempt in log.alertUploadStarted(alert, attempt: attempt, at: currentTime()) }) { alert, result in
            guard revision == environmentRevision else { return }
            switch result {
            case .success(let receipt): log.alertReceipt(alert, status: receipt.status, at: currentTime())
            // A rejection retires the event; tie that to it in the per-event trace.
            case .failure(let failure): log.alertReceipt(alert, status: failure is AlertRejection ? "rejected" : "request_failed", at: currentTime())
            }
            if case .success(let receipt) = result, ["sent", "resolved", "acknowledged"].contains(receipt.status) { lastAlertRejection = nil }
            switch result {
            case .success(let receipt) where receipt.status == "sent":
                engine.delivered(alert.eventId, at: Date()); log.record("alert_apns_accepted")
                deliveryStatus = "Connected · APNs accepted alert"
            case .success(let receipt) where receipt.status == "resolved":
                engine.acknowledged(alert.eventId)
                log.record("alert_resolved")
                deliveryStatus = "Episode settled · alert retired"
            case .success(let receipt) where receipt.status == "acknowledged":
                engine.acknowledged(alert.eventId)
                log.record("alert_acknowledged")
                deliveryStatus = "Alert acknowledged on Parent"
            case .success(let receipt) where receipt.status == "failed":
                engine.permanentlyFailed(alert.eventId, at: currentTime())
                deliveryStatus = "Alert delivery failed. Check Worker/APNs diagnostics."
                log.record("alert_delivery_failed")
            case .success(let receipt):
                engine.failed(alert.eventId, at: Date())
                switch receipt.status {
                case "uncertain": deliveryStatus = "Alert delivery uncertain. Check the Parent iPhone."; log.record("alert_uncertain")
                case "blocked": deliveryStatus = "Alert blocked. Open Parent Mode and enable notifications."; log.record("alert_blocked")
                default: deliveryStatus = "Alert queued on server (\(receipt.status))."; log.record("alert_server_pending")
                }
            case .failure(let rejection as AlertRejection):
                // The Worker marked this alert invalid; no later attempt can succeed.
                // Surface it, and let a still-crying episode queue a fresh alert.
                engine.rejected(alert.eventId, at: currentTime())
                lastAlertRejection = rejection.message
                deliveryStatus = "Alert rejected by server: \(rejection.message)"
                log.record("alert_rejected", error: rejection)
            case .failure(let failure):
                engine.failed(alert.eventId, at: Date()); deliveryStatus = "Alert pending: \(failure.localizedDescription)"
                log.record("alert_retry_scheduled", error: failure)
                noteAuthenticationFailure(failure, client: client)
            }
            if alert.eventId == latestTestEventID {
                if case .success(let receipt) = result, receipt.status == "sent" {
                    testPushStatus = "APNs accepted the test push. Check the Parent iPhone and any registered Apple Watch."
                    log.record("test_push_apns_accepted")
                } else { testPushStatus = "Test push: \(deliveryStatus)" }
            }
            persist()
        }
    }
    private func synchronizeSettings(using client: any BackendServing) {
        guard settingsDirty, paired, settingsTask == nil else { return }
        let revision = environmentRevision, generation = settingsGeneration
        let config = configuration
        settingsTask = Task { [weak self] in
            do {
                try await client.settings(config)
                guard let self else { return }
                self.settingsTask = nil
                guard revision == self.environmentRevision else { return }
                guard generation == self.settingsGeneration else {
                    // A newer edit arrived mid-upload: send it now.
                    self.requestSettingsUpload(); return
                }
                self.settingsDirty = false; self.defaults.set(false, forKey: "settingsDirty")
                self.log.record("settings_synced")
                // Invalidate remote reads begun before this upload finished.
                self.settingsGeneration += 1
                if self.role == .parent {
                    self.settingsConfirmationDeadline = self.currentTime().addingTimeInterval(20)
                    self.nextParentRefreshAt = min(self.nextParentRefreshAt, self.currentTime().addingTimeInterval(2))
                }
            } catch {
                guard let self else { return }
                self.settingsTask = nil
                guard revision == self.environmentRevision else { return }
                self.deliveryStatus = "Settings sync pending: \(error.localizedDescription)"
                self.log.record("settings_sync_failed", error: error)
            }
        }
    }
    private var heartbeatKey: String? {
        guard role == .listener, let credential else { return nil }
        return "\(backendURL)|\(credential.deviceId)"
    }
    private func heartbeatValue(listenerID: UUID) -> Heartbeat {
        func remote(_ episode: CryEpisode) -> RemoteEpisode {
            RemoteEpisode(id: episode.id, startedAt: episode.startedAt, endedAt: episode.endedAt, alertSentAt: episode.alertSentAt, quietConfirmed: episode.quietConfirmed)
        }
        return Heartbeat(listenerId: listenerID, timestamp: currentTime(), monitoring: monitoring,
                         batteryLevel: batteryLevel, powerConnected: powerConnected, state: state,
                         currentEpisode: snapshot.current.map(remote), episodes: Array(snapshot.history.prefix(100)).map(remote), appliedConfiguration: configuration,
                         timelineEvents: Array(snapshot.timelineEvents.filter { snapshot.pendingTimelineIDs.contains($0.id) }.prefix(100)),
                         microphoneActive: microphoneActive,
                         detectionPaused: otherAudioPaused && !detectionPaused ? CryAlert.otherAudioReason
                            : interruptedCoverage ? CryAlert.audioInterruptedReason : nil,
                         inactivityRestart: tracksInactivityRestart ? inactivityRestartReport : nil)
    }
    /// Capture stopped without a person's Stop or Pause: audio is still recovering
    /// (an interruption on a locked Listener), or capture failed and its stop alert
    /// has not been uploaded. Report it so the server keeps covering the nursery:
    /// iOS usually suspends such a Listener, and its silence must reach the Parent.
    private var interruptedCoverage: Bool {
        guard role == .listener, !monitoring, !microphoneActive, !detectionPaused else { return false }
        return recoveringAudio || snapshot.pending.contains { $0.alert.isMonitoringFailure }
    }
    private func scheduleHeartbeatIfDue() {
        guard !managingDevice else { return }
        let available = connectivity.available
        if available != lastConnectivityAvailable {
            log.record(available ? "network_available" : "network_unavailable")
            if role == .listener, paired {
                engine.recordTimeline(available ? "network_restored" : "network_lost", at: currentTime()); persist()
            }
        }
        if available && !lastConnectivityAvailable {
            // A recovered path gets one immediate attempt, then normal backoff.
            for key in Array(pendingHeartbeats.keys) { pendingHeartbeats[key]?.nextAttemptAt = currentTime() }
            retryBackedOffAlerts()
        }
        lastConnectivityAvailable = available
        if (microphoneActive || monitoring || interruptedCoverage || !snapshot.pendingTimelineIDs.isEmpty), let key = heartbeatKey, pendingHeartbeats[key] == nil,
           currentTime().timeIntervalSince(lastHeartbeatAt) >= 15 {
            queueHeartbeat()
        }
        dispatchHeartbeatIfReady()
    }
    /// Capture the Listener identity before a role change. A new state replaces
    /// obsolete queued work, while an in-flight request finishes before the next.
    private func queueHeartbeat() {
        guard paired, let key = heartbeatKey, let client = try? client() else { return }
        pendingHeartbeats[key] = HeartbeatRequest(client: client, value: heartbeatValue(listenerID: client.credential.deviceId),
                                                  revision: environmentRevision, settingsGeneration: settingsGeneration,
                                                  observation: monitoringGeneration)
        dispatchHeartbeatIfReady()
    }
    private func dispatchHeartbeatIfReady() {
        guard connectivity.available, heartbeatTask == nil,
              let entry = pendingHeartbeats.filter({ $0.value.nextAttemptAt <= currentTime() })
                .min(by: { $0.value.nextAttemptAt < $1.value.nextAttemptAt }) else { return }
        let key = entry.key
        var request = entry.value
        if request.revision == environmentRevision, request.observation == monitoringGeneration {
            // Refresh metadata at dispatch, without resetting a retry's backoff.
            request.value = heartbeatValue(listenerID: request.client.credential.deviceId)
            request.settingsGeneration = settingsGeneration
        }
        let attempt = request
        // A status change (an interruption, a stall) often comes just before iOS
        // suspends the Listener; hold background time until the server has it.
        let grant = BackgroundTimeGrant.begin("heartbeat") {}
        heartbeatTask = Task { [weak self] in
            defer { grant.end() }
            guard let self else { return }
            // A stop/restart may have superseded this task before it even ran.
            guard self.pendingHeartbeats[key]?.id == attempt.id else {
                self.heartbeatTask = nil; self.scheduleHeartbeatIfDue(); return
            }
            do {
                let config = try await attempt.client.heartbeat(attempt.value)
                if attempt.revision == self.environmentRevision {
                    self.engine.uploadedTimeline(Set((attempt.value.timelineEvents ?? []).map(\.id))); self.persist()
                    if attempt.value.monitoring, attempt.value.timestamp > (self.monitoringHeartbeatAcceptedAt ?? .distantPast) {
                        self.monitoringHeartbeatAcceptedAt = attempt.value.timestamp
                    }
                }
                if attempt.failures > 0 {
                    self.log.record("heartbeat_recovered")
                    // The backend is reachable again even if the network path never
                    // changed (WAN or Worker outage); do not leave a cry alert backed off.
                    if attempt.revision == self.environmentRevision { self.retryBackedOffAlerts() }
                }
                if self.pendingHeartbeats[key]?.id == attempt.id { self.pendingHeartbeats.removeValue(forKey: key) }
                if attempt.revision == self.environmentRevision, attempt.observation == self.monitoringGeneration {
                    self.lastHeartbeatAt = self.currentTime()
                    // Keep a rejection visible until a later alert is accepted.
                    self.deliveryStatus = self.lastAlertRejection.map { "Connected · Last alert rejected by server: \($0)" } ?? "Connected"
                    if !self.settingsDirty, attempt.settingsGeneration == self.settingsGeneration {
                        self.applyRemote(config)
                        if attempt.value.appliedConfiguration != config { self.queueHeartbeat() }
                    }
                }
            } catch {
                if var pending = self.pendingHeartbeats[key], pending.id == attempt.id {
                    pending.failures += 1
                    let base = min(30.0, pow(2, Double(min(pending.failures, 5))))
                    let delay = min(30, base * min(1.1, max(0.9, self.heartbeatJitter())))
                    pending.nextAttemptAt = self.currentTime().addingTimeInterval(delay)
                    self.pendingHeartbeats[key] = pending
                    self.log.record("heartbeat_retry_scheduled", error: error)
                }
                if attempt.revision == self.environmentRevision { self.noteAuthenticationFailure(error, client: attempt.client) }
                if attempt.revision == self.environmentRevision, attempt.observation == self.monitoringGeneration {
                    self.deliveryStatus = "Monitoring status update pending: \(error.localizedDescription)"
                }
            }
            self.heartbeatTask = nil
            self.scheduleHeartbeatIfDue()
        }
    }
    func refreshParent() async {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--uitesting-live-sound") || ProcessInfo.processInfo.arguments.contains("--uitesting-timeline") { return }
        #endif
        guard role == .parent else { return }
        if let task = parentRefreshTask { await task.value; return }
        // Hold background time for the whole refresh, from its start. iOS freezes a
        // request when it suspends the app, and the app can leave the foreground
        // before a refresh begins, so a hook at suspension cannot reliably cover it.
        let grant = BackgroundTimeGrant.begin("parent-refresh") { [weak self] in self?.log.record("background_time_expired") }
        let task = Task { [weak self] in
            defer { grant.end() }
            guard let self else { return }
            // A background refresh is also a chance to repair a missed upload.
            await self.uploadPushTokenIfNeeded()
            await self.fetchParentStatus()
        }
        parentRefreshTask = task
        await task.value
        parentRefreshTask = nil
    }
    /// Whether the server holds an APNs token for this Parent iPhone. In a
    /// family the pair's flag describes the owner's phone, so use this
    /// caregiver's own entry.
    private func serverHasPhoneToken(_ status: ParentStatus) -> Bool? {
        if let duty = status.caregiverDuty { return duty.caregivers.first { $0.id == duty.myId }?.phoneRegistered }
        // pairingID begins with the owner's ID: never apply the owner's flag to a partner.
        if let pairing = status.pairingID, let credential,
           !pairing.lowercased().hasPrefix(credential.deviceId.uuidString.lowercased() + "|") { return nil }
        return status.phonePushRegistered
    }
    /// The Worker drops a token Apple rejects. An upload this iPhone believes
    /// succeeded is then stale: register again and upload whatever iOS returns.
    private func repairMissingPushToken(_ status: ParentStatus) {
        guard status.paired, serverHasPhoneToken(status) == false, uploadedToken != nil else { return }
        uploadedToken = nil; log.record("push_token_missing_on_server")
        Task { [weak self] in
            guard let self else { return }
            await self.notifications.register()
            await self.uploadPushTokenIfNeeded()
        }
    }
    static let parentPhoneRegistrationTitle = "Parent iPhone not registered for alerts"
    /// Shown on both iPhones while the server has no push token for the Parent
    /// iPhone. A cry then reaches the Watch alone, if any, which may not wake anyone.
    var parentPhoneRegistrationWarning: String? {
        switch role {
        case .parent:
            guard paired, let status = parentStatus, status.paired, serverHasPhoneToken(status) == false else { return nil }
            let watch = status.watchPushRegistered == true ? " Crying alerts reach only your Apple Watch, which may not wake you." : " Crying alerts cannot reach you."
            return "The server has no push token for this iPhone.\(watch) Keep Crib Service open with internet and notifications allowed for a moment so it can register again."
        case .listener:
            let fresh = listenerPairStatusReceivedAt.map { (-5...30).contains(now.timeIntervalSince($0)) } == true && connectivity.available
            guard paired, fresh, let status = listenerPairStatus, status.phonePushRegistered == false else { return nil }
            let watch = status.watchPushRegistered == true ? " Crying alerts go only to the Apple Watch, which may not wake anyone." : " Crying alerts cannot reach the parent."
            return "The server has no push token for the Parent iPhone.\(watch) Open Crib Service on the Parent iPhone, with notifications allowed, to register it again."
        case nil:
            return nil
        }
    }
    /// Uploads a Parent push token the backend has not yet accepted, holding
    /// background time so a suspension cannot freeze the request.
    func uploadPushTokenIfNeeded() async {
        guard role == .parent, connectivity.available, !backendURL.isEmpty, let token = pushToken, token != uploadedToken else { return }
        do { try await uploadPushToken(token) } catch { log.record("push_token_upload_failed", error: error) }
    }
    private func uploadPushToken(_ token: String) async throws {
        // Clear a finished upload here too: awaiting a completed task does not
        // suspend, so leaving it set would spin the main actor before its owner
        // could resume and clear it.
        while let running = pushTokenUploadTask {
            _ = await running.value
            if pushTokenUploadTask == running { pushTokenUploadTask = nil }
        }
        guard role == .parent, token == pushToken, token != uploadedToken else { return }
        let revision = environmentRevision
        let grant = BackgroundTimeGrant.begin("push-token-upload") { [weak self] in self?.log.record("background_time_expired") }
        let task = Task { [weak self] () -> (any Error)? in
            defer { grant.end() }
            guard let self else { return nil }
            do {
                let client = try await self.registeredClient()
                guard revision == self.environmentRevision, self.role == .parent else { return nil }
                try await client.pushToken(token)
                guard revision == self.environmentRevision, self.pushToken == token else { return nil }
                self.uploadedToken = token; self.log.record("push_token_uploaded")
                return nil
            } catch { return error }
        }
        pushTokenUploadTask = task
        let failure = await task.value
        if pushTokenUploadTask == task { pushTokenUploadTask = nil }
        if let failure { throw failure }
    }
    private func fetchParentStatus() async {
        let revision = environmentRevision, generation = settingsGeneration, alerts = listenerAlertGeneration
        let checkedAt = currentTime()
        do {
            let client = try await registeredClient(); var status = try await client.status()
            guard revision == environmentRevision, alerts == listenerAlertGeneration, role == .parent else { return }
            // A poll started before a confirmed swap must not undo that swap.
            if status.pairingID == parentStatus?.pairingID,
               let currentDuty = parentStatus?.caregiverDuty,
               let incomingDuty = status.caregiverDuty, currentDuty.revision > incomingDuty.revision {
                status.caregiverDuty = currentDuty
            }
            if #available(iOS 26.0, *), defaults === UserDefaults.standard {
                await SilentCryAlarmService.shared.synchronize(using: client, status: status, checkedAt: checkedAt)
                guard revision == environmentRevision, alerts == listenerAlertGeneration, role == .parent else { return }
            }
            if !status.paired || (parentStatus?.pairingID != nil && parentStatus?.pairingID != status.pairingID) {
                timeline = nil; timelineError = nil; clearLiveSound()
                settingsConfirmationDeadline = .distantPast
            }
            parentStatus = status; paired = status.paired; defaults.set(paired, forKey: pairingKey)
            notificationsCheckedAt = checkedAt
            repairMissingPushToken(status)
            // Only fresh Listener evidence may renew a hypothetical quiet deadline.
            if status.paired, status.monitoring == true, status.state == .quiet,
               let serverTime = status.serverTime, let heartbeat = status.lastHeartbeat,
               (0...45).contains(serverTime.timeIntervalSince(heartbeat) + max(0, currentTime().timeIntervalSince(checkedAt))) {
                log.benchmark.verifiedQuiet()
            }
            if let relevance = status.notificationRelevance {
                await notifications.cleanUpAlerts(using: relevance, deliveredBefore: checkedAt)
                guard revision == environmentRevision, role == .parent else { return }
            }
            synchronizeLiveSound()
            reconcileMonitoringControl(status)
            // Only a successful server response renews the local warning. A failed
            // or suspended request leaves the previous OS notification untouched.
            let warn = localConnectionWarningEnabled && status.paired && status.monitoring == true
            setParentConnectionDeadline(warn ? currentTime().addingTimeInterval(ConnectionWarningNotification.timeout) : nil)
            if !settingsDirty, generation == settingsGeneration { applyRemote(status.configuration) }
            var delay = pendingMonitoringCommand != nil ? 1 : status.refreshDelay()
            if status.paired, currentTime() < settingsConfirmationDeadline {
                if status.listenerConfiguration == configuration { settingsConfirmationDeadline = .distantPast }
                else { delay = min(delay, 2) }
            }
            nextParentRefreshAt = currentTime().addingTimeInterval(delay)
            deliveryStatus = "Connected"; error = nil
            publishWatch()
        } catch {
            guard revision == environmentRevision, role == .parent else { return }
            deliveryStatus = "Status unavailable: \(error.localizedDescription)"; parentStatus = nil
            nextParentRefreshAt = currentTime().addingTimeInterval(pendingMonitoringCommand == nil ? 15 : 1)
            checkMonitoringControlDeadline()
            log.record("parent_status_failed", error: error)
            if let current = try? client() { noteAuthenticationFailure(error, client: current) }
            publishWatch()
        }
    }
    private func observePairing(_ status: ParentStatus) {
        let identityKey = pairingKey + "|identity"
        let previous = defaults.string(forKey: identityKey)
        if (!status.paired && paired) || (previous != nil && status.pairingID != nil && previous != status.pairingID) {
            clearLiveSound()
            // The old pairing is gone: discard its unsent report rather than retrying it.
            resetMonitoringControl(); clearLocalMonitoringReport()
            haltMonitoring(source: "automatic", reason: "pairing_changed"); pendingHeartbeats.removeAll(); timeline = nil; timelineError = nil
            engine = CrySessionManager(); configuration = engine.snapshot.configuration; persist()
            settingsDirty = false; defaults.set(false, forKey: "settingsDirty")
            needsRestart = false
        }
        paired = status.paired; defaults.set(paired, forKey: pairingKey)
        listenerPairStatus = status.paired ? status : nil
        listenerPairStatusReceivedAt = status.paired ? currentTime() : nil
        if let identity = status.pairingID { defaults.set(identity, forKey: identityKey) }
        else { defaults.removeObject(forKey: identityKey) }
    }
    private func refreshListenerPairing(using client: any BackendServing) {
        guard listenerStatusTask == nil, currentTime().timeIntervalSince(lastRefreshAt) >= 3 else { return }
        lastRefreshAt = currentTime()
        let revision = environmentRevision, control = controlGeneration, alerts = listenerAlertGeneration
        let generation = settingsGeneration
        listenerStatusTask = Task { [weak self] in
            defer { self?.listenerStatusTask = nil }
            do {
                guard let self else { return }
                let fetchedAt = self.currentTime()
                let status = try await client.status()
                guard revision == self.environmentRevision, control == self.controlGeneration, alerts == self.listenerAlertGeneration, self.role == .listener else { return }
                self.observePairing(status)
                if status.paired { self.observedServerCommand = (status.monitoringCommand, fetchedAt) }
                // An idle Listener sends no heartbeats, so this poll is its only
                // source of Parent settings. Report a change once so the Parent
                // can confirm it was applied.
                // Skip while a heartbeat is queued, in flight, or answered during this
                // poll: its reply may be newer, and replacing it would reset backoff.
                let heartbeatIdle = self.heartbeatTask == nil && self.lastHeartbeatAt < fetchedAt
                    && self.heartbeatKey.map { self.pendingHeartbeats[$0] == nil } ?? true
                if status.paired, heartbeatIdle, !self.settingsDirty, generation == self.settingsGeneration,
                   status.configuration.isValid, status.configuration != self.configuration {
                    self.applyRemote(status.configuration)
                    self.queueHeartbeat()
                }
                if status.paired { await self.applyMonitoringCommand(status.monitoringCommand, serverTime: status.serverTime, fetchedAt: fetchedAt, using: client) }
            } catch {
                guard let self, revision == self.environmentRevision else { return }
                self.log.record("listener_status_failed", error: error)
                self.noteAuthenticationFailure(error, client: client)
            }
        }
    }
    private func refreshAlertStatus(using client: any BackendServing) async throws {
        // A poll begun before this confirmed action cannot restore its alerts.
        listenerAlertGeneration += 1
        let revision = environmentRevision, generation = listenerAlertGeneration
        let checkedAt = currentTime()
        let status = try await client.status()
        guard revision == environmentRevision, generation == listenerAlertGeneration else { return }
        if role == .listener { observePairing(status) }
        else if role == .parent {
            if #available(iOS 26.0, *), defaults === UserDefaults.standard {
                await SilentCryAlarmService.shared.synchronize(using: client, status: status, checkedAt: checkedAt)
                guard revision == environmentRevision, generation == listenerAlertGeneration else { return }
            }
            parentStatus = status
            paired = status.paired; defaults.set(paired, forKey: pairingKey)
            notificationsCheckedAt = checkedAt
            publishWatch()
            if let relevance = status.notificationRelevance {
                await notifications.cleanUpAlerts(using: relevance, deliveredBefore: checkedAt)
            }
        }
    }
    /// With `notBefore`, a caller arriving mid-fetch gets a follow-up fetch only
    /// if the request in flight started earlier; other overlapping calls are dropped.
    func refreshTimeline(notBefore: Date? = nil) async {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--uitesting-timeline") { return }
        // The offline live-sound fixture seeds its timeline; treat it as freshly fetched.
        if ProcessInfo.processInfo.arguments.contains("--uitesting-live-sound") {
            if timeline != nil { timelineRequestedAt = currentTime() }
            return
        }
        #endif
        guard paired else { return }
        if loadingTimeline {
            if let notBefore, (timelineInFlightRequestedAt ?? .distantPast) < notBefore { timelineRefreshQueued = true }
            return
        }
        loadingTimeline = true; defer { loadingTimeline = false }
        repeat {
            timelineRefreshQueued = false
            await fetchTimelinePage()
        } while timelineRefreshQueued && paired
    }
    private func fetchTimelinePage() async {
        let revision = environmentRevision, requestedAt = currentTime()
        timelineInFlightRequestedAt = requestedAt
        do {
            let client = try await registeredClient()
            let page = try await client.timeline()
            guard revision == environmentRevision, paired else { return }
            timeline = page; timelineRequestedAt = requestedAt
            timelineClockOffset = page.serverTime.timeIntervalSince(currentTime()); timelineError = nil
        } catch {
            guard revision == environmentRevision else { return }
            timelineError = "Could not refresh timeline. \(error.localizedDescription)"
            log.record("timeline_failed", error: error)
        }
    }
    #if DEBUG
    private func seedTimelineForUITest() {
        role = .parent; safetyAccepted = true; paired = true
        let now = currentTime(), episode = UUID().uuidString
        func time(_ seconds: Double) -> Date { now.addingTimeInterval(seconds) }
        parentStatus = ParentStatus(paired: true, lastHeartbeat: now, monitoring: true, state: .quiet, configuration: configuration)
        timeline = TimelineResponse(paired: true, serverTime: now, availableSince: time(-13 * 3600), events: [
            TimelineEvent(kind: "monitoring_started", occurredAt: time(-48 * 60)),
            TimelineEvent(kind: "monitoring_stopped", occurredAt: time(-50 * 60)),
            TimelineEvent(kind: "cry_ended", occurredAt: time(-4 * 3600 + 78), endAt: time(-4 * 3600), episodeID: episode),
            TimelineEvent(kind: "alert_acknowledged", occurredAt: time(-4 * 3600 + 38), endAt: time(-4 * 3600 + 98), episodeID: episode),
            TimelineEvent(kind: "alert", occurredAt: time(-4 * 3600 + 5), endAt: time(-4 * 3600 + 35), episodeID: episode, target: "watch", count: 7, status: "sent"),
            TimelineEvent(kind: "cry_started", occurredAt: time(-4 * 3600), episodeID: episode),
            TimelineEvent(kind: "connection_restored", occurredAt: time(-5 * 3600), endAt: time(-5 * 3600 - 444)),
            TimelineEvent(kind: "monitoring_observed", occurredAt: time(-5 * 3600)),
            TimelineEvent(kind: "heartbeat_missing", occurredAt: time(-5 * 3600 - 264), endAt: time(-5 * 3600 - 444)),
            TimelineEvent(kind: "monitoring_started", occurredAt: time(-11 * 3600))
        ], truncated: false)
    }
    #endif
    @discardableResult func acknowledge(_ id: UUID) async -> Bool {
        guard role != nil, paired, !acknowledgingAlert, !resumingAlerts, extendingSnooze == nil, !stoppingAlerts, !managingDevice else { return false }
        acknowledgingAlert = true; defer { acknowledgingAlert = false }
        if let alert = parentStatus?.alerts?.first(where: { $0.eventId == id }) {
            if #available(iOS 26.0, *), defaults === UserDefaults.standard {
                if alert.isTest == true { SilentCryAlarmService.shared.cancelTestAlarms() }
                else { SilentCryAlarmService.shared.snoozeLocally(eventID: id, duration: configuration.snoozeDuration) }
            }
            if alert.isTest == true { await notifications.dismissCryingAlerts(testEventID: id) }
        }
        let revision = environmentRevision
        do {
            let client = try await registeredClient()
            guard revision == environmentRevision else { return false }
            try await client.acknowledge(id)
            guard revision == environmentRevision else { return false }
            if role == .parent { SilentCryAlarmSnooze(defaults: defaults).markHandled(id) }
            try await refreshAlertStatus(using: client)
            guard revision == environmentRevision else { return false }
            return true
        } catch {
            guard revision == environmentRevision else { return false }
            self.error = error.localizedDescription; log.record("acknowledgement_failed", error: error)
            return false
        }
    }
    /// Cycles capture through measurement, voice processing and bypassed voice
    /// processing so their levels and cry scores can be compared on the same
    /// sounds. While locked, measurement cannot switch back to voice processing,
    /// so the test alternates voice processing with bypass instead and records
    /// whether each switch worked. Monitoring and alerts continue throughout.
    func startCaptureTest() {
        guard role == .listener, monitoring, !captureTestRunning else { return }
        guard !nurserySound.playing else { captureTestStatus = "Stop the nursery sound first."; return }
        captureTestRunning = true
        captureTestTask = Task { [weak self] in await self?.runCaptureTest() }
    }
    func stopCaptureTest() { captureTestTask?.cancel() }
    private func runCaptureTest() async {
        let testID = UUID(), started = captureTestClock()
        // Bypass raised the quiet floor to about -40 dBFS on J14 (10 Nov), so
        // the test compares measurement with voice processing only. Keep the
        // screen on: a locked Listener cannot switch into voice processing.
        let order: [AudioCaptureTestMode] = [.measurement, .voiceProcessing]
        var step = 0
        // Restore rather than clear, so keep-awake (RootView) survives the test.
        let keptAwake = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
        defer { UIApplication.shared.isIdleTimerDisabled = keptAwake }
        log.soundAnalysis.captureTest(phase: "start", testID: testID, mode: nil, result: nil, failure: nil, appActive: appActive,
                                      microphoneMode: Self.microphoneModeName)
        while !Task.isCancelled, monitoring, !nurserySound.playing {
            let elapsed = started.duration(to: captureTestClock())
            guard elapsed < captureTestTiming.total else { break }
            let mode: AudioCaptureTestMode
            if appActive { mode = order[step % order.count]; step += 1 }
            else { mode = .voiceProcessing }
            let remaining = Int((captureTestTiming.total - elapsed).components.seconds)
            do {
                let result = try await audio.setCaptureTestMode(mode)
                log.soundAnalysis.captureTest(phase: "segment", testID: testID, mode: mode, result: result, failure: nil, appActive: appActive,
                                              microphoneMode: Self.microphoneModeName)
                log.record("audio_capture_test", code: (order.firstIndex(of: mode) ?? 0) + (result.failure == nil ? 0 : 10))
                captureTestStatus = (result.failure == nil ? "Testing \(Self.captureTestTitle(mode))" : "\(Self.captureTestTitle(mode)) blocked; kept \(result.voiceProcessing ? "voice processing" : "measurement")")
                    + " · \(remaining / 60):\(String(format: "%02d", remaining % 60)) left"
            } catch {
                let failure = ((error as? NurseryAudioFailure)?.underlying ?? error) as NSError
                log.soundAnalysis.captureTest(phase: "segment", testID: testID, mode: mode, result: nil,
                                              failure: "\(failure.domain):\(failure.code)", appActive: appActive)
                log.record("audio_capture_test", code: -1, error: error)
                if error is CancellationError { break }
                captureTestStatus = "\(Self.captureTestTitle(mode)) unavailable · retrying"
            }
            try? await Task.sleep(for: captureTestTiming.segment)
        }
        let completed = started.duration(to: captureTestClock()) >= captureTestTiming.total
        // Standby keeps the microphone live, so restore there too. A restore that
        // still fails is retried when the app next comes to the foreground.
        let restored = microphoneActive && !nurserySound.playing ? try? await audio.setCaptureTestMode(nil) : nil
        log.soundAnalysis.captureTest(phase: completed ? "end" : "cancelled", testID: testID, mode: nil, result: restored,
                                      failure: nil, appActive: appActive)
        captureTestStatus = completed ? "Finished. Export sound analysis to compare." : "Stopped early."
        captureTestTask = nil; captureTestRunning = false
    }
    /// The Control Center mic mode (Standard, Wide Spectrum, Voice Isolation)
    /// applies only while voice processing runs and only the person can change it.
    private static var microphoneModeName: String {
        switch AVCaptureDevice.activeMicrophoneMode {
        case .standard: "standard"
        case .wideSpectrum: "wide_spectrum"
        case .voiceIsolation: "voice_isolation"
        @unknown default: "unknown"
        }
    }
    private static func captureTestTitle(_ mode: AudioCaptureTestMode) -> String {
        switch mode {
        case .measurement: "measurement"
        case .voiceProcessing: "voice processing"
        case .bypassed: "voice processing bypassed"
        }
    }
    func startWatchTest(interval: Double) {
        guard role == .parent, paired, appActive, !managingDevice else { return }
        stopWatchTest()
        setWatchTestInterval(interval)
        watchTestError = nil
        watchTestRunning = true
        nextWatchTestAt = currentTime().addingTimeInterval(watchTestInterval)
    }
    func setWatchTestInterval(_ interval: Double) {
        guard interval.isFinite else { return }
        watchTestInterval = min(10, max(1, interval.rounded()))
        if watchTestRunning { nextWatchTestAt = currentTime().addingTimeInterval(watchTestInterval) }
    }
    func stopWatchTest() {
        watchTestRunning = false
        nextWatchTestAt = nil
        watchTestGeneration += 1
        watchTestRequestTask?.cancel()
    }
    private func scheduleWatchTestIfDue() {
        guard watchTestRunning else { return }
        guard appActive, role == .parent, paired, !managingDevice else { stopWatchTest(); return }
        guard watchTestRequestTask == nil, let due = nextWatchTestAt, currentTime() >= due else { return }
        let generation = watchTestGeneration, revision = environmentRevision
        // Start a new interval from this attempt; never replay missed timer ticks.
        nextWatchTestAt = currentTime().addingTimeInterval(watchTestInterval)
        watchTestRequestTask = Task { [weak self] in
            guard let self else { return }
            defer { self.watchTestRequestTask = nil }
            do {
                let client = try await self.registeredClient()
                guard !Task.isCancelled, self.watchTestRunning, generation == self.watchTestGeneration,
                      revision == self.environmentRevision else { return }
                try await client.sendWatchTest()
            } catch {
                guard generation == self.watchTestGeneration, revision == self.environmentRevision else { return }
                self.stopWatchTest()
                self.watchTestError = "Test stopped: \(error.localizedDescription)"
            }
        }
    }

    var canTestWatchAlert: Bool {
        role == .parent && paired && parentStatus?.watchPushRegistered == true && !sendingTestPush && !managingDevice
    }
    @discardableResult func requestParentTest(requiresWatch: Bool = false) async -> Bool {
        guard role == .parent, paired, !sendingTestPush, !managingDevice else { return false }
        sendingTestPush = true; defer { sendingTestPush = false }
        let revision = environmentRevision
        if requiresWatch {
            await refreshParent()
            guard revision == environmentRevision, role == .parent, paired else { return false }
            guard parentStatus?.watchPushRegistered == true else {
                testPushStatus = "Open Crib Service on your Watch and enable alerts, then refresh Watch registration here."
                return false
            }
        }
        testPushStatus = "Sending a real test notification…"
        do {
            let client = try await registeredClient()
            guard revision == environmentRevision else { return false }
            try await client.requestTestPush()
            guard revision == environmentRevision else { return false }
            testPushStatus = requiresWatch
                ? "Test requested. Lock this iPhone and wait for a test notification and wrist tap on your Watch. Confirm only if you feel it."
                : "Test requested. Lock this iPhone and check for a test notification on your receiving phone or Watch."
            await refreshParent()
            return revision == environmentRevision && role == .parent && paired
        } catch {
            guard revision == environmentRevision else { return false }
            testPushStatus = "Test could not be sent: \(error.localizedDescription)"; log.record("test_push_failed", error: error)
            return false
        }
    }
    func setLocalConnectionWarning(_ enabled: Bool) {
        guard enabled != localConnectionWarningEnabled else { return }
        localConnectionWarningEnabled = enabled
        defaults.set(enabled, forKey: "localConnectionWarningEnabled")
        if !enabled { setParentConnectionDeadline(nil, force: true) }
        publishWatch()
        // Enabling requires a fresh successful check before either device arms.
        if enabled, role == .parent { Task { await refreshParent() } }
    }
    func setKeepScreenAwake(_ enabled: Bool) {
        keepScreenAwake = enabled
        defaults.set(enabled, forKey: "keepScreenAwake")
    }
    func setConnectionAlerts(_ enabled: Bool) async {
        guard role == .parent, !changingConnectionAlerts else { return }
        changingConnectionAlerts = true; defer { changingConnectionAlerts = false }
        let revision = environmentRevision
        do {
            let client = try await registeredClient(); try await client.connectionAlerts(enabled)
            guard revision == environmentRevision, role == .parent else { return }
            await refreshParent()
        }
        catch { self.error = error.localizedDescription; log.record("connection_preferences_failed", error: error) }
    }
    /// The delay to offer in Settings: nil while alerts are off, or for a server
    /// that predates the setting (it alerts after 3 minutes and cannot change that).
    var adjustableConnectionAlertDelay: Double? {
        parentStatus?.connectionAlertsEnabled == true ? parentStatus?.connectionAlertDelay : nil
    }
    /// Whole minutes, 1 to 20; the Worker rejects anything else.
    static let connectionAlertDelays: [Double] = (1...20).map { Double($0 * 60) }
    /// A delay chosen while another delay save runs; that save applies it next.
    private var queuedConnectionAlertDelay: TimeInterval?
    private var savingConnectionAlertDelay = false
    func setConnectionAlertDelay(_ seconds: TimeInterval) async {
        guard role == .parent, Self.connectionAlertDelays.contains(seconds) else { return }
        // Never drop a newer choice: the running save sends it once it finishes.
        if savingConnectionAlertDelay { queuedConnectionAlertDelay = seconds; return }
        guard !changingConnectionAlerts else { return }
        changingConnectionAlerts = true; savingConnectionAlertDelay = true
        defer { changingConnectionAlerts = false; savingConnectionAlertDelay = false; queuedConnectionAlertDelay = nil }
        let revision = environmentRevision
        var next: TimeInterval? = seconds
        while let seconds = next {
            next = nil
            do {
                let client = try await registeredClient(); try await client.connectionAlertDelay(Int(seconds))
                guard revision == environmentRevision, role == .parent else { return }
                // Show the saved value at once; the refresh confirms it.
                parentStatus?.connectionAlertDelay = seconds
            }
            catch { self.error = error.localizedDescription; log.record("connection_preferences_failed", error: error); return }
            // Confirm once nothing newer waits; a choice made during the refresh is sent next.
            if queuedConnectionAlertDelay == nil { await refreshParent() }
            next = queuedConnectionAlertDelay; queuedConnectionAlertDelay = nil
        }
    }
    func removePairing(deleteDevice: Bool) async {
        guard !managingDevice else { return }
        managingDevice = true
        clearLiveSound()
        defer { managingDevice = false }
        cancelCalibration(); stop(reason: "unpair")
        environmentRevision += 1
        pendingHeartbeats.removeAll(); heartbeatTask?.cancel(); settingsTask?.cancel(); listenerStatusTask?.cancel()
        let old = credential
        let watchKeys = [watchAcknowledgementsKey, watchConfirmedKey, watchDiscardedKey, watchRegistrationKey, watchRegistrationDateKey]
        do {
            let client = try await registeredClient()
            if deleteDevice { try await client.deleteDevice() } else { try await client.unpair() }
            if #available(iOS 26.0, *), defaults === UserDefaults.standard { SilentCryAlarmService.shared.disableLocally(source: .unpaired) }
            if deleteDevice, let old {
                let replacement = try keychain.create(role: old.role)
                try keychain.save(replacement, environment: backendURL)
                credential = replacement
            }
            for key in watchKeys { defaults.removeObject(forKey: key) }
            clearLocalMonitoringReport()
            defaults.removeObject(forKey: monitoringControlPendingKey)
            defaults.removeObject(forKey: monitoringControlPendingKey + "|deadline")
            defaults.removeObject(forKey: monitoringControlPendingKey + "|error")
            defaults.removeObject(forKey: pairingKey + "|handledMonitoringCommand")
            resetMonitoringControl()
            defaults.removeObject(forKey: pairingKey + "|identity")
            paired = false; defaults.set(false, forKey: pairingKey)
            setParentConnectionDeadline(nil)
            timeline = nil; timelineError = nil
            parentStatus = nil; pairingCode = nil; caregiverInvite = nil; caregiverError = nil; needsRestart = false
            listenerPairStatus = nil; listenerPairStatusReceivedAt = nil
            settingsDirty = false; defaults.set(false, forKey: "settingsDirty")
            engine = CrySessionManager(); configuration = engine.snapshot.configuration; persist()
            calibration = SoundCalibration(); testPushStatus = nil; latestTestEventID = nil
            stopWatchTest(); watchTestError = nil
            hasPendingWatchToken = false; pendingWatchToken = nil
            if deleteDevice { role = nil; defaults.removeObject(forKey: "role"); uploadedToken = nil }
            deliveryStatus = "Pair a device to reconnect"; error = nil
            publishWatch()
        } catch { self.error = "Could not finish: \(error.localizedDescription). Monitoring is stopped. Try again."; log.record("device_removal_failed", error: error) }
    }
    func beginCalibration() async {
        guard role == .listener, !microphoneActive, !monitoring, !starting, !recoveringAudio, !calibrationActive else {
            calibrationMessage = "Stop the microphone before checking sound."; return
        }
        if nurserySound.playing { audio.stop() }
        calibration = SoundCalibration(); calibrationMessage = nil; calibrationPhase = "background"
        let revision = environmentRevision
        guard await audio.requestPermission() else {
            calibrationPhase = "idle"; calibrationMessage = "Enable Microphone in iPhone Settings to check sound."; return
        }
        guard calibrationActive, revision == environmentRevision else { return }
        do { try await audio.start() }
        catch { calibrationPhase = "idle"; audio.stop(); calibrationMessage = error.localizedDescription; log.record("calibration_failed", error: error) }
    }
    func finishCalibrationBackground() {
        guard calibrationPhase == "background" else { return }
        guard calibration.background.count >= 20 else {
            cancelCalibration(); calibrationMessage = "Too few microphone samples. Keep this screen open and try again."; return
        }
        calibrationPhase = "waiting"
    }
    func beginCalibrationSample() { if calibrationPhase == "waiting" { calibrationPhase = "sample" } }
    func finishCalibrationSample() {
        guard calibrationPhase == "sample" else { return }
        calibrationPhase = "complete"; audio.stop()
        calibrationMessage = calibration.recommendedThreshold == nil
            ? "No available threshold safely separates this sample from room noise. Reduce nearby fan or white-noise volume, or move the Listener closer to the sound source, then repeat the check."
            : "A threshold can separate this sample from background noise. This check does not prove cry detection or notification delivery."
    }
    func cancelCalibration() {
        guard calibrationActive else { return }
        calibrationPhase = "idle"; audio.stop()
    }
    func foreground() async {
        // Also runs at launch, which can be a background launch for a push.
        if appActive { log.record("foreground"); log.checkpointCoverage() }
        // The app can be active only while the iPhone is unlocked.
        if appActive, tracksInactivityRestart {
            // Without a passcode iOS reports no locks or unlocks, so every opening of Crib counts.
            deviceHasNoPasscode = !devicePasscodeSet
            let unlock = deviceHasNoPasscode ? inactivityRestart.activeWithoutPasscode(at: currentTime(), opened: true)
                : inactivityRestart.unlocked(at: currentTime(), source: .foreground)
            if let unlock {
                recordInactivityRestart([unlock])
                if inactivityRestartTestUntil != nil { stopInactivityRestartTest() }
                // A caregiver may be waiting for this iPhone to be unlocked to resume monitoring.
                if deviceHasNoPasscode, role == .listener { queueHeartbeat() }
            }
        }
        #if DEBUG
        // These offline UI fixtures supply a complete paired snapshot. Loading
        // real credentials here would replace it with the empty test defaults.
        if ProcessInfo.processInfo.arguments.contains("--uitesting-timeline") || ProcessInfo.processInfo.arguments.contains("--uitesting-live-sound") { return }
        #endif
        if credential == nil { loadCredential() }
        // Polling is foreground work. The app can leave the foreground while registration is pending.
        if role == .parent { await notifications.register(); if appActive { await refreshParent() } }
    }

    private var watchAcknowledgementsKey: String { "watchAcknowledgements|\(backendURL)|\(credential?.deviceId.uuidString ?? "none")" }
    private var watchConfirmedKey: String { "watchConfirmed|\(backendURL)|\(credential?.deviceId.uuidString ?? "none")" }
    private var watchDiscardedKey: String { "watchDiscarded|\(backendURL)|\(credential?.deviceId.uuidString ?? "none")" }
    private var watchRegistrationKey: String { "watchRegistration|\(backendURL)|\(credential?.deviceId.uuidString ?? "none")" }
    private var watchRegistrationDateKey: String { watchRegistrationKey + "|date" }

    private func watchSnapshot(message: String? = nil) -> WatchSnapshot {
        var value = WatchSnapshot()
        value.diagnosticClock = log.latestClockSample
        value.updatedAt = currentTime()
        value.parentMode = role == .parent
        value.paired = value.parentMode && paired
        value.statusAvailable = value.parentMode && parentStatus != nil
        value.lastHeartbeat = value.parentMode ? parentStatus?.lastHeartbeat : nil
        value.monitoring = value.parentMode && parentStatus?.monitoring == true
        value.monitoringDisplayState = value.parentMode ? nurseryConnection : nil
        value.monitoringObservedAt = value.parentMode ? parentMonitoringEvidence.lastObservationAt : nil
        value.connectionWarningSupported = true
        value.localConnectionWarningEnabled = localConnectionWarningEnabled
        value.connectionWarningDeadline = value.parentMode && paired ? parentConnectionDeadline : nil
        value.state = value.parentMode ? (parentHasLiveMonitoring ? remoteSound.frame?.state : parentStatus?.state) : nil
        value.alertDuration = configuration.alertDuration
        value.snoozeDuration = configuration.snoozeDuration
        value.watchPushRegistered = value.parentMode && parentStatus?.watchPushRegistered == true
        value.watchPushTokenHash = value.parentMode ? parentStatus?.watchPushTokenHash : nil
        value.alertsMutedUntil = value.parentMode ? parentStatus?.alertsMutedUntil : nil
        value.alertsMutedAt = value.parentMode ? parentStatus?.alertsMutedAt : nil
        value.notificationRelevance = value.parentMode ? parentStatus?.notificationRelevance : nil
        value.notificationsCheckedAt = value.parentMode ? notificationsCheckedAt : nil
        value.acknowledgedEventId = defaults.string(forKey: watchConfirmedKey).flatMap(UUID.init(uuidString:))
        value.discardedAcknowledgementEventId = defaults.string(forKey: watchDiscardedKey).flatMap(UUID.init(uuidString:))
        if value.parentMode, let alert = watchAlert {
            value.alert = WatchCryAlert(eventId: alert.eventId, episodeId: alert.episodeId, startedAt: alert.cryStartedAt,
                                        createdAt: alert.createdAt, duration: alert.durationSeconds, isTest: alert.isTest == true, type: alert.type,
                                        reason: alert.reason)
        }
        value.message = message
        return value
    }
    private func publishWatch() { watch.publish(watchSnapshot()) }

    private func handleWatch(_ command: WatchCommand) async -> WatchSnapshot {
        guard role == .parent else { return watchSnapshot(message: "Choose Parent Mode on your paired iPhone.") }
        switch command.kind {
        case .refresh: break
        case .resumeAlerts:
            guard let deadline = command.snoozeDeadline else { return watchSnapshot(message: "Open your iPhone to resume alerts.") }
            await refreshParent()
            let resumed = await resumeAlerts(until: deadline)
            return watchSnapshot(message: resumed ? "Alerts resumed." : "Resume not confirmed. Check the Parent iPhone; a newer snooze may be active.")
        case .extendSnooze:
            guard let deadline = command.snoozeDeadline, let duration = command.snoozeDuration else { return watchSnapshot(message: "Open your iPhone to snooze for longer.") }
            await refreshParent()
            let extended = await extendSnooze(by: duration, until: deadline)
            return watchSnapshot(message: extended ? "Snoozed for longer." : "Longer snooze not confirmed. Check the countdown.")
        case .registerToken:
            let latest = defaults.object(forKey: watchRegistrationDateKey) as? Date ?? .distantPast
            if command.issuedAt >= latest {
                pendingWatchToken = command.token
                hasPendingWatchToken = true
                defaults.set(command.issuedAt, forKey: watchRegistrationDateKey)
                defaults.set(try? JSONEncoder().encode(command), forKey: watchRegistrationKey)
            }
        case .acknowledge:
            if let id = command.eventId {
                // Preserve the last pre-upgrade confirmation too. Its queued
                // Watch copy must not apply a new local Snooze after relaunch.
                if defaults.string(forKey: watchConfirmedKey) == id.uuidString || defaults.string(forKey: watchDiscardedKey) == id.uuidString {
                    SilentCryAlarmSnooze(defaults: defaults).markHandled(id)
                }
                if #available(iOS 26.0, *), defaults === UserDefaults.standard {
                    SilentCryAlarmService.shared.receiveWatchSnooze(command, eventID: id, duration: configuration.snoozeDuration)
                }
                var queue = defaults.stringArray(forKey: watchAcknowledgementsKey) ?? []
                if !queue.contains(id.uuidString) { queue.append(id.uuidString) }
                defaults.set(queue, forKey: watchAcknowledgementsKey)
                // Keep the Watch tap time; the relay to the server may be much later.
                var tapped = defaults.dictionary(forKey: watchAcknowledgementsKey + "|actedAt") as? [String: Date] ?? [:]
                if tapped[id.uuidString] == nil { tapped[id.uuidString] = command.issuedAt }
                defaults.set(tapped.filter { queue.contains($0.key) }, forKey: watchAcknowledgementsKey + "|actedAt")
            }
        }
        let failure = await syncWatchCommands()
        await refreshParent()
        return watchSnapshot(message: failure)
    }

    @discardableResult private func syncWatchCommands() async -> String? {
        guard role == .parent, !watchSyncInFlight else { return nil }
        watchSyncInFlight = true
        defer { watchSyncInFlight = false }
        let revision = environmentRevision
        let queueKey = watchAcknowledgementsKey
        let confirmedKey = watchConfirmedKey
        let discardedKey = watchDiscardedKey
        let registrationKey = watchRegistrationKey
        do {
            let client = try await registeredClient()
            guard revision == environmentRevision else { return nil }
            if !hasPendingWatchToken, let data = defaults.data(forKey: registrationKey),
               let command = try? JSONDecoder().decode(WatchCommand.self, from: data) {
                pendingWatchToken = command.token; hasPendingWatchToken = true
            }
            if hasPendingWatchToken {
                let token = pendingWatchToken
                try await client.watchPushToken(token)
                log.record("watch_token_synced")
                guard revision == environmentRevision else { return nil }
                if pendingWatchToken == token {
                    hasPendingWatchToken = false
                    defaults.removeObject(forKey: registrationKey)
                }
            }
            let queue = defaults.stringArray(forKey: queueKey) ?? []
            for rawID in queue {
                guard let id = UUID(uuidString: rawID), revision == environmentRevision else { continue }
                let discarded: Bool
                do {
                    let tapped = (defaults.dictionary(forKey: queueKey + "|actedAt") as? [String: Date])?[rawID]
                    try await client.acknowledge(id, actedAt: tapped)
                    discarded = false
                } catch BackendError.response(404, _) {
                    // Deleted/old-pair alerts cannot be acknowledged. Resolve the
                    // Watch's durable item too, or it will enqueue this ID forever.
                    discarded = true
                }
                guard revision == environmentRevision else { return nil }
                SilentCryAlarmSnooze(defaults: defaults).markHandled(id)
                log.record(discarded ? "watch_acknowledgement_discarded" : "watch_acknowledged")
                var remaining = defaults.stringArray(forKey: queueKey) ?? []
                remaining.removeAll { $0 == rawID }
                defaults.set(remaining, forKey: queueKey)
                var tapped = defaults.dictionary(forKey: queueKey + "|actedAt") as? [String: Date] ?? [:]
                tapped.removeValue(forKey: rawID); defaults.set(tapped, forKey: queueKey + "|actedAt")
                defaults.set(rawID, forKey: discarded ? discardedKey : confirmedKey)
            }
            return nil
        } catch { log.record("watch_sync_failed", error: error); return "Watch sync pending. Check the Parent iPhone connection and backend setup." }
    }
}

/// Ends a background-time request exactly once, from completion or expiry.
@MainActor final class BackgroundTimeGrant {
    var identifier = UIBackgroundTaskIdentifier.invalid
    static func begin(_ name: String, onExpiry: @escaping @MainActor () -> Void) -> BackgroundTimeGrant {
        let grant = BackgroundTimeGrant()
        grant.identifier = UIApplication.shared.beginBackgroundTask(withName: name) { MainActor.assumeIsolated { onExpiry(); grant.end() } }
        return grant
    }
    func end() {
        guard identifier != .invalid else { return }
        UIApplication.shared.endBackgroundTask(identifier); identifier = .invalid
    }
}


extension AppModel {
    var caregiverDuty: CaregiverDuty? { parentStatus?.caregiverDuty }

    func inviteCaregiver(name: String) async {
        guard !changingCaregiverDuty else { return }
        changingCaregiverDuty = true; caregiverError = nil
        defer { changingCaregiverDuty = false }
        let revision = environmentRevision
        do {
            let client = try await registeredClient()
            let invite = try await client.inviteCaregiver(name: name)
            guard revision == environmentRevision else { return }
            caregiverInvite = invite
            await refreshParent()
        } catch {
            guard revision == environmentRevision else { return }
            caregiverError = error.localizedDescription
        }
    }

    func joinCaregiver(code: String, name: String) async {
        guard !changingCaregiverDuty else { return }
        changingCaregiverDuty = true; caregiverError = nil
        defer { changingCaregiverDuty = false }
        let revision = environmentRevision
        do {
            let client = try await registeredClient()
            try await client.joinCaregiver(code: code, name: name)
            guard revision == environmentRevision else { return }
            environmentRevision += 1
            parentRefreshTask?.cancel(); parentRefreshTask = nil
            paired = true; defaults.set(true, forKey: pairingKey)
            await refreshParent()
        } catch {
            guard revision == environmentRevision else { return }
            caregiverError = error.localizedDescription
        }
    }

    func updateCaregiverDuty(primaryId: UUID? = nil, caregiverId: UUID? = nil,
                             secondaryEnabled: Bool? = nil, escalationSeconds: Int? = nil) async {
        guard let duty = caregiverDuty, !changingCaregiverDuty else { return }
        changingCaregiverDuty = true; caregiverError = nil
        defer { changingCaregiverDuty = false }
        let revision = environmentRevision
        // Who receives alerts first is worth a record of its own on this iPhone.
        let record = { [log] (phase: String, dutyRevision: Int, error: (any Error)?) in
            log.caregiverDuty(phase: phase, revision: dutyRevision, primaryIsSelf: primaryId.map { $0 == duty.myId },
                              secondaryEnabled: secondaryEnabled, escalationSeconds: escalationSeconds, error: error)
        }
        record("requested", duty.revision, nil)
        do {
            let client = try await registeredClient()
            let confirmed = try await client.updateDuty(DutyUpdate(revision: duty.revision, primaryId: primaryId,
                caregiverId: caregiverId, secondaryEnabled: secondaryEnabled, escalationSeconds: escalationSeconds))
            guard revision == environmentRevision else { return }
            record("confirmed", confirmed.revision, nil)
            parentStatus?.caregiverDuty = confirmed
            await refreshParent()
        } catch {
            record("failed", duty.revision, error)
            guard revision == environmentRevision else { return }
            await refreshParent()
            caregiverError = error.localizedDescription
        }
    }
}
