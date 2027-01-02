import Foundation
import Observation

/// Alert selection and the durable acknowledgement queue, independent of WatchKit.
@MainActor @Observable final class WatchAlertState {
    private(set) var alert: WatchCryAlert?
    var acknowledgementPending: Bool { !pendingAcknowledgements.isEmpty }
    @ObservationIgnored var sendAcknowledgement: ((WatchCommand) -> Void)?
    @ObservationIgnored var dismissTestNotification: ((UUID) -> Void)?
    @ObservationIgnored private let defaults: UserDefaults
    private var localAlert: (value: WatchCryAlert, receivedAt: Date)?
    private var acknowledgedEpisodes: [UUID]
    private var acknowledgedUntil: [String: Double]
    private let currentTime: () -> Date
    private var snoozeDuration: TimeInterval
    private var mutedUntil: Date?
    private var mutedAt: Date?
    /// A long snooze that a connection alert showed to be over, by its old deadline.
    /// The phone may keep repeating that deadline until it next reaches the service.
    private var endedSnooze: (until: Date, at: Date)?
    private var localMutedUntil: Date?
    private var pendingAcknowledgements: [UUID]
    private var pendingTests: [String: Bool]
    /// Tap time per queued Snooze, so the server snoozes from the tap, not delivery.
    private var pendingActedAt: [String: Double]

    init(defaults: UserDefaults = .standard, currentTime: @escaping () -> Date = Date.init) {
        self.defaults = defaults
        self.currentTime = currentTime
        pendingTests = defaults.dictionary(forKey: "pendingAcknowledgementTests") as? [String: Bool] ?? [:]
        pendingActedAt = defaults.dictionary(forKey: "pendingAcknowledgementTimes") as? [String: Double] ?? [:]
        snoozeDuration = defaults.object(forKey: "snoozeDuration") as? Double ?? MonitoringConfiguration.defaultSnoozeDuration
        mutedUntil = defaults.object(forKey: "cryAlertsMutedUntil") as? Date
        mutedAt = defaults.object(forKey: "cryAlertsMutedAt") as? Date
        if let until = defaults.object(forKey: "endedSnoozeUntil") as? Date, let at = defaults.object(forKey: "endedSnoozeAt") as? Date {
            endedSnooze = (until, at)
        }
        localMutedUntil = defaults.object(forKey: "localCryAlertsMutedUntil") as? Date
        if let saved = defaults.dictionary(forKey: "episodeMutedUntil") as? [String: Double] {
            acknowledgedUntil = saved
        } else {
            let legacy = defaults.dictionary(forKey: "episodeAcknowledgedAt") as? [String: Double] ?? [:]
            acknowledgedUntil = legacy.mapValues { $0 + 300 }
        }
        acknowledgedEpisodes = (defaults.stringArray(forKey: "acknowledgedEpisodes") ?? []).compactMap(UUID.init(uuidString:))
        if let saved = defaults.stringArray(forKey: "pendingAcknowledgements") {
            pendingAcknowledgements = saved.compactMap(UUID.init(uuidString:))
        } else {
            // Preserve acknowledgements queued by older Watch builds.
            pendingAcknowledgements = defaults.string(forKey: "pendingAcknowledgement").flatMap(UUID.init(uuidString:)).map { [$0] } ?? []
        }
        persist()
    }

    func receive(_ value: WatchCryAlert, snapshot: WatchSnapshot? = nil, deliveredAt: Date? = nil) {
        guard snapshot?.notificationIsInactive(value, deliveredAt: deliveredAt) != true else { return }
        guard !isSuppressed(value) else { return }
        noteEndedSnooze(value)
        if let alert, !alert.isTest, !value.isTest,
           alert.episodeId == value.episodeId, value.createdAt < alert.createdAt { return }
        localAlert = (value, deliveredAt ?? currentTime())
        alert = value
    }

    @discardableResult func handleNotification(_ value: WatchCryAlert, acknowledging: Bool,
                                              snapshot: WatchSnapshot? = nil, deliveredAt: Date? = nil) -> Bool {
        guard snapshot?.notificationIsInactive(value, deliveredAt: deliveredAt) != true else { return false }
        if acknowledging { acknowledge(value) }
        else { receive(value, deliveredAt: deliveredAt) }
        return true
    }

    func acknowledgeCurrent() {
        guard let alert else { return }
        acknowledge(alert)
    }

    private func acknowledge(_ value: WatchCryAlert) {
        guard !isEpisodeSuppressed(value) || outlivesSnooze(value) else { return }
        acknowledgedUntil[value.episodeId.uuidString] = currentTime().timeIntervalSince1970 + snoozeDuration
        acknowledgedEpisodes.removeAll { $0 == value.episodeId }
        acknowledgedEpisodes.append(value.episodeId)
        acknowledgedEpisodes = Array(acknowledgedEpisodes.suffix(100))
        pendingAcknowledgements.append(value.eventId)
        pendingTests[value.eventId.uuidString] = value.isTest
        pendingActedAt[value.eventId.uuidString] = currentTime().timeIntervalSince1970
        // A real Snooze applies to all crying episodes, including older alerts.
        // Test acknowledgements affect only that test.
        if !value.isTest {
            localMutedUntil = currentTime().addingTimeInterval(snoozeDuration)
            if alert?.isTest == false { alert = nil }
            if localAlert?.value.isTest == false { localAlert = nil }
        } else {
            if alert?.eventId == value.eventId { alert = nil }
            if localAlert?.value.eventId == value.eventId { localAlert = nil }
        }
        persist()
        retryPendingAcknowledgement()
        if value.isTest { dismissTestNotification?(value.eventId) }
    }

    func acceptAlert(from value: WatchSnapshot) {
        snoozeDuration = value.snoozeDuration ?? MonitoringConfiguration.defaultSnoozeDuration
        if value.statusAvailable {
            mutedUntil = value.alertsMutedUntil
            mutedAt = value.alertsMutedAt
            if pendingAcknowledgements.isEmpty { localMutedUntil = mutedUntil }
            if let until = mutedUntil, until != endedSnooze?.until, until > currentTime() || pendingAcknowledgements.isEmpty {
                for id in acknowledgedEpisodes { acknowledgedUntil[id.uuidString] = until.timeIntervalSince1970 }
            }
        }
        persist()
        if let incoming = value.alert, !isSuppressed(incoming) {
            if localAlert.map({ incoming.createdAt >= $0.value.createdAt }) ?? true { alert = incoming }
        } else if value.statusAvailable {
            if let localAlert {
                guard let checkedAt = value.notificationsCheckedAt,
                      checkedAt >= localAlert.receivedAt,
                      checkedAt >= localAlert.value.createdAt else { return }
            }
            alert = nil; localAlert = nil
        }
    }

    func resolveAcknowledgements(from snapshot: WatchSnapshot) {
        confirmAcknowledgement(snapshot.acknowledgedEventId)
        confirmAcknowledgement(snapshot.discardedAcknowledgementEventId)
    }

    func effectiveSnoozeDeadline(for snapshot: WatchSnapshot) -> Date? {
        guard let until = snapshot.alertsMutedUntil else { return nil }
        if let endedSnooze, endedSnooze.until == until,
           (snapshot.alertsMutedAt ?? .distantPast) <= endedSnooze.at { return nil }
        return until
    }

    func confirmAcknowledgement(_ eventID: UUID?) {
        guard let eventID, pendingAcknowledgements.contains(eventID) else { return }
        pendingAcknowledgements.removeAll { $0 == eventID }
        pendingTests.removeValue(forKey: eventID.uuidString)
        pendingActedAt.removeValue(forKey: eventID.uuidString)
        persist()
        retryPendingAcknowledgement()
    }

    /// Called after activation, on reconnect, and when returning to the foreground.
    /// The transport may be unavailable; retain each event until the Parent confirms it.
    func retryPendingAcknowledgement() {
        guard let eventID = pendingAcknowledgements.first else { return }
        var command = WatchCommand(kind: .acknowledge, eventId: eventID, isTest: pendingTests[eventID.uuidString])
        if let tapped = pendingActedAt[eventID.uuidString] { command.issuedAt = Date(timeIntervalSince1970: tapped) }
        sendAcknowledgement?(command)
    }

    private func isSuppressed(_ value: WatchCryAlert) -> Bool {
        if endsLongSnooze(value) { return isEpisodeSuppressed(value) }
        if !value.isTest, let end = snoozeEnd(localMutedUntil), value.createdAt < end { return true }
        if !value.isTest, let end = snoozeEnd(mutedUntil), value.createdAt < end { return true }
        return isEpisodeSuppressed(value)
    }

    /// The service ends a long snooze for a new nursery connection problem. Its alert
    /// can arrive before the snapshot that says so, and must not look snoozed. A
    /// Snooze tapped here and not yet confirmed still counts.
    private func endsLongSnooze(_ value: WatchCryAlert) -> Bool {
        guard value.isDisconnected || value.isMonitoringFailure, !value.isTest, pendingAcknowledgements.isEmpty, let mutedAt else { return false }
        return value.createdAt > mutedAt
    }

    /// The service sends this alert during a long snooze only after ending it, so
    /// crying alerts created from now on are new too.
    private func noteEndedSnooze(_ value: WatchCryAlert) {
        guard endsLongSnooze(value), let mutedAt, let mutedUntil, value.createdAt < mutedUntil, endedSnooze?.until != mutedUntil,
              MonitoringConfiguration.endsEarly(from: mutedAt, until: mutedUntil) else { return }
        endedSnooze = (mutedUntil, value.createdAt)
        persist()
    }

    /// The service sends nothing during a snooze, so this alert, newer than the one
    /// the phone last confirmed, shows that it ended. Always honor Snooze on it.
    private func outlivesSnooze(_ value: WatchCryAlert) -> Bool {
        guard !value.isTest, pendingAcknowledgements.isEmpty, let mutedAt, let mutedUntil else { return false }
        return value.createdAt > mutedAt && acknowledgedUntil[value.episodeId.uuidString] == mutedUntil.timeIntervalSince1970
    }

    private func snoozeEnd(_ until: Date?) -> Date? {
        guard let until, let endedSnooze, endedSnooze.until == until else { return until }
        return endedSnooze.at
    }

    private func isEpisodeSuppressed(_ value: WatchCryAlert) -> Bool {
        guard acknowledgedEpisodes.contains(value.episodeId) else { return false }
        guard let time = acknowledgedUntil[value.episodeId.uuidString] else { return true }
        if let endedSnooze, time == endedSnooze.until.timeIntervalSince1970 { return value.createdAt < endedSnooze.at }
        // Old notifications stay dismissed; a new alert after the mute may wake again.
        return value.createdAt.timeIntervalSince1970 < time
    }

    private func persist() {
        acknowledgedUntil = acknowledgedUntil.filter { acknowledgedEpisodes.map(\.uuidString).contains($0.key) }
        defaults.set(acknowledgedUntil, forKey: "episodeMutedUntil")
        defaults.set(snoozeDuration, forKey: "snoozeDuration")
        defaults.set(mutedUntil, forKey: "cryAlertsMutedUntil")
        defaults.set(mutedAt, forKey: "cryAlertsMutedAt")
        defaults.set(endedSnooze?.until, forKey: "endedSnoozeUntil")
        defaults.set(endedSnooze?.at, forKey: "endedSnoozeAt")
        defaults.set(localMutedUntil, forKey: "localCryAlertsMutedUntil")
        defaults.set(acknowledgedEpisodes.map(\.uuidString), forKey: "acknowledgedEpisodes")
        defaults.set(pendingAcknowledgements.map(\.uuidString), forKey: "pendingAcknowledgements")
        pendingTests = pendingTests.filter { key, _ in pendingAcknowledgements.contains { $0.uuidString == key } }
        defaults.set(pendingTests, forKey: "pendingAcknowledgementTests")
        pendingActedAt = pendingActedAt.filter { key, _ in pendingAcknowledgements.contains { $0.uuidString == key } }
        defaults.set(pendingActedAt, forKey: "pendingAcknowledgementTimes")
        defaults.removeObject(forKey: "pendingAcknowledgement")
    }
}
