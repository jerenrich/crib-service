import SwiftUI
import Observation

@MainActor @Observable final class SimulationModel {
    var engine = CrySessionManager(clock: SimulationClock(now: Date(timeIntervalSince1970: 1_700_000_000)))
    var now = Date(timeIntervalSince1970: 1_700_000_000)
    var loud = false
    var events: [CryAlert] = []
    let listener = UUID()
    func advance(_ seconds: Double) {
        for _ in 0..<Int(seconds * 4) {
            now = now.addingTimeInterval(0.25)
            events += engine.consume(AudioLevelSample(timestamp: now, dbFS: loud ? -20 : -65), listenerId: listener)
        }
    }
    func trigger() { loud = true; advance(6); advance(engine.snapshot.configuration.alertDuration) }
}
struct DebugView: View {
    @Environment(AppModel.self) private var model
    @State private var simulation = SimulationModel()
    @State private var benchmarkReport: URL?
    @State private var soundAnalysisExport: [URL] = []
    @State private var preparingSoundAnalysis = false
    var body: some View {
        Form {
            Section("Live diagnostics") {
                LabeledContent("Threshold", value: String(format: "%.1f dBFS", model.threshold))
                LabeledContent("Current", value: String(format: "%.1f dBFS", model.currentDBFS))
                LabeledContent("Audio", value: model.audioStatus)
                Text("Device: \(model.listenerID)").font(.caption).textSelection(.enabled)
                Text("Backend: \(model.backendURL.isEmpty ? "Not configured" : model.backendURL)").font(.caption)
                Text("Pending alerts: \(model.snapshot.pending.count)")
                Text("Failed alert deliveries: \(model.snapshot.failedAlerts.count)")
            }
            if model.role == .listener {
                Section("Real push test") {
                    Button(model.sendingTestPush ? "Sending test push…" : "Send test push") {
                        Task { await model.sendTestPush() }
                    }.disabled(!model.paired || model.sendingTestPush)
                        .accessibilityIdentifier("diagnosticsSendTestPush")
                    Text("Sends a real, silent notification marked as a test to the paired Parent, even while monitoring is stopped.").font(.footnote)
                    if !model.paired { Text("Pair with a Parent first.").font(.footnote) }
                    if let status = model.testPushStatus { Text(status).font(.footnote) }
                }
            }
            if model.role == .parent { AlarmAttemptsSection() }
            if model.role == .parent {
                Section("Background benchmark · Optional") {
                    Text(model.log.benchmark.enabled ? "Recording · Stops automatically after 24 hours" : "Not recording")
                    Text("Observations saved: \(model.log.benchmark.entryCount)")
                    if !model.log.benchmark.persistenceAvailable {
                        Text("Storage unavailable. Export before closing the app.").foregroundStyle(.orange)
                    }
                    Picker("Test scenario", selection: Binding(get: { model.log.benchmark.scenario }, set: { model.log.benchmark.mark($0) })) {
                        ForEach(BackgroundBenchmark.Scenario.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    if model.log.benchmark.enabled {
                        Button("Stop benchmark") { model.log.benchmark.stop() }
                    } else {
                        Button("Start 24-hour benchmark") { model.startBackgroundBenchmark() }
                            .accessibilityIdentifier("startBackgroundBenchmark")
                    }
                    Button("Prepare benchmark report") {
                        do {
                            let url = FileManager.default.temporaryDirectory.appendingPathComponent("Crib-Service-Background-Benchmark-\(UUID().uuidString).txt")
                            let report = model.log.benchmark.report + "\n\n" + (model.refreshExperiment?.log.report() ?? "")
                            try report.write(to: url, atomically: true, encoding: .utf8)
                            benchmarkReport = url
                        } catch { model.error = "Could not prepare benchmark report. Try again." }
                    }
                    if let benchmarkReport { ShareLink("Share prepared benchmark report", item: benchmarkReport) }
                    Text("Select a scenario before switching apps or locking the phone. Start a podcast, then return here to test playback with Monitor visible. The scenario is a manual label; this app cannot identify which other app you open.")
                        .font(.footnote)
                    Text("Records execution samples about every 5 seconds while executing, every existing status request, and simulated 30/60/120-second quiet deadlines. Adds no network requests or background runtime and creates no alarms. Gaps cannot prove why execution stopped. Reports remain local, retain up to 50,000 observations, and include timestamps, random run identifiers, battery/network state and server request references. Prepare a new report after each trial; review before sharing.")
                        .font(.footnote)
                }
            }
            if model.role == .parent, let experiment = model.refreshExperiment {
                Section("Background App Refresh experiment") {
                    Text(experiment.log.enabled ? "Enabled · 24-hour experiment" : "Off")
                    LabeledContent("iOS background refresh", value: experiment.availability)
                    if !experiment.registrationSucceeded { Text("Background task registration unavailable.").foregroundStyle(.orange) }
                    if !experiment.log.persistenceAvailable { Text("Storage unavailable. Export before closing the app.").foregroundStyle(.orange) }
                    Text("Recorded scheduler requests: \(experiment.log.attempts.count)")
                    if let pending = experiment.log.pending, let earliest = pending.earliestBeginAt {
                        Text("Pending · Earliest start \(earliest.formatted(date: .omitted, time: .standard))")
                    }
                    Button(experiment.log.enabled ? "Stop refresh experiment" : "Start 60-second refresh experiment") {
                        Task {
                            if !experiment.log.enabled { model.startBackgroundBenchmark() }
                            await experiment.setEnabled(!experiment.log.enabled)
                        }
                    }.accessibilityIdentifier("backgroundRefreshExperiment")
                    Text("Requests a short task no earlier than 60 seconds later. iOS chooses when or whether it runs. One pending request is preserved; after delivery the next is requested. The task only logs locally, without network requests or alarms. This changes background execution opportunities, so compare these trials separately from the baseline. Stops at 24 hours when the app next executes. Results are included in Prepare benchmark report above; pending requests are reported as not yet observed, rather than proven never delivered.").font(.footnote)
                }
            }
            if model.role == .parent {
                if #available(iOS 26.0, *) {
                    AlarmTestSection()
                } else {
                    Section("System alarm test") {
                        Text("Requires iOS 26 or later.").foregroundStyle(.secondary)
                    }
                }
                Section {
                    LabeledContent("Send every", value: "\(Int(model.watchTestInterval)) \(Int(model.watchTestInterval) == 1 ? "second" : "seconds")")
                    Slider(value: Binding(get: { model.watchTestInterval }, set: { model.setWatchTestInterval($0) }), in: 1...10, step: 1)
                        .accessibilityLabel("Watch test frequency")
                        .accessibilityValue("\(Int(model.watchTestInterval)) seconds")
                        .accessibilityIdentifier("watchTestFrequency")
                    if model.watchTestRunning {
                        Button("Stop Watch test", role: .destructive) { model.stopWatchTest() }
                            .accessibilityIdentifier("stopWatchTest")
                        Text("Test running · Every \(Int(model.watchTestInterval)) seconds").font(.footnote)
                    } else {
                        Button("Start Watch test") { model.startWatchTest(interval: model.watchTestInterval) }
                            .accessibilityIdentifier("startWatchTest")
                            .disabled(!model.paired || model.managingDevice)
                    }
                    if let error = model.watchTestError { Text(error).foregroundStyle(.orange) }
                } header: { Text("Watch alert testing mode") } footer: {
                    Text("Keep this iPhone app open and unlocked. The iPhone requests one real Watch test push at a time. Stop works immediately, even offline. Locking the phone, leaving the app or leaving Diagnostics stops the test; it never resumes automatically. Internet is required to send. watchOS and Focus settings control delivery and wrist taps. A push already sent may arrive after stopping.")
                }
            }
            Section("Synthetic simulation · Local only") {
                Text("Uses an isolated detector. Simulation never sends alerts to the Worker or changes live monitoring.").font(.footnote)
                Text("\(simulation.engine.detector.state.rawValue) · \(durationText(simulation.engine.snapshot.current?.duration(at: simulation.now) ?? 0))")
                Text("Generated events: \(simulation.events.count)")
                Button("Simulate Cry Start") { simulation.loud = true; simulation.advance(6) }
                Button("Simulate Quiet") { simulation.loud = false; simulation.advance(0.25) }
                Button("Advance +30 sec") { simulation.advance(30) }
                Button("Advance +5 min") { simulation.advance(300) }
                Button("Trigger Threshold") { simulation.trigger() }.accessibilityIdentifier("simulationTriggerThreshold")
                Button("Reset Simulation") { simulation = SimulationModel() }
                Button("Preview silent local notification") {
                    Task {
                        await model.notifications.register()
                        if simulation.events.isEmpty { simulation.trigger() }
                        if let alert = simulation.events.last {
                            do { try await model.notifications.simulate(alert) } catch { model.error = error.localizedDescription }
                        }
                    }
                }
            }
            if model.role == .listener {
                Section {
                    if let until = model.inactivityRestartTestUntil, until > Date() {
                        Text("Reporting a restart at \(until.addingTimeInterval(-20 * 60).formatted(date: .omitted, time: .shortened)) until \(until.formatted(date: .omitted, time: .shortened))").font(.footnote)
                        Button("End restart test", role: .destructive) { model.stopInactivityRestartTest() }
                    } else {
                        Button("Simulate restart in 20 minutes") { model.startInactivityRestartTest() }
                    }
                } header: { Text("Restart warning test") } footer: {
                    Text("For 40 minutes this iPhone tells the server it was last unlocked 71 h 40 min ago, as if iOS will restart it 20 minutes from now. While monitoring, each caregiver in waking hours (07:30–21:30) gets the restart reminder within about a minute. To test the restart alarm too, close Crib in the app switcher within 20 minutes: about 3 minutes later the Parent gets \u{201C}Nursery iPhone restarted\u{201D} without the usual delay. Unlocking this iPhone or reopening Crib ends it.")
                }
                Section {
                    if model.captureTestRunning {
                        Button("Stop audio mode test", role: .destructive) { model.stopCaptureTest() }
                    } else {
                        Button("Start 2-minute audio mode test") { model.startCaptureTest() }
                            .disabled(!model.monitoring)
                            .accessibilityIdentifier("startCaptureTest")
                    }
                    if let status = model.captureTestStatus { Text(status).font(.footnote) }
                } header: { Text("Audio mode A/B test") } footer: {
                    Text("Requires monitoring. Every 15 seconds the microphone switches between measurement and voice processing, for 2 minutes. The screen stays on during the test. Play the same sounds near this iPhone throughout, some quiet and some loud. Alerts still go out. Export sound analysis afterwards.")
                }
                Section("Cry classifier observations") {
                    if let confidence = model.log.soundAnalysis.latestConfidence,
                       let at = model.log.soundAnalysis.latestScoreAt {
                        LabeledContent("Baby crying confidence", value: String(format: "%.4f", confidence))
                        Text("Last audio window ended \(at.formatted(date: .omitted, time: .standard))").font(.caption)
                    } else { Text("Waiting for a classification while monitoring") }
                    SwiftUI.TimelineView(.periodic(from: .now, by: 1)) { context in
                        Text(model.log.soundAnalysis.classifierStatus(at: context.date)).font(.caption)
                    }
                    Text(model.log.soundAnalysis.status).font(.caption)
                    if !model.log.soundAnalysis.persistenceAvailable {
                        Text("Sound analysis data could not be saved. Check free space and export what remains.").foregroundStyle(.orange)
                    }
                    Button(preparingSoundAnalysis ? "Preparing export…" : "Prepare sound analysis export") {
                        preparingSoundAnalysis = true
                        Task {
                            defer { preparingSoundAnalysis = false }
                            do { soundAnalysisExport = try await model.log.soundAnalysis.prepareExport() }
                            catch { model.error = "Could not export sound analysis data. Check free space and try again." }
                        }
                    }.disabled(preparingSoundAnalysis)
                    if !soundAnalysisExport.isEmpty {
                        ShareLink(items: soundAnalysisExport) { Text("Share prepared sound analysis export") }
                            .disabled(preparingSoundAnalysis)
                    }
                    Text("Logs sound levels about 4 times per second and Apple's baby-cry confidence about once per second. Either detector can alert after a full observation window with at least 75% qualifying time, 80% in the latest 5 seconds and a qualifying latest reading. Cry scores can also alert when they add up to 30 seconds within 90, or to a longer window within three times its length. A cry score qualifies at \(CryConfidenceDetector.thresholdDescription) or higher. Both detectors share one episode. Optional calibration audio is saved separately when enabled in Settings; there is no automatic audio upload.").font(.footnote)
                    Text("Stored separately on this nursery iPhone for up to 42 days, capped at 2 GiB. The oldest files expire sooner if the cap is reached. Export regularly; app removal or device loss removes the data. An export needs additional free space and includes a coverage report explaining gaps and retention. Sudden termination can lose the latest few seconds.").font(.footnote)
                }
            }
            Section("Diagnostic log · Metadata only") {
                if !model.log.persistenceAvailable {
                    Text("Diagnostic log could not be saved. Export the current log before closing the app.").foregroundStyle(.orange)
                }
                Text("Contains app/build details, operational timestamps, request references and redacted exception details. No audio, tokens or pairing codes. Review before sharing.").font(.footnote)
                Button("Copy log") { UIPasteboard.general.string = model.log.export }
                ShareLink("Export diagnostic log", item: model.log.export)
                Text("The export also includes up to 30 days of Listener battery-drain samples for calibration.").font(.footnote)
                Text(model.log.previewExport).font(.system(.caption2, design: .monospaced)).textSelection(.enabled)
            }
        }.accessibilityIdentifier("diagnosticsForm").navigationTitle("Diagnostics")
            .onDisappear { model.stopWatchTest() }
    }
}

/// Both alarm methods' recent attempts, newest first, with their delays.
private struct AlarmAttemptsSection: View {
    @State private var attempts: [AlarmAttempt] = []
    var body: some View {
        Section {
            if attempts.isEmpty { Text("No alarm attempts recorded yet.").foregroundStyle(.secondary) }
            ForEach(Array(attempts.prefix(30).enumerated()), id: \.offset) { _, attempt in
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(attempt.startedAt.formatted(date: .omitted, time: .standard)) · \(attempt.method == .app ? "App wake" : "Extension") · \(attempt.outcome.rawValue)\(attempt.reason.map { " (\($0))" } ?? "")")
                        .font(.footnote.weight(.semibold))
                    Text(detail(attempt)).font(.caption).foregroundStyle(.secondary)
                }
            }
            Button("Refresh") { load() }
        } header: { Text("Recent alarm attempts") } footer: {
            Text("Push → start is measured from the service's clock. Alarm = when the alarm was set to go off, measured from the push. timed_out = the extension released the notification at its 1-second cut-off before finishing; a later entry marked after_cutoff shows the result if iOS let it finish. Wrist taps are not measured.")
        }
        .onAppear { load() }
    }
    private func detail(_ a: AlarmAttempt) -> String {
        var parts = [a.isTest ? "test" : "real", "push → start \(a.pushToStartMS.map { "\($0) ms" } ?? "?")", "handler \(a.handlerMS) ms"]
        if let alarm = a.pushToAlarmMS { parts.append("alarm at +\(alarm) ms") }
        parts.append("flags \(a.flags.isEmpty ? "none" : a.flags.joined(separator: "+"))")
        if let charging = a.conditions.charging { parts.append(charging ? "charging" : "on battery") }
        if let level = a.conditions.batteryLevel { parts.append("\(Int(level * 100))%") }
        if a.conditions.lowPower { parts.append("Low Power") }
        if let active = a.conditions.appActive { parts.append(active ? "app open" : "app in background") }
        if let unlocked = a.conditions.protectedDataAvailable { parts.append(unlocked ? "unlocked" : "locked") }
        if let age = a.snapshotAgeMS { parts.append("app state \(age / 1000) s old" + (a.evidenceApplied == true ? ", server checked" : "")) }
        if let detail = a.detail { parts.append(detail) }
        return parts.joined(separator: " · ")
    }
    private func load() {
        attempts = ((AlarmJournal.forMethod(.app)?.read() ?? []) + (AlarmJournal.forMethod(.extension)?.read() ?? []))
            .sorted { $0.startedAt > $1.startedAt }
    }
}
