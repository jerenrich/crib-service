import SwiftUI

/// Both roles share this hierarchy; only the source of sound and actions changes.
struct NightstandView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.scenePhase) private var scenePhase
    let role: DeviceRole
    var showDevices: () -> Void = {}
    var showActivity: () -> Void = {}
    @State private var pairing = false
    @State private var settingsPresented = false
    @State private var detailsPresented = false
    @State private var timing = false
    @State private var testConfigurationPresented = false
    @State private var detailsTestConfigurationPresented = false
    @State private var confirmStopMicrophone = false
    @State private var nightDimmed = false
    @State private var soundsPresented = false
    @State private var caregiversPresented = false
    @State private var lastInteraction = Date()
    /// Everything on the Parent screen except the sound panel, at standard text
    /// size, with room for two-line status text. An iPhone SE keeps the 84 pt panel.
    @ScaledMetric(relativeTo: .body) private var parentReservedHeight: CGFloat = 514
    @ScaledMetric(relativeTo: .body) private var parentReservedHeightTwoCaregivers: CGFloat = 590
    /// The restart notice above Start (`RestartGateNotice`), with its spacing.
    @ScaledMetric(relativeTo: .body) private var restartGateNoticeHeight: CGFloat = 104
    /// The battery notice above Start (`PowerGateNotice`), with its spacing:
    /// up to three lines of text.
    @ScaledMetric(relativeTo: .body) private var powerGateNoticeHeight: CGFloat = 96
    /// What the sound panel gives up for the longer snoozes (`LongerSnoozeButtons`).
    /// They need 88 pt with their spacing; the rest comes from the spare room in
    /// `parentReservedHeight`.
    @ScaledMetric(relativeTo: .body) private var longerSnoozeHeight: CGFloat = 64
    /// The red warnings under the Parent's header, with their spacing. Measured,
    /// because their text runs from two lines to several.
    @State private var parentWarningsHeight: CGFloat = 0
    /// Everything on the Listener screen except the status ring, at standard text
    /// size, with an 84 pt sound panel and the regular 14 pt spacing.
    @ScaledMetric(relativeTo: .body) private var listenerReservedHeight: CGFloat = 443
    @State private var listenerHeight: CGFloat = .infinity
    private var ringSize: CGFloat { listener ? listenerRingSize : hasTwoCaregivers ? 96 : 112 }
    /// A short screen, such as an iPhone SE, tightens the spacing and then shrinks
    /// the ring so the live chart keeps its room. Like the Parent's panel, this
    /// follows the screen size, not the content.
    /// The battery notice takes room from the ring, so Start stays on screen.
    /// Where even the smallest ring leaves no room for it, as on an iPhone SE,
    /// a one-line notice takes the activity summary's place instead.
    private var listenerCompactPowerNotice: Bool {
        powerGate != nil && listenerHeight < listenerReservedHeight + powerGateNoticeHeight + 140 - 7 * 4
    }
    private var listenerReserved: CGFloat {
        listenerReservedHeight + (powerGate != nil && !listenerCompactPowerNotice ? powerGateNoticeHeight : 0)
    }
    private var listenerShort: Bool { listenerHeight < listenerReserved + 200 }
    private var listenerSpacing: CGFloat { listenerShort ? 10 : 14 }
    private var listenerRingSize: CGFloat {
        guard listenerShort else { return 200 }
        return min(200, max(140, listenerHeight - listenerReserved + 7 * 4))
    }
    private var hasTwoCaregivers: Bool { model.caregiverDuty?.caregivers.count == 2 }


    private var listener: Bool { role == .listener }
    private var soundLive: Bool { listener ? model.monitoring : model.parentHasLiveMonitoring }
    private var frame: SoundLevelFrame? { model.remoteSound.frame }
    private var levels: [Double] { listener ? model.meter : frame?.levels ?? Array(repeating: -100, count: SoundLevelFrame.barCount) }
    private var notificationPositions: [CGFloat] {
        let times = listener ? model.chartNotificationTimes.map(\.timeIntervalSince1970) : (frame?.notificationTimes ?? [])
        return times.filter { (0...SoundLevelFrame.windowDuration).contains(frameTime - $0) }
            .map { CGFloat(1 - (frameTime - $0) / SoundLevelFrame.windowDuration) }
    }
    private var frameTime: TimeInterval { listener ? (model.chartSampledAt ?? model.now).timeIntervalSince1970 : frame?.sampledAt ?? model.now.timeIntervalSince1970 }
    private var threshold: Double { listener ? model.threshold : frame?.threshold ?? model.parentStatus?.listenerConfiguration?.absoluteThreshold ?? model.threshold }
    private var alertDuration: TimeInterval { listener ? model.configuration.alertDuration : frame.flatMap { soundLive ? $0.alertDuration : nil } ?? model.parentStatus?.listenerConfiguration?.alertDuration ?? model.configuration.alertDuration }
    private func elapsed(at date: Date) -> TimeInterval? {
        listener ? model.snapshot.current.map { $0.duration(at: date) } : soundLive ? model.remoteSound.episodeDuration(at: date) : nil
    }
    private var confirmedParentState: Bool { ["Monitoring", "Standby", "Stopped"].contains(model.nurseryConnection) }
    private var standby: Bool { listener ? model.standby : model.parentMonitoringDisplayState == .standby }
    /// A detection pause for other audio counts as active: it resumes by itself,
    /// so the control offers Pause (to Standby) rather than Start.
    private var monitoringActive: Bool {
        listener ? model.monitoring || model.recoveringAudio || model.listenerDetectionPaused
                 : model.parentDisplaysMonitoring || model.parentDetectionPaused
    }
    private var parentStartUnavailable: Bool { !listener && model.paired && !monitoringActive && !model.canStartMonitoringRemotely && model.pendingMonitoringCommand == nil }
    private var busy: Bool { listener ? model.starting : model.requestingMonitoring || model.pendingMonitoringCommand != nil }
    /// The restart notice shows whenever the Listener's restart is inside the
    /// gate window, monitoring or not, so Start, Pause and a pending command
    /// never move the chart. Only an unlock, or the window opening, does.
    private var parentRestartNotice: Date? {
        guard !listener, model.paired else { return nil }
        return model.restartGate(at: model.now)
    }
    /// Near the Listener's restart the Parent's Start is a hold. Only where
    /// Start itself would be offered.
    private var parentRestartGate: Date? {
        guard !monitoringActive, !busy, !parentStartUnavailable,
              model.activeAlert == nil, snoozedUntil == nil,
              ![.connectionLost, .unavailable].contains(model.parentMonitoringDisplayState) else { return nil }
        return parentRestartNotice
    }
    /// Like the restart notice, the Parent's battery notice shows whenever the
    /// Listener is short of battery, monitoring or not, so Start and Pause
    /// never move the chart. Plugging in, or a charge that will last, lifts it.
    private var parentPowerNotice: ListenerPowerReadiness? {
        guard !listener, model.paired else { return nil }
        return model.powerGate(at: model.now)
    }
    /// The battery gate, on both phones, wherever Start itself would be offered.
    private var powerGate: ListenerPowerReadiness? {
        guard model.paired, !monitoringActive, !busy, !parentStartUnavailable,
              model.activeAlert == nil, snoozedUntil == nil,
              listener || ![.connectionLost, .unavailable].contains(model.parentMonitoringDisplayState) else { return nil }
        return model.powerGate(at: model.now)
    }
    private var currentState: CryState? { listener ? model.state : soundLive ? frame?.state : nil }
    private var listenerAlertFailed: Bool {
        model.snapshot.current.map { model.snapshot.alertStatus(for: $0) == .failed } == true
    }
    private var snoozedUntil: Date? {
        guard let until = model.alertStatus?.alertsMutedUntil, until > model.now else { return nil }
        return until
    }
    /// The fraction left of the whole snooze, including any longer one chosen since.
    private func snoozeRemaining(until: Date, at date: Date) -> Double {
        let total = model.alertStatus?.alertsMutedAt.map { until.timeIntervalSince($0) } ?? model.configuration.snoozeDuration
        return max(0, until.timeIntervalSince(date)) / max(1, total)
    }
    /// No alert asks for the restart, so the Stopped hero must stay on the main screen.
    private var listenerNeedsRestart: Bool { listener && model.needsRestart && !model.monitoring }
    /// The status circle offers Resume only while a restart isn't needed: there
    /// it would read "Stopped · Resume" and resume alerts, not monitoring.
    /// Resume alerts stays in the Details sheet.
    private var circleSnoozedUntil: Date? { listenerNeedsRestart ? nil : snoozedUntil }

    // MARK: Status

    private enum Tone {
        case calm, caution, alert, inactive
        var color: Color {
            switch self {
            case .calm: Palette.lavender
            case .caution, .alert: Palette.amber
            case .inactive: Palette.muted
            }
        }
    }

    private typealias Ring = StatusRing.Fill

    /// The single answer to "is everything OK?", shown inside the ring.
    private struct Hero {
        var title: String
        var detail: String
        var tone: Tone
        var ring: Ring = .track
        var icon: String?
        /// Large elapsed readout while sustained sound approaches the alert.
        var timer: TimeInterval?
        /// Appends a live countdown to the detail line.
        var resumesAt: Date?
        /// Short status inside the Parent's ring, such as how long Standby has lasted.
        var ringTitle: String?
        var ringDetail: String?
    }

    private var hero: Hero { hero(at: model.now) }

    /// "since 07:58" from the shared timeline, "13+ hours" when the start is older
    /// than the fetched history, or nothing until a current page confirms it.
    private var standbySinceText: String? {
        guard model.standbyStartIsCurrent else { return nil }
        switch model.timelineStandbyStart {
        case .at(let serverDate):
            return "since " + serverDate.addingTimeInterval(-model.timelineClockOffset).formatted(date: .omitted, time: .shortened)
        case .before(let serverDate):
            let hours = Int(model.now.timeIntervalSince(serverDate.addingTimeInterval(-model.timelineClockOffset)) / 3600)
            return hours >= 1 ? "\(hours)+ hours" : nil
        case nil: return nil
        }
    }

    private func hero(at date: Date) -> Hero { listener ? listenerHero(at: date) : parentHero(at: date) }

    private func parentHero(at date: Date) -> Hero {
        if model.monitoringControlError != nil {
            return Hero(title: "Monitoring not confirmed", detail: "Check the nursery phone. Don't rely on alerts.",
                        tone: .caution, ring: .dashed, icon: "exclamationmark.triangle.fill")
        }
        if let alert = model.activeAlert {
            if alert.isDisconnected {
                return Hero(title: "Listener connection lost", detail: "No nursery update for 3+ minutes. Check its power and internet.",
                            tone: .alert, ring: .full, icon: "wifi.slash")
            }
            if alert.isMonitoringFailure {
                return Hero(title: "Nursery monitoring stopped", detail: "The nursery iPhone stopped listening unexpectedly. Tap Start on it.",
                            tone: .alert, ring: .full, icon: "mic.slash")
            }
            return Hero(title: "Check on baby",
                        detail: elapsed(at: date).map { "Crying-like sound for \(clock($0))" } ?? "Alert sent \(alert.createdAt.formatted(date: .omitted, time: .shortened))",
                        tone: .alert, ring: .full, icon: "bell.fill")
        }
        switch model.parentMonitoringDisplayState {
        case .unpaired:
            return Hero(title: "Not paired", detail: "Pair with the nursery iPhone to begin.", tone: .inactive, icon: "link")
        case .starting, .pausing:
            return Hero(title: model.nurseryConnection, detail: "Waiting for the nursery iPhone to confirm.", tone: .inactive, ring: .dashed, icon: "clock")
        case .connectionLost:
            let heard = model.parentStatus?.lastHeartbeat.map { "Last heard \(ago($0))." } ?? "No recent update."
            return Hero(title: "Can't reach nursery", detail: "\(heard) Don't rely on alerts.", tone: .caution, ring: .dashed, icon: "wifi.slash")
        default: break
        }
        if let until = snoozedUntil {
            let remaining = snoozeRemaining(until: until, at: date)
            let actor = (model.alertStatus?.snoozedBy).flatMap { id in
                id == model.alertStatus?.listenerId ? "Nursery iPhone" : model.caregiverDuty?.caregivers.first { $0.id == id }?.name
            }
            return Hero(title: "Alerts snoozed", detail: actor.map { "\($0) snoozed · Resumes in" } ?? "Resumes in", tone: .caution, ring: .progress(min(1, remaining)), icon: "bell.slash", resumesAt: until)
        }
        if model.parentDetectionPaused {
            return Hero(title: "Detection paused", detail: "Another sound is playing on the nursery iPhone.", tone: .caution, ring: .dashed, icon: "speaker.wave.2")
        }
        if standby {
            return Hero(title: "Standby", detail: "Microphone on · Cry alerts off", tone: .inactive, icon: "pause.circle",
                        ringTitle: "Paused", ringDetail: standbySinceText)
        }
        if model.parentMonitoringDisplayState == .stopped {
            return Hero(title: "Stopped", detail: "Monitoring is off on the nursery iPhone.", tone: .inactive, icon: "stop.circle")
        }
        // A fresh sound frame can be displayed before the next heartbeat.
        if !soundLive || !model.remoteSound.isLive(at: date) {
            let last = model.parentStatus?.lastHeartbeat
            if model.parentDisplaysMonitoring {
                return Hero(title: "Live chart paused", detail: last.map { "Monitoring confirmed \(ago($0))." } ?? "Waiting for live readings.",
                            tone: .inactive, ring: .dashed, icon: "waveform")
            }
            return Hero(title: "Monitoring unconfirmed", detail: last.map { "Last nursery update \(ago($0))." } ?? "Waiting for a confirmed Listener update.",
                        tone: .caution, ring: .dashed, icon: "questionmark.circle")
        }
        return liveHero(alertSent: false, at: date)
    }

    private func listenerHero(at date: Date) -> Hero {
        if listenerAlertFailed {
            return Hero(title: "Alert failed", detail: "Check delivery details. This alert will not retry.", tone: .caution, ring: .full, icon: "exclamationmark.triangle.fill")
        }
        if model.recoveringAudio {
            return Hero(title: "Monitoring paused", detail: model.audioStatus, tone: .caution, ring: .dashed, icon: "mic.slash")
        }
        if model.listenerDetectionPaused {
            return Hero(title: "Detection paused", detail: "Another sound is playing on this iPhone. Detection resumes when it stops.",
                        tone: .caution, ring: .dashed, icon: "speaker.wave.2")
        }
        if model.starting {
            return Hero(title: "Starting…", detail: "Turning on the microphone", tone: .inactive, ring: .dashed, icon: "mic")
        }
        if !model.paired && !model.monitoring {
            return Hero(title: "Not paired", detail: "Pair with the Parent iPhone to begin.", tone: .inactive, icon: "link")
        }
        // A snooze must not hide that monitoring stopped.
        if listenerNeedsRestart {
            return Hero(title: "Stopped", detail: "Check the microphone before relying on alerts.", tone: .caution, icon: "mic.slash")
        }
        if let until = snoozedUntil {
            let remaining = snoozeRemaining(until: until, at: date)
            return Hero(title: "Alerts snoozed", detail: "Resumes in", tone: .caution,
                        ring: .progress(min(1, remaining)), icon: "bell.slash", resumesAt: until)
        }
        if standby {
            return Hero(title: "Standby", detail: "Microphone on · Cry alerts off", tone: .inactive, icon: "pause.circle")
        }
        if !model.monitoring {
            return Hero(title: "Stopped", detail: "Ready when you are", tone: .inactive, icon: "mic.slash")
        }
        if model.paired, model.connectivity.checked, !model.connectivity.available {
            return Hero(title: "Internet unavailable", detail: "Alerts can't be delivered right now.", tone: .caution, ring: .dashed, icon: "wifi.slash")
        }
        if model.activeAlert != nil {
            return Hero(title: "Check on baby", detail: "Crying-like sound detected", tone: .alert, ring: .full, icon: "bell.fill")
        }
        return liveHero(alertSent: model.snapshot.current?.alertSentAt != nil, at: date)
    }

    private func liveHero(alertSent: Bool, at date: Date) -> Hero {
        if let elapsed = elapsed(at: date) {
            if alertSent {
                return Hero(title: "Crying-like sound", detail: "For \(clock(elapsed)) · Alert sent", tone: .alert, ring: .full, icon: "bell.fill")
            }
            return Hero(title: "Sound detected", detail: "Checking \(clock(alertDuration)) window", tone: .caution,
                        ring: .dashed, timer: elapsed)
        }
        return switch currentState {
        case .crying: Hero(title: "Crying-like sound", detail: "Sustained sound detected", tone: .alert, ring: .full, icon: "bell.fill")
        case .possibleCry: Hero(title: "Sound detected", detail: "Listening for sustained sound", tone: .caution)
        case .quiet: Hero(title: "Quiet", detail: "Listening for sustained sound", tone: .calm)
        case nil: Hero(title: "Status unavailable", detail: "Waiting for live readings.", tone: .inactive, ring: .dashed)
        }
    }

    private var liveLabel: String {
        if standby { return "Standby · Samples discarded" }
        if listener { return model.monitoring ? "Live · On this iPhone" : "Microphone inactive" }
        if soundLive { return "Live · From Listener" }
        return frame == nil ? "Waiting for live readings" : "Live chart paused · Last readings"
    }

    // MARK: Night dimming

    private var nightDimDelay: TimeInterval {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--uitesting-fast-dim") { return 2 }
        #endif
        return 60
    }

    /// With Keep screen awake on, the Parent dims after a minute untouched. Alerts and problems brighten it.
    private var parentCanDim: Bool {
        !listener && model.keepScreenAwake && (hero.tone == .calm || hero.tone == .inactive) && model.activeAlert == nil
            && !pairing && !settingsPresented && !detailsPresented && !timing && !testConfigurationPresented && !soundsPresented && !caregiversPresented
    }

    private func setNightDimmed(_ value: Bool) {
        lastInteraction = Date()
        guard nightDimmed != value else { return }
        var transaction = Transaction(); transaction.disablesAnimations = true
        withTransaction(transaction) { nightDimmed = value }
    }

    private var nightDimOverlay: some View {
        Color.clear
            .contentShape(Rectangle())
            .overlay(alignment: .bottom) {
                Text("Tap to brighten").font(.caption2).foregroundStyle(Color(white: 0.4)).padding(.bottom, 120)
            }
            .ignoresSafeArea()
            .statusBarHidden()
            .onTapGesture { setNightDimmed(false) }
            .presentationBackground(Color.black.opacity(0.82))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Screen dimmed")
            .accessibilityHint("Brightens the monitoring screen")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { setNightDimmed(false) }
            .accessibilityIdentifier("nightDimOverlay")
    }

    // MARK: Recent activity

    /// Counts from the shared timeline for the same 12-hour window as Activity.
    private var recentSummary: String? {
        guard model.paired, listener || model.timeline != nil else { return nil }
        let end = model.now.addingTimeInterval(model.timelineClockOffset), start = end.addingTimeInterval(-12 * 3600)
        var byID = Dictionary((model.timeline?.events ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        if listener { for event in model.snapshot.timelineEvents { byID[event.id] = event } }
        let events = byID.values.filter { $0.occurredAt >= start && $0.occurredAt <= end }
        let episodes = Set(events.filter { $0.category == .crying }.compactMap(\.episodeID)).count
        // A rejected upload notified nobody, so it is not counted as an alert.
        let alerts = events.filter { $0.kind == "alert" && !$0.isServerRejection }.count
        let gaps = events.filter { $0.kind == "heartbeat_missing" }.count
        func count(_ value: Int, _ noun: String) -> String { "\(value) \(noun)\(value == 1 ? "" : "s")" }
        var parts = [episodes == 0 ? "No sound episodes" : count(episodes, "sound episode")]
        if alerts > 0 { parts.append(count(alerts, "alert")) }
        if gaps > 0 { parts.append(count(gaps, "connection gap")) }
        return "Last 12 h · " + parts.joined(separator: " · ")
    }

    private var activitySummary: some View {
        let summary = recentSummary
        return Button(action: showActivity) {
            HStack(spacing: 4) {
                Text(summary ?? " ")
                Image(systemName: "chevron.right").font(.caption2)
            }
            .font(.footnote).foregroundStyle(Palette.muted)
            .lineLimit(typeSize.isAccessibilitySize ? nil : 1).minimumScaleFactor(0.8)
            .frame(maxWidth: .infinity, minHeight: 28, alignment: typeSize.isAccessibilitySize ? .leading : .center)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // Reserve the line so the layout does not move when history loads.
        .opacity(summary == nil ? 0 : 1)
        .disabled(summary == nil)
        .accessibilityLabel(summary ?? "")
        .accessibilityHint("Opens Activity")
        .accessibilityIdentifier("nightstandSummary")
    }

    // MARK: Layout

    var body: some View {
        Group {
            if !listener {
                GeometryReader { geometry in
                    let panel = parentSoundPanelHeight(available: geometry.size.height)
                    ViewThatFits(in: .vertical) {
                        compactParentContents(soundPanelHeight: panel)
                        // On a short screen the longer snoozes take the timing row's place,
                        // so Pause stays above the tab bar. Settings still has the timing.
                        if snoozedUntil != nil {
                            compactParentContents(soundPanelHeight: panel, showsTiming: false)
                            compactParentContents(soundPanelHeight: 60, showsTiming: false)
                        }
                        ScrollView { compactParentContents(soundPanelHeight: panel) }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                }
            } else if typeSize.isAccessibilitySize {
                // Large accessibility text needs its full reading height.
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        header
                        registrationWarning
                        timedHero
                        activitySummary
                        chips
                        soundPanel(chartHeight: 100)
                        NurserySoundButton { soundsPresented = true }
                        if let power = powerGate { PowerGateNotice(readiness: power, listener: true) }
                        actions
                        disclaimer
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 8)
                }
            } else {
                // Larger text can still overflow; then the screen scrolls
                // instead of pushing the header under the status bar.
                ViewThatFits(in: .vertical) {
                    listenerContents
                    ScrollView { listenerContents }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { listenerHeight = $0 }
            }
        }
        .background {
            if hero.tone == .alert {
                RadialGradient(colors: [Palette.amber.opacity(0.22), .clear], center: UnitPoint(x: 0.5, y: 0.22), startRadius: 0, endRadius: 380)
                    .ignoresSafeArea().accessibilityHidden(true)
            }
        }
        .animation(.easeInOut(duration: 0.3), value: hero.tone)
        .simultaneousGesture(DragGesture(minimumDistance: 0).onChanged { _ in lastInteraction = Date() })
        .onChange(of: model.now) { _, now in
            if parentCanDim && !nightDimmed && now.timeIntervalSince(lastInteraction) >= nightDimDelay { setNightDimmed(true) }
        }
        .onChange(of: parentCanDim) { _, canDim in if !canDim { setNightDimmed(false) } }
        // The ring's "since" time comes from the timeline; fetch it when Standby begins.
        .onChange(of: standby) { _, now in if now && !listener { Task { await model.refreshStandbyStart() } } }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            lastInteraction = Date()
            if !listener { Task { await model.refreshStandbyStart() } }
        }
        .fullScreenCover(isPresented: $nightDimmed) { nightDimOverlay }
        .task {
            // Activity is otherwise loaded only on its own tab; the Listener uses its local history.
            guard !listener else { return }
            await model.refreshStandbyStart()
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(300)) } catch { break }
                await model.refreshTimeline()
            }
        }
        .alert("Stop microphone?", isPresented: $confirmStopMicrophone) {
            Button("Stop microphone", role: .destructive) { model.stop() }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("This turns off the nursery microphone. To resume monitoring, you may need to reopen the app on this iPhone. Leave it in Standby to resume from the Parent.")
        }
        .sheet(isPresented: $testConfigurationPresented) { AlertTestView() }
        // Owned here, not by the duty row, so a status refresh that briefly drops
        // the caregiver list cannot tear the sheet down mid-change.
        .sheet(isPresented: $caregiversPresented) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Caregivers").font(.headline)
                    if model.caregiverDuty?.secondary != nil { CaregiverDutyCard() }
                    else { Text("Caregiver roles are unavailable right now. Check the connection and try again.").font(.subheadline).foregroundStyle(Palette.muted) }
                }
                .padding(20)
            }
            .presentationDetents([.medium, .large])
            .presentationBackground(Palette.background)
            .preferredColorScheme(.dark)
        }
        .sheet(isPresented: $timing) { AlertTimingView() }
        .sheet(isPresented: $pairing) { PairingView() }
        .sheet(isPresented: $settingsPresented) { SettingsView() }
        .sheet(isPresented: $soundsPresented) {
            NurserySoundsView()
                .presentationDetents(typeSize.isAccessibilitySize ? [.large] : [.height(620), .large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $detailsPresented) { detailsSheet }
    }

    /// The live chart takes the height the rest of the Parent screen leaves free.
    /// It follows the screen size rather than the content, so the chart keeps
    /// its place while the status text above it changes.
    private func parentSoundPanelHeight(available: CGFloat) -> CGFloat {
        let reserved = (hasTwoCaregivers ? parentReservedHeightTwoCaregivers : parentReservedHeight) + (parentRestartNotice != nil ? restartGateNoticeHeight : 0) + (parentPowerNotice != nil ? powerGateNoticeHeight : 0)
            + (parentHasWarnings ? parentWarningsHeight : 0) + (snoozedUntil != nil ? longerSnoozeHeight : 0)
        return min(260, max(hasTwoCaregivers ? 80 : 84, available - reserved))
    }

    private var listenerContents: some View {
        VStack(spacing: listenerSpacing) {
            header
            registrationWarning
            timedHero.padding(.top, listenerShort ? 0 : 4)
            Group {
                if listenerCompactPowerNotice, let power = powerGate { PowerGateLine(readiness: power) } else { activitySummary }
            }
            .padding(.top, -listenerSpacing + 4)
            chips
            soundPanel().frame(minHeight: 60, maxHeight: .infinity)
            NurserySoundButton { soundsPresented = true }
            if let power = powerGate, !listenerCompactPowerNotice { PowerGateNotice(readiness: power, listener: true) }
            actions
            disclaimer
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
    }

    /// Keep the Parent's essential controls near the top. On short screens and
    /// with larger text, the same content can scroll rather than being clipped.
    /// Start and Pause stay in the bottom action row in every layout, so they
    /// are always in the same place and always labeled.
    private func compactParentContents(soundPanelHeight: CGFloat, showsTiming: Bool = true) -> some View {
        VStack(spacing: 8) {
            header
            if parentHasWarnings {
                VStack(spacing: 8) {
                    wakeWarning
                    registrationWarning
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.height + 8 } action: { parentWarningsHeight = $0 }
            }
            timedHero
            if let until = snoozedUntil { LongerSnoozeButtons(until: until).padding(.vertical, 2) }
            soundPanel().frame(height: soundPanelHeight)
                .accessibilityElement(children: .contain).accessibilityIdentifier("nightstandSoundPanel")
            if hasTwoCaregivers { CaregiverDutyRow { caregiversPresented = true } }
            if showsTiming { timingSummary }
            NurserySoundButton { soundsPresented = true }
            if let restart = parentRestartNotice { RestartGateNotice(restartAt: restart, now: model.now, monitoring: monitoringActive) }
            if let power = parentPowerNotice { PowerGateNotice(readiness: power, listener: false, monitoring: monitoringActive) }
            actions
            if !hasTwoCaregivers { disclaimer }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .top)
    }

    private var parentHasWarnings: Bool {
        !model.notifications.wakeProblems.isEmpty || model.parentPhoneRegistrationWarning != nil
    }

    /// Shown when this iPhone's own settings would keep a crying alert silent.
    @ViewBuilder private var wakeWarning: some View {
        let problems = model.notifications.wakeProblems
        if !problems.isEmpty { warningBanner("Alerts may not wake you", systemImage: "bell.slash.fill", lines: problems) }
    }

    /// Shown on both iPhones while the server cannot push to the Parent iPhone.
    @ViewBuilder private var registrationWarning: some View {
        if let warning = model.parentPhoneRegistrationWarning {
            warningBanner(AppModel.parentPhoneRegistrationTitle, systemImage: "iphone.slash", lines: [warning])
        }
    }

    private func warningBanner(_ title: String, systemImage: String, lines: [String]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(title, systemImage: systemImage).font(.headline)
            ForEach(lines, id: \.self) { Text($0).font(.footnote) }
        }
        .foregroundStyle(.white)
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.red.opacity(0.85), in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .combine)
    }

    private var timingSummary: some View {
        Button { timing = true } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Alert timing").font(.subheadline.weight(.semibold))
                    Text("Window \(spokenDuration(timingPending ? model.configuration.alertDuration : alertDuration)) · Snooze \(spokenDuration(model.configuration.snoozeDuration))")
                        .font(.caption).foregroundStyle(Palette.muted)
                        .fixedSize(horizontal: false, vertical: true)
                    if timingPending {
                        Text("Waiting for nursery confirmation").font(.caption).foregroundStyle(Palette.amber)
                    }
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").foregroundStyle(Palette.lavender)
            }
            .padding(12).frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
            .background(Palette.panel, in: RoundedRectangle(cornerRadius: 16))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("editAlertTiming")
    }

    private var header: some View {
        HStack(spacing: 10) {
            Label(listener ? "Nursery iPhone" : "Parent iPhone", systemImage: listener ? "mic" : "bell")
                .font(.subheadline).foregroundStyle(Palette.muted)
            Spacer(minLength: 8)
            Button { detailsPresented = true } label: {
                Label("Details", systemImage: "info.circle").font(.subheadline)
                    .padding(.horizontal, 14).frame(minHeight: 44).background(Palette.panel, in: Capsule())
            }
            .accessibilityLabel("View details")
            .accessibilityIdentifier("nightstandDetails")
            Button { settingsPresented = true } label: {
                Image(systemName: "slider.horizontal.3").font(.body)
                    .frame(width: 44, height: 44).background(Palette.panel, in: Circle())
            }.accessibilityLabel("Settings")
        }
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
    }

    private var timedHero: some View {
        let animating = scenePhase == .active && (hero.timer != nil || hero.resumesAt != nil)
        // Redraw only the timer presentation; the chart and model keep their
        // normal cadence. Absolute dates also catch up immediately after resume.
        return SwiftUI.TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !animating)) { context in
            let value = hero(at: animating ? max(context.date, model.now) : model.now)
            if typeSize.isAccessibilitySize {
                VStack(spacing: 10) {
                    heroText(value)
                    if !listener { parentHeroControl(value) }
                    else if circleSnoozedUntil != nil || model.activeAlert != nil { listenerHeroRing(value) }
                }
            } else {
                heroRing(value)
            }
        }
    }

    @ViewBuilder private func heroRing(_ hero: Hero) -> some View {
        if !listener {
            VStack(spacing: 6) {
                heroTitle(hero).font(.system(.title2, design: .rounded).weight(.semibold))
                    .multilineTextAlignment(.center)
                heroDetail(hero).font(.footnote).foregroundStyle(Palette.muted)
                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                parentHeroControl(hero)
            }
            .frame(maxWidth: .infinity)
        } else {
            listenerHeroRing(hero)
        }
    }

    @ViewBuilder private func parentHeroControl(_ hero: Hero) -> some View {
        if let until = snoozedUntil {
            Button { Task { await model.resumeAlerts(until: until) } } label: {
                parentCircle(hero, title: model.resumingAlerts ? "Resuming…" : "Resume", detail: "alerts", icon: "play.fill")
            }
            .buttonStyle(.plain)
            .disabled(model.resumingAlerts || model.extendingSnooze != nil || model.managingDevice)
            .accessibilityLabel("Resume alerts")
            .accessibilityIdentifier("nightstandResumeAlerts")
        } else if let alert = model.activeAlert {
            Button { Task { await model.acknowledge(alert.eventId) } } label: {
                parentCircle(hero, title: model.acknowledgingAlert ? "Snoozing…" : "Snooze",
                             detail: spokenDuration(model.configuration.snoozeDuration), icon: "bell.slash")
            }
            .buttonStyle(.plain)
            .disabled(model.acknowledgingAlert || model.managingDevice)
            .accessibilityLabel("Snooze alerts for \(spokenDuration(model.configuration.snoozeDuration))")
            .accessibilityIdentifier("nightstandSnooze")
        } else {
            parentCircle(hero, title: hero.timer.map(clock) ?? hero.ringTitle ?? "", detail: hero.ringDetail ?? "", icon: hero.icon ?? "waveform")
                .accessibilityHidden(true)
        }
    }

    private func parentCircle(_ hero: Hero, title: String, detail: String, icon: String) -> some View {
        ZStack {
            StatusRing(fill: hero.ring, color: hero.tone.color, glow: hero.tone == .alert)
            VStack(spacing: 4) {
                Image(systemName: icon).font(.title3).foregroundStyle(hero.tone.color)
                if !title.isEmpty { Text(title).font(.headline).foregroundStyle(hero.tone.color) }
                if !detail.isEmpty { Text(detail).font(.caption).foregroundStyle(Palette.muted) }
            }
            // The two-caregiver ring is small; "since 9:55 PM" or larger text must shrink, not spill.
            .lineLimit(1).minimumScaleFactor(0.6)
            .multilineTextAlignment(.center)
            .padding(10)
        }
        .frame(width: ringSize, height: ringSize)
        .contentShape(Circle())
    }

    @ViewBuilder private func listenerHeroRing(_ hero: Hero) -> some View {
        if let until = circleSnoozedUntil {
            Button { Task { await model.resumeAlerts(until: until) } } label: {
                listenerAlertCircle(hero, title: model.resumingAlerts ? "Resuming…" : "Resume", icon: "play.fill")
            }
            .buttonStyle(.plain)
            .disabled(model.resumingAlerts || model.acknowledgingAlert || model.managingDevice)
            .accessibilityLabel("Resume alerts")
            .accessibilityIdentifier("nightstandResumeAlerts")
        } else if let alert = model.activeAlert {
            Button { Task { await model.acknowledge(alert.eventId) } } label: {
                listenerAlertCircle(hero, title: model.acknowledgingAlert ? "Snoozing…" : "Snooze", icon: "bell.slash")
            }
            .buttonStyle(.plain)
            .disabled(model.acknowledgingAlert || model.resumingAlerts || model.managingDevice)
            .accessibilityLabel("Snooze alerts for \(spokenDuration(model.configuration.snoozeDuration))")
            .accessibilityIdentifier("nightstandSnooze")
        } else {
            listenerStatusRing(hero)
        }
    }

    private func listenerAlertCircle(_ hero: Hero, title: String, icon: String) -> some View {
        ZStack {
            StatusRing(fill: circleSnoozedUntil == nil ? .full : hero.ring, color: Palette.amber, glow: circleSnoozedUntil == nil)
            VStack(spacing: ringSize >= 200 ? 6 : 3) {
                Image(systemName: icon).font(ringSize >= 200 ? .title2 : .title3).accessibilityHidden(true)
                heroTitle(hero).font(.subheadline.weight(.medium)).lineLimit(2).minimumScaleFactor(0.85)
                Text(title).font(.system(ringSize >= 200 ? .title : .title2, design: .rounded).weight(.semibold))
                if circleSnoozedUntil != nil {
                    heroDetail(hero).font(.footnote).foregroundStyle(Palette.muted)
                } else {
                    Text(spokenDuration(model.configuration.snoozeDuration)).font(.subheadline)
                    if ringSize >= 200 {
                        Text(model.monitoring ? "Nursery keeps listening" : model.microphoneActive ? "Detection paused" : "Microphone inactive").font(.caption).foregroundStyle(Palette.muted)
                    }
                }
            }
            .foregroundStyle(Palette.amber).multilineTextAlignment(.center)
            .frame(width: ringSize - 48)
        }
        .frame(width: ringSize, height: ringSize).contentShape(Circle())
        .frame(maxWidth: .infinity)
    }

    private func listenerStatusRing(_ hero: Hero) -> some View {
        ZStack {
            StatusRing(fill: hero.ring, color: hero.tone.color, glow: hero.tone == .alert)
            VStack(spacing: 4) {
                if let icon = hero.icon {
                    Image(systemName: icon).font(.title2).foregroundStyle(hero.tone.color).accessibilityHidden(true)
                }
                heroTitle(hero)
                    .font(.system(hero.timer == nil ? .title : .title3, design: .rounded).weight(.semibold))
                    .lineLimit(2).minimumScaleFactor(0.75)
                if let timer = hero.timer {
                    Text(clock(timer)).font(.system(size: ringSize >= 200 ? 44 : 34, weight: .medium, design: .rounded)).monospacedDigit()
                        .contentTransition(.numericText())
                }
                heroDetail(hero).font(.footnote).foregroundStyle(Palette.muted).lineLimit(2).minimumScaleFactor(0.85)
            }
            .multilineTextAlignment(.center)
            .frame(width: ringSize - 56)
        }
        .frame(width: ringSize, height: ringSize)
        .frame(maxWidth: .infinity)
    }

    private func heroText(_ hero: Hero) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            heroTitle(hero).font(.system(.title2, design: .rounded).weight(.semibold))
            if let timer = hero.timer { Text(clock(timer)).font(.title.monospacedDigit()) }
            heroDetail(hero).font(.subheadline).foregroundStyle(Palette.muted)
            if case .progress(let value) = hero.ring {
                ProgressView(value: min(1, max(0, value))).tint(hero.tone.color)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func heroTitle(_ hero: Hero) -> some View {
        Text(hero.title).foregroundStyle(hero.tone.color)
            .accessibilityIdentifier("nightstandState")
    }

    private func heroDetail(_ hero: Hero) -> Text {
        guard let until = hero.resumesAt else {
            // The ring is hidden from VoiceOver, so speak its status with the detail.
            guard let ring = hero.ringDetail else { return Text(hero.detail) }
            return Text(hero.detail).accessibilityLabel("\(hero.detail), \(hero.ringTitle ?? "") \(ring)")
        }
        return Text("\(hero.detail) ") + Text(timerInterval: model.now...max(model.now, until), countsDown: true).monospacedDigit()
    }

    // MARK: Device health

    private struct Chip {
        let id: String
        let title: String
        let value: String
        let icon: String
        var caution = false
        var accessibilityValue: String?
    }

    private var chipModels: [Chip] {
        listener ? [powerChip, parentChip, alertsChip] : [nurseryChip, watchChip, alertsChip]
    }

    private var nurseryChip: Chip {
        guard model.paired else { return Chip(id: "nursery", title: "Nursery", value: "Not paired", icon: "iphone") }
        guard let last = model.parentStatus?.lastHeartbeat, (-5...150).contains(model.now.timeIntervalSince(last)) else {
            let value = model.parentStatus?.lastHeartbeat.map { ago($0) } ?? "No update"
            return Chip(id: "nursery", title: "Nursery", value: value, icon: "iphone.slash", caution: true)
        }
        return Chip(id: "nursery", title: "Nursery", value: powerText(model.parentStatus?.batteryLevel, model.parentStatus?.powerConnected),
                    icon: powerIcon(model.parentStatus?.batteryLevel, model.parentStatus?.powerConnected), caution: model.listenerPowerReadiness.needsPower)
    }

    private var watchChip: Chip {
        guard model.paired else { return Chip(id: "watch", title: "Watch", value: "Not paired", icon: "applewatch") }
        return model.parentStatus?.watchPushRegistered == true
            ? Chip(id: "watch", title: "Watch", value: "Registered", icon: "applewatch")
            : Chip(id: "watch", title: "Watch", value: "Needs setup", icon: "applewatch.slash", caution: true)
    }

    private var powerChip: Chip {
        Chip(id: "power", title: "Power", value: powerText(model.batteryLevel, model.powerConnected),
             icon: powerIcon(model.batteryLevel, model.powerConnected), caution: powerReadiness.needsPower)
    }

    private var parentChip: Chip {
        guard model.paired else { return Chip(id: "parent", title: "Parent", value: "Not paired", icon: "iphone") }
        return switch model.nightstandDevices.first(where: { $0.id == "parent" })?.tone {
        case .active: Chip(id: "parent", title: "Parent", value: "Registered", icon: "iphone")
        case .warning: Chip(id: "parent", title: "Parent", value: "Not registered", icon: "iphone.slash", caution: true)
        default: Chip(id: "parent", title: "Parent", value: "Paired", icon: "iphone")
        }
    }

    private var alertsChip: Chip {
        Chip(id: "alerts", title: "Alerts", value: "\(spokenDuration(timingPending ? model.configuration.alertDuration : alertDuration)) window",
             icon: "bell", caution: timingPending,
             accessibilityValue: timingPending ? "Requested \(spokenDuration(model.configuration.alertDuration)) · Waiting for nursery confirmation" : nil)
    }

    private var timingPending: Bool { !listener && model.configuration.alertDuration != alertDuration }

    private var chips: some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
        return layout {
            ForEach(chipModels, id: \.id) { chip in
                Button { if chip.id == "alerts" { timing = true } else { showDevices() } } label: { chipLabel(chip) }
                    .buttonStyle(.plain)
                    .accessibilityLabel(chip.title)
                    .accessibilityValue(chip.accessibilityValue ?? chip.value)
                    .accessibilityHint(chip.id == "alerts" ? "Change alert timing" : "Show devices")
                    .accessibilityIdentifier(chip.id == "alerts" ? "editAlertTiming" : "nightstandChip_\(chip.id)")
            }
        }
    }

    private func chipLabel(_ chip: Chip) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: chip.icon).font(.caption)
                .foregroundStyle(chip.caution ? Palette.amber : Palette.mint)
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 1) {
                Text(chip.title).font(.caption.weight(.semibold))
                Text(chip.value).font(.caption).foregroundStyle(chip.caution ? Palette.amber : Palette.muted)
            }
            .lineLimit(typeSize.isAccessibilitySize ? nil : 1).minimumScaleFactor(0.8)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10).padding(.vertical, 9)
        .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
        .background(Palette.panel, in: RoundedRectangle(cornerRadius: 14))
        .contentShape(Rectangle())
    }

    // MARK: Sound

    private var currentLevel: Double { listener ? model.currentDBFS : levels.last ?? -100 }
    /// Nil when the Listener sends no cry scores (an older build): no cry lane.
    /// Before the first frame the Parent keeps an empty lane, so the bars don't
    /// shrink when it arrives.
    private var cryScores: [Double?]? {
        if listener { return model.cryTrack.scores }
        guard let frame else { return CryScoreTrack().scores }
        return frame.cryScores
    }
    private var currentCryScore: Double? { cryScores?.last ?? nil }

    /// A fixed `chartHeight` sizes the panel to its content (large text);
    /// otherwise the chart fills whatever height the panel is given. A short
    /// panel keeps the single compact header so the chart itself keeps its height.
    private func soundPanel(chartHeight: CGFloat? = nil) -> some View {
        Group {
            if let chartHeight {
                soundPanelContents(compact: false) { chart(height: chartHeight) }
                    .padding(12)
            } else {
                GeometryReader { panel in
                    soundPanelContents(compact: panel.size.height < 150) {
                        GeometryReader { geometry in chart(height: max(8, geometry.size.height)) }
                    }
                    .padding(12)
                    .frame(width: panel.size.width, height: panel.size.height)
                }
            }
        }
        .background(Palette.panel, in: RoundedRectangle(cornerRadius: 20))
    }

    private func soundPanelContents(compact: Bool, @ViewBuilder chart: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            let alertLegend = HStack(spacing: 6) {
                Path { path in
                    path.move(to: CGPoint(x: 0, y: 1))
                    path.addLine(to: CGPoint(x: 14, y: 1))
                }
                .stroke(Palette.amber.opacity(0.8), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                .frame(width: 14, height: 2)
                Text("Alert level").font(.caption).foregroundStyle(Palette.amber).fixedSize()
            }.accessibilityHidden(true)
            let cryLegend = HStack(spacing: 5) {
                RoundedRectangle(cornerRadius: 2).fill(Palette.rose).frame(width: 8, height: 8)
                Text("Cry score").font(.caption).foregroundStyle(Palette.rose).fixedSize()
            }
            let legend = HStack(spacing: 12) {
                alertLegend
                if cryScores != nil { cryLegend }
            }.accessibilityHidden(true)
            if typeSize.isAccessibilitySize {
                liveStatus(compact: false)
                levelReadout(compact: false)
            } else if compact {
                let header = HStack(alignment: .firstTextBaseline, spacing: 8) {
                    liveStatus(compact: true)
                    Spacer(minLength: 4)
                    alertLegend
                    levelReadout(compact: true)
                }
                if cryScores == nil {
                    header
                } else {
                    // With the cry readout, a narrow phone has no room left for the legend.
                    ViewThatFits(in: .horizontal) {
                        header
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            liveStatus(compact: true)
                            Spacer(minLength: 4)
                            levelReadout(compact: true)
                        }
                    }
                }
            } else {
                HStack(alignment: .center) {
                    liveStatus(compact: false)
                    Spacer(minLength: 8)
                    levelReadout(compact: false)
                }
            }
            chart()
            if typeSize.isAccessibilitySize {
                // Accessibility text on a narrow phone stacks the two entries.
                ViewThatFits(in: .horizontal) {
                    legend
                    VStack(alignment: .leading, spacing: 6) {
                        alertLegend
                        if cryScores != nil { cryLegend }
                    }.accessibilityHidden(true)
                }
            } else if !compact {
                // Larger text keeps the legend whole rather than truncating the times.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        Text("30 s ago").fixedSize()
                        Spacer(minLength: 8)
                        legend
                        Spacer(minLength: 8)
                        Text(soundLive ? "Now" : "Last reading").fixedSize()
                    }
                    legend
                }
                .font(.caption2).foregroundStyle(Palette.muted).lineLimit(1)
                .accessibilityHidden(true)
            }
        }
    }

    private func chart(height: CGFloat) -> some View {
        SoundLevelChart(levels: levels, trigger: threshold, currentLevel: currentLevel,
            monitoring: soundLive, height: height, color: Palette.lavender,
            notificationPositions: notificationPositions, cryScores: cryScores)
    }

    /// The newest reading as a number. VoiceOver reads it from the chart's value instead.
    private func levelReadout(compact: Bool) -> some View {
        let loud = soundLive && currentLevel >= threshold
        let crying = soundLive && (currentCryScore.map { $0 >= CryConfidenceDetector.threshold } ?? false)
        let number = Font.system(compact ? .subheadline : .title3, design: .rounded).weight(.semibold)
        let level = HStack(alignment: .firstTextBaseline, spacing: 3) {
            Text(soundLive ? "\u{2212}\(Int(abs(currentLevel.rounded())))" : "\u{2014}")
                .font(number).monospacedDigit()
                .foregroundStyle(loud ? Palette.amber : soundLive ? Palette.lavender : Palette.muted)
                .contentTransition(.numericText())
            Text("dB").font(.caption).foregroundStyle(Palette.muted)
        }.fixedSize()
        let cry = HStack(alignment: .firstTextBaseline, spacing: 3) {
            Text(soundLive ? currentCryScore.map { "\(Int(($0 * 100).rounded()))%" } ?? "\u{2014}" : "\u{2014}")
                .font(number).monospacedDigit()
                .foregroundStyle(crying ? Palette.amber : soundLive ? Palette.rose : Palette.muted)
                .contentTransition(.numericText())
            Text("cry").font(.caption).foregroundStyle(Palette.muted)
        }.fixedSize()
        let row = HStack(alignment: .firstTextBaseline, spacing: compact ? 8 : 10) {
            level
            if cryScores != nil { cry }
        }
        return Group {
            if compact || cryScores == nil || !typeSize.isAccessibilitySize {
                row.fixedSize()
            } else {
                // Accessibility text on a narrow phone stacks the two readouts.
                ViewThatFits(in: .horizontal) {
                    row.fixedSize()
                    VStack(alignment: .leading, spacing: 2) { level; cry }
                }
            }
        }
        .accessibilityHidden(true)
    }

    // MARK: Actions

    private enum ActionStyle { case primary, alert, secondary }

    private func actionLabel(_ title: String, icon: String, style: ActionStyle, compact: Bool = false) -> some View {
        Group {
            if compact {
                Image(systemName: icon).font(.headline).frame(width: 60)
            } else {
                Label(title, systemImage: icon).font(.headline)
                    .lineLimit(typeSize.isAccessibilitySize ? nil : 1).minimumScaleFactor(0.8)
                    .frame(maxWidth: .infinity)
            }
        }
        .frame(minHeight: 54)
        .foregroundStyle(style == .secondary ? Palette.lavender : Palette.background)
        .background(style == .primary ? Palette.mint : style == .alert ? Palette.amber : Palette.panel, in: RoundedRectangle(cornerRadius: 18))
    }

    /// The contextual primary action, paired with the monitoring control when it still applies.
    private var actions: some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(spacing: 10))
        return layout {
            if !model.paired {
                Button { pairing = true } label: { actionLabel(listener ? "Pair with Parent" : "Pair iPhones", icon: "link", style: .primary) }
                    .disabled(model.managingDevice)
            } else if (model.activeAlert != nil || snoozedUntil != nil) && (!listener || monitoringActive || busy) {
                // The status circle owns Snooze/Resume. Keep Pause available here.
                secondaryMonitoringControl
            } else if !listener, [.connectionLost, .unavailable].contains(model.parentMonitoringDisplayState) {
                Button { Task { await model.retryConnection() } } label: {
                    actionLabel(model.retryingConnection ? "Checking…" : "Retry connection", icon: "arrow.clockwise", style: .primary)
                }
                .disabled(model.retryingConnection)
                .accessibilityIdentifier("nightstandRetryConnection")
                secondaryMonitoringControl
            } else if parentStartUnavailable {
                NurseryMonitoringInstruction()
                secondaryMonitoringControl
            } else if parentRestartGate != nil || powerGate != nil {
                HoldToConfirmButton(title: PowerGate.holdTitle(restartAt: parentRestartGate, now: model.now),
                                    tint: parentRestartGate != nil ? RestartGate.red : Palette.amber,
                                    accessibilityID: "nightstandMonitoringControl") {
                    if listener { Task { await model.start(ignoringPowerGate: true) } }
                    else { Task { await model.requestMonitoring(true, ignoringRestartGate: true, ignoringPowerGate: true) } }
                }
                .disabled(model.managingDevice)
                if listener && (standby || model.recoveringAudio) { stopMicrophoneButton }
            } else if !monitoringActive && !busy {
                Button(action: toggleMonitoring) { actionLabel(controlTitle, icon: "play.fill", style: .primary) }
                    .disabled(model.managingDevice)
                    .accessibilityIdentifier("nightstandMonitoringControl")
                if listener && (standby || model.recoveringAudio) { stopMicrophoneButton }
            } else {
                Button { testConfigurationPresented = true } label: {
                    actionLabel(model.sendingTestPush ? "Sending…" : "Test alert", icon: "testtube.2", style: .secondary)
                }
                .disabled(model.sendingTestPush || model.managingDevice)
                .accessibilityLabel(listener ? "Send test push" : "Test alert")
                .accessibilityIdentifier("nightstandTestAlert")
                Button(action: toggleMonitoring) {
                    actionLabel(monitoringActive && !busy ? "Pause" : controlTitle, icon: monitoringActive ? "pause.fill" : "play.fill", style: .secondary)
                }
                .disabled(busy || model.managingDevice)
                .accessibilityLabel(controlTitle)
                .accessibilityIdentifier("nightstandMonitoringControl")
            }
        }
        .frame(minHeight: 56)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("nightstandActions")
    }

    private var stopMicrophoneButton: some View {
        Button { confirmStopMicrophone = true } label: {
            actionLabel("Stop microphone", icon: "mic.slash", style: .secondary, compact: !typeSize.isAccessibilitySize)
        }
        .disabled(model.starting || model.managingDevice)
        .accessibilityLabel("Stop microphone")
        .accessibilityIdentifier("nightstandStopMicrophone")
    }

    /// Pausing must stay available beside other actions, including in unknown states, to cancel repeating alerts.
    @ViewBuilder private var secondaryMonitoringControl: some View {
        let compact = listener && !typeSize.isAccessibilitySize
        if parentStartUnavailable && !confirmedParentState && model.pendingMonitoringCommand == nil {
            Button { Task { await model.requestMonitoring(false) } } label: {
                actionLabel("Pause (unconfirmed)", icon: "pause.fill", style: .secondary, compact: compact)
            }
            .disabled(model.requestingMonitoring || model.managingDevice)
            .accessibilityLabel("Pause monitoring; current status unconfirmed")
            .accessibilityIdentifier("nightstandPauseUnconfirmed")
        } else if !parentStartUnavailable && (monitoringActive || busy) {
            Button(action: toggleMonitoring) {
                actionLabel(controlTitle, icon: monitoringActive ? "pause.fill" : "play.fill", style: .secondary, compact: compact)
            }
            .disabled(busy || model.managingDevice)
            .accessibilityLabel(controlTitle)
            .accessibilityIdentifier("nightstandMonitoringControl")
        }
    }

    private var disclaimer: some View {
        Text("Sound detection only · Adult supervision required")
            .font(.caption2).foregroundStyle(Palette.muted)
            .multilineTextAlignment(.center)
            .modifier(NightstandStatusLines(lines: 1))
            .frame(maxWidth: .infinity)
    }

    // MARK: Formatting

    private func clock(_ seconds: TimeInterval) -> String {
        let value = max(0, Int(seconds))
        return "\(value / 60):" + String(format: "%02d", value % 60)
    }

    private func ago(_ date: Date) -> String {
        let minutes = max(0, Int(model.now.timeIntervalSince(date) / 60))
        if minutes < 1 { return "just now" }
        if minutes < 90 { return "\(minutes) min ago" }
        return "\(minutes / 60) hr ago"
    }

    private func powerText(_ battery: Double?, _ connected: Bool?) -> String {
        if connected == true { return "Plugged in" }
        guard let battery, battery.isFinite, (0...1).contains(battery) else { return "Unknown" }
        return "\(Int((battery * 100).rounded()))% battery"
    }

    private func powerIcon(_ battery: Double?, _ connected: Bool?) -> String {
        if connected == true { return "powerplug" }
        guard let battery, battery.isFinite else { return "battery.0percent" }
        return battery < 0.25 ? "battery.25percent" : battery < 0.5 ? "battery.50percent" : battery < 0.75 ? "battery.75percent" : "battery.100percent"
    }

    private var detailsSheet: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(hero.title).font(.title2)
                        heroDetail(hero).font(.subheadline).foregroundStyle(Palette.muted)
                    }
                    if let alert = model.activeAlert { alertPanel(alert) }
                    if let until = snoozedUntil { snoozePanel(until: until) }
                    if needsConnectionRecovery { connectionRecovery }
                    if !listener, let error = model.monitoringControlError {
                        VStack(alignment: .leading, spacing: 8) {
                            Label("Monitoring not confirmed", systemImage: "exclamationmark.triangle.fill").font(.headline)
                            Text(error).font(.subheadline)
                        }.foregroundStyle(Palette.amber)
                    }
                    if listener {
                        Text(model.audioStatus).font(.subheadline)
                        if model.needsRestart && !model.monitoring {
                            Label("Monitoring needs to be restarted", systemImage: "exclamationmark.triangle")
                                .foregroundStyle(Palette.amber)
                        }
                        if model.paired && model.connectivity.checked && !model.connectivity.available {
                            Label("Internet unavailable · Alerts cannot currently be delivered", systemImage: "wifi.slash")
                                .foregroundStyle(Palette.amber)
                        }
                        if let episode = model.snapshot.current {
                            Text(ListenerView.alertMessage(for: episode, snapshot: model.snapshot, now: model.now))
                                .font(.subheadline).foregroundStyle(Palette.amber)
                        }
                    }
                    if !listener, let until = model.parentStatus?.alertsMutedUntil, until > model.now {
                        Label("Alerts snoozed until \(until.formatted(date: .omitted, time: .shortened))", systemImage: "bell.slash")
                            .font(.subheadline).foregroundStyle(Palette.amber)
                    }
                    if let message = model.monitoringControlMessage { Text(message).font(.subheadline) }
                    Button("Test alert") { detailsTestConfigurationPresented = true }
                        .sheet(isPresented: $detailsTestConfigurationPresented) { AlertTestView() }
                        .frame(minHeight: 44)
                        .disabled(!model.paired || model.sendingTestPush || model.managingDevice)
                        .accessibilityLabel(listener ? "Send test push" : "Test alert")
                    if let status = model.testPushStatus { Text(status).font(.subheadline) }
                    if powerReadiness.needsPower {
                        Label(powerReadiness.title, systemImage: "battery.25percent").foregroundStyle(Palette.amber)
                        Text(powerReadiness.detail).font(.subheadline)
                    }
                    if timingPending {
                        Text("Requested \(spokenDuration(model.configuration.alertDuration)) · Waiting for nursery confirmation")
                            .font(.footnote).foregroundStyle(Palette.amber)
                    }
                    deviceSummary
                    monitoringDetails
                    NightstandDevicesPanel()
                }.padding(20)
            }
            .background(Palette.background)
            .navigationTitle("Monitoring details")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { detailsPresented = false } } }
        }
        .foregroundStyle(.white).tint(Palette.lavender).preferredColorScheme(.dark)
    }

    private func snoozePanel(until: Date) -> some View {
        Panel {
            Label("Alerts snoozed", systemImage: "bell.slash").font(.headline)
            HStack {
                Text("Resume in")
                Text(timerInterval: model.now...until, countsDown: true).monospacedDigit()
            }.font(.subheadline)
            Button(model.resumingAlerts ? "Resuming…" : "Resume alerts") { Task { await model.resumeAlerts() } }
                .frame(minHeight: 44).disabled(model.resumingAlerts || model.managingDevice)
                .accessibilityIdentifier("resumeAlerts")
        }.foregroundStyle(Palette.amber)
    }

    private var connectionRecovery: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(model.monitoringControlError != nil ? "Monitoring not confirmed" : model.parentDisplaysMonitoring ? "Live chart paused" : model.nurseryConnection == "Stopped" ? "Nursery monitoring is stopped" : "Monitoring cannot be confirmed",
                  systemImage: "exclamationmark.triangle.fill").font(.headline).accessibilityIdentifier("connectionRecoveryHeading")
            Text(model.monitoringControlError ?? (model.parentDisplaysMonitoring
                ? "The nursery microphone was recently confirmed active, but live sound readings have paused. Retry to reconnect the chart."
                : "Check internet on both phones. Reopen Crib Service on the nursery iPhone and check its microphone status. Then retry here."))
                .font(.subheadline)
            Button(model.retryingConnection ? "Checking…" : "Retry connection") { Task { await model.retryConnection() } }
                .frame(minHeight: 44).disabled(model.retryingConnection)
                .accessibilityIdentifier("retryConnection")
            if let message = model.connectionRetryMessage { Text(message).font(.footnote) }
        }.foregroundStyle(Palette.amber)
    }

    private var needsConnectionRecovery: Bool {
        !listener && model.paired && !standby && (!soundLive || model.monitoringControlError != nil) && model.pendingMonitoringCommand == nil
    }

    private var deviceSummary: some View {
        NavigationLink { NightstandDevicesView() } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "iphone")
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.paired ? "iPhones paired" : "iPhones not paired").font(.subheadline)
                    if !listener {
                        Text(model.parentStatus?.watchPushRegistered == true ? "Watch alerts registered" : "Watch alerts need setup")
                            .font(.caption).foregroundStyle(model.parentStatus?.watchPushRegistered == true ? Palette.muted : Palette.amber)
                    }
                }
                Spacer()
                Image(systemName: "chevron.right").font(.caption)
            }.frame(minHeight: 44).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityIdentifier("deviceSummary")
    }

    private func liveStatus(compact: Bool) -> some View {
        HStack(spacing: compact ? 6 : 7) {
            LiveDot(live: soundLive).accessibilityHidden(true)
            Text(liveLabel).font(compact ? .caption : .footnote.weight(.semibold)).foregroundStyle(soundLive ? Palette.lavender : Palette.muted)
                .modifier(NightstandStatusLines(lines: 1))
        }.accessibilityIdentifier("nightstandSoundStatus")
    }

    private var controlTitle: String {
        if listener && model.starting { return "Starting…" }
        if let command = model.pendingMonitoringCommand, !listener { return command.enabled ? "Starting…" : "Pausing…" }
        return monitoringActive ? "Pause Monitoring" : "Start Monitoring"
    }

    private func toggleMonitoring() {
        if listener {
            if monitoringActive { model.pauseMonitoring() } else { Task { await model.start() } }
        } else { Task { await model.requestMonitoring(!monitoringActive) } }
    }

    private var powerReadiness: ListenerPowerReadiness {
        listener ? ListenerPowerReadiness(batteryLevel: model.batteryLevel, powerConnected: model.powerConnected, fresh: true, now: model.now) : model.listenerPowerReadiness
    }

    private var monitoringDetails: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(model.settingsSyncStatus)
            Text(model.deliveryStatus)
            if standby {
                Text("The microphone stays active so monitoring can resume remotely. Samples are discarded. Battery use and the microphone privacy indicator continue.")
            }
            if listener {
                if !model.snapshot.pending.isEmpty { Text("\(model.snapshot.pending.count) pending alert(s)").foregroundStyle(Palette.amber) }
                if let failure = model.snapshot.unresolvedFailure {
                    Text("Last alert delivery failed \(failure.failedAt.formatted(date: .abbreviated, time: .shortened)).").foregroundStyle(Palette.amber)
                }
                Text("You may lock the screen while monitoring or in Standby. Pause Monitoring on either iPhone keeps the microphone active and discards samples for remote resume. Stop microphone on this iPhone releases the microphone after confirmation.")
                Text("Test alerts simulate the alert threshold without using the microphone. Check the receiving device to confirm delivery.")
            } else {
                Text(model.notifications.status)
                Text(soundLive ? "The chart shows the same readings as the Listener, with a short network delay." : frame == nil ? "Both iPhones need internet access. Start monitoring on the Listener to see sound levels." : "The chart shows the last received readings. Live sound updates are paused.")
                Text("Start once with the nursery app open. Pause keeps its microphone active in Standby for remote resume and cancels repeating crying alerts. If capture is lost or the app is closed, reopen it on that phone. Always wait for monitoring confirmation.")
            }
        }.font(.footnote).foregroundStyle(Palette.muted).fixedSize(horizontal: false, vertical: true)
    }

    private func alertPanel(_ alert: RemoteAlert) -> some View {
        Panel {
            Label(alert.isDisconnected ? "Listener connection lost" : alert.isDetectionPause ? DetectionPauseCopy.title : alert.isMonitoringFailure ? "Nursery monitoring stopped" : "Check on baby", systemImage: "bell.badge")
                .font(.title2.weight(.semibold)).foregroundStyle(Palette.amber)
            Text(alert.isDisconnected ? ConnectionLossCopy.body(silentFor: alert.durationSeconds) : alert.isDetectionPause ? DetectionPauseCopy.body : alert.isMonitoringFailure ? "The nursery iPhone stopped listening unexpectedly. Tap Start on it. Crying is not being detected." : "Crying-like sound was detected. Check on baby.")
                .font(.subheadline)
            Text("Sent \(alert.createdAt.formatted(date: .omitted, time: .shortened)) · Delivery: \(alert.status)")
                .font(.caption).foregroundStyle(Palette.muted)
            Text("Snoozing pauses crying and Listener connection-loss alerts for your chosen duration. Monitoring stays on.")
                .font(.footnote).foregroundStyle(Palette.muted)
            PrimaryButton(title: model.acknowledgingAlert ? "Confirming…" : "Snooze alerts for \(spokenDuration(model.configuration.snoozeDuration))") {
                Task { await model.acknowledge(alert.eventId) }
            }.disabled(model.acknowledgingAlert).accessibilityIdentifier("activeAlertAction")
        }
    }
}

/// A dot that sends out a slow ripple while readings are live.
private struct LiveDot: View {
    let live: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Circle().fill(live ? Palette.lavender : Palette.muted)
            .frame(width: 8, height: 8)
            .background {
                if live && !reduceMotion {
                    Circle().stroke(Palette.lavender, lineWidth: 1.5)
                        .phaseAnimator([false, true]) { ripple, expanded in
                            ripple.scaleEffect(expanded ? 2.6 : 1).opacity(expanded ? 0 : 0.8)
                        } animation: { expanded in
                            expanded ? .easeOut(duration: 1.6) : nil
                        }
                }
            }
    }
}

/// Keep regular-size status slots stable; never truncate accessibility text.
private struct NightstandStatusLines: ViewModifier {
    @Environment(\.dynamicTypeSize) private var typeSize
    var lines = 2

    @ViewBuilder func body(content: Content) -> some View {
        if typeSize.isAccessibilitySize {
            content.fixedSize(horizontal: false, vertical: true)
        } else {
            content.lineLimit(lines, reservesSpace: true)
        }
    }
}

/// Longer snoozes, offered once the first short one has stopped the alerts. Solid,
/// like the app's other main buttons, so they read as buttons half-asleep.
private struct LongerSnoozeButtons: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dynamicTypeSize) private var typeSize
    let until: Date

    var body: some View {
        VStack(spacing: 8) {
            Text("Need longer? Snooze from now for").font(.footnote).foregroundStyle(Palette.muted)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: typeSize.isAccessibilitySize ? 2 : 4), spacing: 8) {
                ForEach(MonitoringConfiguration.snoozeExtensions, id: \.self) { duration in
                    Button { Task { await model.extendSnooze(by: duration, until: until) } } label: {
                        Text(spokenDuration(duration)).opacity(model.extendingSnooze == duration ? 0 : 1)
                            .overlay { if model.extendingSnooze == duration { ProgressView().tint(Palette.background) } }
                    }
                    .buttonStyle(LongerSnoozeButtonStyle())
                    .accessibilityLabel("Snooze for \(spokenDuration(duration)) from now")
                    .accessibilityIdentifier("longerSnooze\(Int(duration / 60))")
                }
            }
            .disabled(model.extendingSnooze != nil || model.resumingAlerts || model.managingDevice)
        }
        .accessibilityElement(children: .contain)
    }
}

private struct LongerSnoozeButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline).lineLimit(1).minimumScaleFactor(0.7)
            .foregroundStyle(Palette.background)
            .padding(.horizontal, 6)
            .frame(maxWidth: .infinity, minHeight: 50)
            .background(Palette.amber, in: RoundedRectangle(cornerRadius: 16))
            .opacity(enabled ? 1 : 0.5)
            .brightness(configuration.isPressed ? -0.15 : 0)
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .contentShape(RoundedRectangle(cornerRadius: 16))
    }
}

/// Fills as sustained sound approaches the alert, or drains as a snooze ends.
private struct StatusRing: View {
    enum Fill: Equatable { case track, progress(Double), full, dashed }
    let fill: Fill
    let color: Color
    let glow: Bool
    private let lineWidth: CGFloat = 10

    private var fraction: Double {
        switch fill {
        case .progress(let value): min(1, max(0.001, value))
        case .full: 1
        case .track, .dashed: 0
        }
    }

    var body: some View {
        ZStack {
            Circle()
                .stroke(color.opacity(fill == .dashed ? 0.55 : 0.15),
                        style: StrokeStyle(lineWidth: lineWidth, dash: fill == .dashed ? [3, 9] : []))
            Circle()
                .trim(from: 0, to: fraction)
                .stroke(color, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .shadow(color: glow ? color.opacity(0.55) : .clear, radius: 14)
                .opacity(fraction > 0 ? 1 : 0)
        }
        .padding(lineWidth / 2)
        .accessibilityHidden(true)
    }
}

struct CaregiverDutyCard: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        if let duty = model.caregiverDuty, let primary = duty.primary, let secondary = duty.secondary {
            VStack(spacing: 0) {
                HStack {
                    Text(primary.name + (primary.id == duty.myId ? " · You" : "")).font(.subheadline.weight(.semibold))
                    Spacer()
                    Text("Primary").font(.caption).foregroundStyle(Palette.mint)
                }.frame(minHeight: 34)
                Button {
                    Task { await model.updateCaregiverDuty(primaryId: secondary.id) }
                } label: {
                    Label("Swap roles", systemImage: "arrow.up.arrow.down")
                        .font(.subheadline.weight(.medium)).frame(maxWidth: .infinity, minHeight: 44)
                        .background(Palette.background.opacity(0.5), in: RoundedRectangle(cornerRadius: 12))
                }.buttonStyle(.plain).tint(Palette.lavender).accessibilityIdentifier("swapCaregiverRoles")
                Toggle(isOn: Binding(get: { secondary.secondaryEnabled }, set: { enabled in
                    Task { await model.updateCaregiverDuty(caregiverId: secondary.id, secondaryEnabled: enabled) }
                })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(secondary.name + (secondary.id == duty.myId ? " · You" : "")).font(.subheadline.weight(.semibold))
                        Text(secondary.secondaryEnabled ? "Secondary · After \(spokenDuration(Double(duty.escalationSeconds)))" : "Off duty · Secondary alerts off")
                            .font(.caption).foregroundStyle(Palette.muted)
                    }
                }.tint(Palette.mint).frame(minHeight: 44)
                    .accessibilityIdentifier("secondaryCaregiverEnabled")
                if let error = model.caregiverError { Text(error).font(.caption).foregroundStyle(Palette.amber) }
            }
            .padding(10).background(Palette.panel, in: RoundedRectangle(cornerRadius: 18))
            .disabled(model.changingCaregiverDuty || model.managingDevice)
        }
    }
}

/// One-line duty summary for the Parent's main screen, so the monitoring
/// control keeps its row. Swap stays one tap; the rest opens the full card.
struct CaregiverDutyRow: View {
    @Environment(AppModel.self) private var model
    /// Opens the full card; the Monitor owns that sheet.
    var showDetails: () -> Void
    var body: some View {
        if let duty = model.caregiverDuty, let primary = duty.primary, let secondary = duty.secondary {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Button(action: showDetails) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text("\(Text(primary.id == duty.myId ? "You" : primary.name).fontWeight(.semibold)) \(primary.id == duty.myId ? "are" : "is") on duty")
                                .font(.subheadline)
                            Text(secondaryLine(secondary, me: secondary.id == duty.myId, after: duty.escalationSeconds))
                                .font(.caption).foregroundStyle(Palette.muted)
                        }
                        .lineLimit(1).minimumScaleFactor(0.8)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Shows caregiver roles")
                    .accessibilityIdentifier("caregiverDutySummary")
                    Button {
                        Task { await model.updateCaregiverDuty(primaryId: secondary.id) }
                    } label: {
                        Label(model.changingCaregiverDuty ? "Swapping…" : "Swap", systemImage: "arrow.up.arrow.down")
                            .font(.subheadline.weight(.medium)).padding(.horizontal, 12).frame(minHeight: 44)
                            .background(Palette.background.opacity(0.5), in: Capsule())
                    }
                    .buttonStyle(.plain).tint(Palette.lavender)
                    .accessibilityLabel("Swap caregiver roles")
                    .accessibilityIdentifier("swapCaregiverRoles")
                }
                // The full card is off screen now, so a failed swap must say so here.
                if let error = model.caregiverError {
                    Text(error).font(.caption).foregroundStyle(Palette.amber)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.bottom, 6)
                        .accessibilityIdentifier("caregiverDutyError")
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 4)
            .background(Palette.panel, in: RoundedRectangle(cornerRadius: 16))
            .disabled(model.changingCaregiverDuty || model.managingDevice)
        }
    }

    private func secondaryLine(_ secondary: CaregiverDuty.Caregiver, me: Bool, after seconds: Int) -> String {
        let delay = spokenDuration(Double(seconds))
        if secondary.secondaryEnabled { return me ? "You back up after \(delay)" : "\(secondary.name) backs up after \(delay)" }
        return me ? "You're off duty" : "\(secondary.name) is off duty"
    }
}

struct CaregiverConnectionView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var code = ""
    var body: some View {
        NavigationStack {
            Form {
                if let duty = model.caregiverDuty, duty.caregivers.count == 2 {
                    Section("Your caregivers") {
                        ForEach(duty.caregivers) { caregiver in
                            VStack(alignment: .leading, spacing: 5) {
                                Text(caregiver.name + (caregiver.id == duty.myId ? " · You" : ""))
                                Text(caregiver.id == duty.primaryId ? "Primary" : caregiver.secondaryEnabled ? "Secondary" : "Off duty")
                                    .font(.subheadline).foregroundStyle(Palette.muted)
                                Label(caregiver.phoneRegistered ? "iPhone alerts registered" : "iPhone alerts need setup", systemImage: "iphone")
                                Label(caregiver.watchRegistered ? "Watch alerts registered" : "Watch alerts need setup", systemImage: "applewatch")
                            }.font(.subheadline)
                        }
                    }
                    Section { Text("Each caregiver uses their own Parent iPhone and its paired Apple Watch. Use Settings on this iPhone to enable notifications and wrist alarms.") }
                } else {
                    Section {
                        TextField("Your name", text: $name).textContentType(.givenName)
                            .onChange(of: name) { _, value in name = String(value.prefix(40)) }
                        if model.paired {
                            Text("On your partner’s iPhone, choose Parent Mode, then Join a family in Pair iPhones. Enter this invitation code.")
                            if let invite = model.caregiverInvite, invite.expiresAt > model.now {
                                Text(invite.code).font(.system(.largeTitle, design: .monospaced)).textSelection(.enabled)
                                Text("Expires \(invite.expiresAt.formatted(.relative(presentation: .numeric)))").font(.caption)
                            }
                            Button("Create partner invitation") { Task { await model.inviteCaregiver(name: name) } }
                                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                                .accessibilityIdentifier("createCaregiverInvitation")
                        } else {
                            Text("Enter the invitation created in Caregivers & duty on the already paired Parent iPhone.")
                            TextField("Six-digit invitation code", text: $code).keyboardType(.numberPad).textContentType(.oneTimeCode)
                                .onChange(of: code) { _, value in code = String(value.filter(\.isNumber).prefix(6)) }
                            Button("Join family") {
                                Task { await model.joinCaregiver(code: code, name: name); if model.paired { dismiss() } }
                            }.disabled(code.count != 6 || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty).accessibilityIdentifier("joinCaregiverFamily")
                        }
                    }.disabled(model.changingCaregiverDuty)
                    if model.changingCaregiverDuty { ProgressView() }
                    if let error = model.caregiverError { Text(error).foregroundStyle(Palette.amber) }
                    Section { Text("Invitations expire after 10 minutes and can be used once. A family has one primary and one optional secondary caregiver. Secondary availability stays with each person when roles swap.") }
                }
            }
            .navigationTitle("Caregivers")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .onAppear { model.caregiverError = nil }
        }.tint(Palette.lavender).preferredColorScheme(.dark)
    }
}
