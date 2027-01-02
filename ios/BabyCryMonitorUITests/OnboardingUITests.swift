import XCTest
final class OnboardingUITests: XCTestCase {
    // Waits for something to appear allow 20 seconds, because a busy Mac is slow.
    // They end as soon as it appears, so passing tests take no longer.
    @MainActor func testNurserySoundSheetHasBothSoundsAndAllTimersOnParent() {
        let app = XCUIApplication()
        app.launchArguments = ["--uitesting-reset", "--uitesting-offline", "--uitesting-live-sound"]
        app.launch()
        let controls = app.buttons["nurserySoundControls"]
        XCTAssertTrue(controls.waitForExistence(timeout: 20)); XCTAssertTrue(controls.isHittable)
        controls.tap()
        XCTAssertTrue(app.buttons["nurserySound_whiteNoise"].waitForExistence(timeout: 20))
        XCTAssertTrue(app.buttons["nurserySound_twinkleTwinkle"].exists)
        for minutes in [5, 10, 20, 30, 60] { XCTAssertTrue(app.buttons["nurserySoundTimer_\(minutes)"].exists) }
        XCTAssertFalse(app.sliders["nurserySoundVolume"].exists)
        XCTAssertFalse(app.buttons["nurserySoundPlayback"].isEnabled, "An offline Parent cannot claim it started playback")
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "Parent nursery sound sheet"; shot.lifetime = .keepAlways; add(shot)
        app.buttons["Done"].tap()
        XCTAssertTrue(controls.isHittable)
    }
    @MainActor func testTestAlertOpensConfigurationWithoutSending() {
        let app = XCUIApplication()
        app.launchArguments = ["--uitesting-reset", "--uitesting-offline", "--uitesting-live-sound"]
        app.launch()
        let test = app.buttons["nightstandTestAlert"]
        XCTAssertTrue(test.waitForExistence(timeout: 20))
        test.tap()
        XCTAssertTrue(app.navigationBars["Configure test alert"].waitForExistence(timeout: 20))
        // Delivery choices are checkbox-styled toggles, so match them by identifier only.
        let phone = app.descendants(matching: .any)["testSendToPhone"].firstMatch
        let watch = app.descendants(matching: .any)["testSendToWatch"].firstMatch
        XCTAssertTrue(app.descendants(matching: .any)["testUseAlarmKit"].firstMatch.exists)
        XCTAssertEqual(phone.value as? String, "Checked")
        XCTAssertEqual(watch.value as? String, "Checked")
        watch.tap()
        XCTAssertEqual(watch.value as? String, "Unchecked")
        let repeatToggle = app.switches["testRepeat"]
        XCTAssertTrue(repeatToggle.exists)
        repeatToggle.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        let form = app.collectionViews.firstMatch
        let interval = app.buttons["testRepeatInterval"]
        for _ in 0..<4 { if interval.isHittable { break }; form.swipeUp() }
        XCTAssertTrue(app.steppers["testRepeatCount"].exists)
        let share = app.descendants(matching: .any)["testShareNotificationIDs"].firstMatch
        for _ in 0..<4 { if share.isHittable { break }; form.swipeUp() }
        XCTAssertTrue(share.exists)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Test alert configuration"; shot.lifetime = .keepAlways; add(shot)
        let start = app.buttons["startConfiguredAlertTest"]
        for _ in 0..<6 { if start.isHittable { break }; form.swipeUp() }
        XCTAssertTrue(start.exists)
        XCTAssertFalse(start.isEnabled) // Offline status must not imply a scheduled test.
        XCTAssertFalse(app.buttons["stopConfiguredAlertTest"].exists)
    }

    @MainActor func testTestAlertLeavesNurseryStatusAndControlsVisible() {
        let app = XCUIApplication()
        app.launchArguments = ["--uitesting-reset", "--uitesting-offline", "--uitesting-live-sound", "--uitesting-test-alert"]
        app.launch()
        XCTAssertTrue(app.buttons["nightstandTestAlert"].waitForExistence(timeout: 20))
        XCTAssertTrue(app.buttons["nightstandTestAlert"].isHittable)
        XCTAssertTrue(app.buttons["nightstandMonitoringControl"].isHittable)
        XCTAssertEqual(app.staticTexts["nightstandState"].label, "Quiet")
        XCTAssertFalse(app.buttons["I received this test"].exists)
        XCTAssertFalse(app.buttons["nightstandSnooze"].exists)
        app.buttons["nightstandDetails"].tap()
        XCTAssertTrue(app.navigationBars["Monitoring details"].waitForExistence(timeout: 20))
        XCTAssertFalse(app.buttons["activeAlertAction"].exists)
        XCTAssertFalse(app.staticTexts["Test notification"].exists)
    }

    @MainActor func testNurseryAlertCircleOffersSnoozeAndKeepsPauseVisible() {
        let app = XCUIApplication()
        app.launchArguments = ["--uitesting-reset", "--uitesting-offline", "--uitesting-live-sound", "--uitesting-listener", "--uitesting-active-alert"]
        app.launch()
        let snooze = app.buttons["nightstandSnooze"]
        XCTAssertTrue(snooze.waitForExistence(timeout: 20))
        XCTAssertTrue(snooze.isHittable)
        XCTAssertEqual(snooze.label, "Snooze alerts for 5 min")
        XCTAssertTrue(app.buttons["nightstandMonitoringControl"].isHittable)
        XCTAssertFalse(app.buttons["nightstandTestAlert"].exists)
        XCTAssertTrue(app.windows.firstMatch.frame.contains(snooze.frame))
        XCTAssertTrue(app.descendants(matching: .any)["soundLevelChart"].firstMatch.isHittable)
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "Nursery alert Snooze circle"; shot.lifetime = .keepAlways; add(shot)
    }

    @MainActor func testStoppedNurseryCanSnoozeAnOutstandingAlertAndStillOffersStart() {
        let app = XCUIApplication()
        app.launchArguments = ["--uitesting-reset", "--uitesting-offline", "--uitesting-live-sound", "--uitesting-listener", "--uitesting-active-alert", "--uitesting-microphone-off"]
        app.launch()
        XCTAssertTrue(app.buttons["nightstandSnooze"].waitForExistence(timeout: 20))
        XCTAssertTrue(app.buttons["nightstandSnooze"].isHittable)
        XCTAssertTrue(app.buttons["nightstandMonitoringControl"].isHittable)
        XCTAssertTrue(app.staticTexts["Microphone inactive"].firstMatch.exists)
        XCTAssertFalse(app.staticTexts["Nursery keeps listening"].exists)
        XCTAssertFalse(app.buttons["nightstandStopAlerts"].exists)
    }

    @MainActor func testParentAndNurseryUseSnoozeWithoutASeparateStopAlertsButton() {
        let app = XCUIApplication()
        for role in [[], ["--uitesting-listener"]] {
            for scenario in [["--uitesting-active-alert"], ["--uitesting-active-alert", "--uitesting-snoozed"],
                             ["--uitesting-active-alert", "--uitesting-microphone-off"]] {
                app.launchArguments = ["--uitesting-reset", "--uitesting-offline", "--uitesting-live-sound"] + role + scenario
                app.launch()
                let actionID = scenario.contains("--uitesting-snoozed") ? "nightstandResumeAlerts" : "nightstandSnooze"
                let action = app.buttons[actionID]
                XCTAssertTrue(action.waitForExistence(timeout: 20))
                XCTAssertTrue(action.isHittable)
                XCTAssertTrue(app.windows.firstMatch.frame.contains(action.frame))
                XCTAssertFalse(app.buttons["nightstandStopAlerts"].exists)
                app.terminate()
            }
        }
    }

    @MainActor func testNurserySnoozedCircleShowsResumeAndCountdown() {
        let app = XCUIApplication()
        app.launchArguments = ["--uitesting-reset", "--uitesting-offline", "--uitesting-live-sound", "--uitesting-listener", "--uitesting-snoozed"]
        app.launch()
        let resume = app.buttons["nightstandResumeAlerts"]
        XCTAssertTrue(resume.waitForExistence(timeout: 20))
        XCTAssertTrue(resume.isHittable)
        XCTAssertTrue(app.windows.firstMatch.frame.contains(resume.frame))
        XCTAssertFalse(app.buttons["nightstandSnooze"].exists)
        XCTAssertTrue(app.buttons["nightstandMonitoringControl"].isHittable)
        app.buttons["nightstandDetails"].tap()
        XCTAssertTrue(app.buttons["resumeAlerts"].waitForExistence(timeout: 20))
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "Nursery snooze countdown"; shot.lifetime = .keepAlways; add(shot)
    }

    @MainActor func testCompactCaregiverControlsFitWithoutScrolling() {
        let app = XCUIApplication()
        app.launchArguments = ["--uitesting-reset", "--uitesting-offline", "--uitesting-live-sound", "--uitesting-active-alert", "--uitesting-caregivers"]
        app.launch()
        let swap = app.buttons["swapCaregiverRoles"]
        XCTAssertTrue(swap.waitForExistence(timeout: 20))
        let window = app.windows.firstMatch.frame
        let summary = app.buttons["caregiverDutySummary"]
        for element in [swap, summary, app.buttons["nightstandSnooze"], app.buttons["editAlertTiming"],
                        app.buttons["nightstandMonitoringControl"]] {
            XCTAssertTrue(element.isHittable, "Caregiver control is not visible: \(element)")
            XCTAssertTrue(window.contains(element.frame), "Caregiver control is outside the screen: \(element.frame)")
        }
        XCTAssertEqual(app.buttons["nightstandMonitoringControl"].label, "Pause Monitoring")
        XCTAssertGreaterThan(app.buttons["nightstandMonitoringControl"].frame.minY, app.buttons["nurserySoundControls"].frame.maxY,
                             "Pause stays in the bottom action row with two caregivers")
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Compact caregiver alert screen"; shot.lifetime = .keepAlways; add(shot)
        summary.tap()
        let secondary = app.switches["secondaryCaregiverEnabled"]
        XCTAssertTrue(secondary.waitForExistence(timeout: 20))
        XCTAssertTrue(secondary.isHittable)
    }

    @MainActor func testCaregiverStandbyOffersLabeledStartInTheActionRow() {
        let app = XCUIApplication()
        app.launchArguments = ["--uitesting-reset", "--uitesting-offline", "--uitesting-live-sound", "--uitesting-standby", "--uitesting-caregivers"]
        app.launch()
        let state = app.staticTexts["nightstandState"]
        XCTAssertTrue(state.waitForExistence(timeout: 20))
        XCTAssertEqual(state.label, "Standby")
        XCTAssertEqual(app.scrollViews.count, 0, "Two caregivers in Standby should fit without scrolling")
        let controls = app.buttons.matching(identifier: "nightstandMonitoringControl")
        XCTAssertEqual(controls.count, 1, "One monitoring control, not a header icon as well")
        let start = controls.firstMatch
        XCTAssertEqual(start.label, "Start Monitoring")
        XCTAssertTrue(start.isHittable)
        XCTAssertTrue(app.windows.firstMatch.frame.contains(start.frame))
        XCTAssertGreaterThan(start.frame.width, 200, "Start is the full-width action, not an icon")
        XCTAssertGreaterThan(start.frame.minY, app.buttons["nurserySoundControls"].frame.maxY)
        // The fixture's timeline paused 40 minutes ago; the ring's time is also spoken with the detail.
        let since = app.staticTexts.containing(NSPredicate(format: "label BEGINSWITH %@", "Microphone on · Cry alerts off, Paused since ")).firstMatch
        XCTAssertTrue(since.waitForExistence(timeout: 20), "The Standby start time should be shown")
        XCTAssertGreaterThanOrEqual(app.buttons["swapCaregiverRoles"].frame.height, 44)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Caregiver Standby"; shot.lifetime = .keepAlways; add(shot)
    }

    @MainActor func testCompactParentControlsFitWithoutScrolling() {
        let app = XCUIApplication()
        app.launchArguments = ["--uitesting-reset", "--uitesting-offline", "--uitesting-live-sound", "--uitesting-active-alert"]
        app.launch()
        let snooze = app.buttons["nightstandSnooze"]
        XCTAssertTrue(snooze.waitForExistence(timeout: 20))
        XCTAssertEqual(app.buttons.matching(identifier: "nightstandSnooze").count, 1)
        XCTAssertFalse(app.buttons["I’m on it"].exists)
        let window = app.windows.firstMatch.frame
        XCTAssertLessThan(app.buttons["nightstandDetails"].frame.minY, window.minY + 110,
                          "The compact screen should start near the top safe area")
        for element in [snooze, app.buttons["editAlertTiming"], app.buttons["nightstandMonitoringControl"],
                        app.descendants(matching: .any)["soundLevelChart"].firstMatch] {
            XCTAssertTrue(element.isHittable, "Essential control is not visible: \(element)")
            XCTAssertTrue(window.contains(element.frame), "Essential control extends beyond the screen: \(element.frame)")
        }
        XCTAssertGreaterThanOrEqual(snooze.frame.width, 44)
        XCTAssertLessThan(snooze.frame.width, 180, "Snooze should be the compact status circle")
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Compact Parent layout"; shot.lifetime = .keepAlways; add(shot)
    }

    @MainActor func testActiveAlertOffersOneTapSnoozeOnMonitor() {
        let app = XCUIApplication()
        app.launchArguments = ["--uitesting-reset", "--uitesting-offline", "--uitesting-live-sound", "--uitesting-active-alert"]
        app.launch()
        let chart = app.descendants(matching: .any)["soundLevelChart"].firstMatch
        let snooze = app.buttons["nightstandSnooze"]
        XCTAssertTrue(snooze.waitForExistence(timeout: 20))
        XCTAssertTrue(snooze.isHittable)
        XCTAssertEqual(snooze.label, "Snooze alerts for 5 min")
        XCTAssertEqual(app.staticTexts["nightstandState"].label, "Check on baby")
        XCTAssertTrue(app.buttons["Pause Monitoring"].isHittable, "Pausing must remain available during an alert")
        let chartFrame = chart.frame
        let snoozeFrame = snooze.frame
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "Alert with one-tap snooze"; shot.lifetime = .keepAlways; add(shot)
        app.buttons["nightstandDetails"].tap()
        let action = app.buttons["activeAlertAction"]
        XCTAssertTrue(action.waitForExistence(timeout: 20))
        XCTAssertEqual(action.label, "Snooze alerts for 5 min")
        app.buttons["Done"].tap()
        XCTAssertEqual(chart.frame, chartFrame)
        XCTAssertEqual(snooze.frame, snoozeFrame)
    }

    @MainActor func testSnoozedParentOffersLongerSnoozesWithoutHidingPause() {
        let app = XCUIApplication()
        let base = ["--uitesting-reset", "--uitesting-offline", "--uitesting-live-sound"]
        for scenario in [["--uitesting-snoozed"], ["--uitesting-snoozed", "--uitesting-caregivers"]] {
            app.launchArguments = base + scenario
            app.launch()
            XCTAssertTrue(app.buttons["nightstandResumeAlerts"].waitForExistence(timeout: 20))
            let window = app.windows.firstMatch.frame
            for minutes in [10, 15, 20, 30] {
                let button = app.buttons["longerSnooze\(minutes)"]
                XCTAssertTrue(button.exists); XCTAssertTrue(button.isHittable)
                XCTAssertEqual(button.label, "Snooze for \(minutes) min from now")
                XCTAssertGreaterThanOrEqual(button.frame.height, 44)
                XCTAssertTrue(window.contains(button.frame))
            }
            XCTAssertTrue(app.buttons["nightstandMonitoringControl"].isHittable)
            XCTAssertEqual(app.scrollViews.count, 0, "The chart should make room for the longer snoozes")
            let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "Longer snoozes \(scenario.count)"; shot.lifetime = .keepAlways; add(shot)
            app.terminate()
        }
        // Before a snooze, one tap is the only choice.
        app.launchArguments = base + ["--uitesting-active-alert"]
        app.launch()
        XCTAssertTrue(app.buttons["nightstandSnooze"].waitForExistence(timeout: 20))
        XCTAssertFalse(app.buttons["longerSnooze10"].exists)
    }

    @MainActor func testSnoozeAndChartRecoveryAreProminent() {
        let app = XCUIApplication()
        app.launchArguments = ["--uitesting-reset", "--uitesting-offline", "--uitesting-live-sound", "--uitesting-snoozed", "--uitesting-chart-paused"]
        app.launch()
        let details = app.buttons["nightstandDetails"]
        XCTAssertTrue(details.waitForExistence(timeout: 20))
        XCTAssertTrue(details.isHittable)
        XCTAssertEqual(app.staticTexts["nightstandState"].label, "Alerts snoozed")
        XCTAssertTrue(app.buttons["nightstandResumeAlerts"].isHittable)
        XCTAssertTrue(app.staticTexts["Live chart paused · Last readings"].exists)
        XCTAssertEqual(app.scrollViews.count, 0)
        details.tap()
        XCTAssertTrue(app.buttons["resumeAlerts"].waitForExistence(timeout: 20))
        XCTAssertTrue(app.buttons["resumeAlerts"].isHittable)
        let retry = app.buttons["retryConnection"]
        for _ in 0..<6 {
            if retry.isHittable { break }
            app.scrollViews.firstMatch.swipeUp()
        }
        XCTAssertTrue(retry.isHittable, app.debugDescription)
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "Snooze and connection recovery"; shot.lifetime = .keepAlways; add(shot)
    }

    @MainActor func testNotificationWarningKeepsMonitoringControlOnScreen() {
        let app = XCUIApplication()
        for scenario in [[], ["--uitesting-active-alert"], ["--uitesting-snoozed"], ["--uitesting-standby"]] {
            app.launchArguments = ["--uitesting-reset", "--uitesting-offline", "--uitesting-live-sound", "--uitesting-notifications-off"] + scenario
            app.launch()
            let warning = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", "Alerts may not wake you")).firstMatch
            XCTAssertTrue(warning.waitForExistence(timeout: 20))
            let control = app.buttons.matching(identifier: "nightstandMonitoringControl").firstMatch
            XCTAssertTrue(control.waitForExistence(timeout: 20))
            XCTAssertEqual(app.scrollViews.count, 0, "The chart should make room for the warning")
            XCTAssertTrue(control.isHittable)
            XCTAssertLessThanOrEqual(control.frame.maxY, app.tabBars.firstMatch.frame.minY)
            XCTAssertGreaterThan(app.descendants(matching: .any)["soundLevelChart"].firstMatch.frame.height, 30)
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = "Notification warning \(scenario.first ?? "quiet")"; shot.lifetime = .keepAlways; add(shot)
            app.terminate()
        }
    }

    @MainActor func testTimingEditsPersistAndDevicesTabOpens() {
        let app = XCUIApplication()
        app.launchArguments = ["--uitesting-reset", "--uitesting-offline", "--uitesting-live-sound"]
        app.launch()
        let timing = app.buttons["editAlertTiming"]
        XCTAssertTrue(timing.waitForExistence(timeout: 20))
        for _ in 0..<4 { if timing.isHittable { break }; app.swipeUp() }
        timing.tap()
        XCTAssertTrue(app.navigationBars["Alert timing"].waitForExistence(timeout: 20))
        // The observation-window footer explains both detectors; match its stable opening so threshold wording can change.
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label BEGINSWITH %@", "After a full observation window, either detector can alert")).firstMatch.exists)
        let window = app.sliders["quickAlertDuration"]
        XCTAssertTrue(window.waitForExistence(timeout: 20))
        setSlider(window, stop: 2, in: ["5 sec", "10 sec", "30 sec", "1 min", "2 min", "3 min", "5 min", "10 min"])
        app.buttons["Done"].tap()
        XCTAssertTrue(timing.label.contains("30 sec"), timing.debugDescription)
        XCTAssertFalse(app.descendants(matching: .any)["pairedDevice_listener"].exists)
        XCTAssertFalse(app.buttons["deviceSummary"].exists)
        app.tabBars.buttons["Devices"].tap()
        XCTAssertTrue(app.navigationBars["Devices"].waitForExistence(timeout: 20))
    }

    @MainActor func testCompactMonitorControlsStayReachableAcrossStates() {
        let app = XCUIApplication()
        var baseline: [CGRect]?
        let scenarios: [[String]] = [[], ["--uitesting-active-alert"], ["--uitesting-snoozed"],
            ["--uitesting-chart-paused"], ["--uitesting-standby"]]
        for scenario in scenarios {
            app.launchArguments = ["--uitesting-reset", "--uitesting-offline", "--uitesting-live-sound"] + scenario
            app.launch()
            let state = app.staticTexts["nightstandState"]
            XCTAssertTrue(state.waitForExistence(timeout: 20))
            XCTAssertEqual(app.scrollViews.count, 0)
            let chart = app.descendants(matching: .any)["soundLevelChart"].firstMatch
            let details = app.buttons["nightstandDetails"]
            let timing = app.buttons["editAlertTiming"]
            let actions = app.descendants(matching: .any)["nightstandActions"].firstMatch
            let sounds = app.buttons["nurserySoundControls"]
            for action in [details, timing] { XCTAssertTrue(action.isHittable, action.debugDescription) }
            for control in [sounds, app.buttons.matching(identifier: "nightstandMonitoringControl").firstMatch] {
                XCTAssertTrue(control.isHittable)
                XCTAssertTrue(app.windows.firstMatch.frame.contains(control.frame))
            }
            XCTAssertTrue(app.buttons.matching(identifier: "nightstandMonitoringControl").firstMatch.isHittable)
            XCTAssertGreaterThan(chart.frame.height, 30)
            XCTAssertLessThanOrEqual(details.frame.maxY, state.frame.minY)
            XCTAssertLessThanOrEqual(state.frame.maxY, timing.frame.minY)
            XCTAssertLessThanOrEqual(chart.frame.maxY, timing.frame.minY)
            XCTAssertLessThanOrEqual(timing.frame.maxY, app.buttons["nurserySoundControls"].frame.minY)
            XCTAssertLessThanOrEqual(app.buttons["nurserySoundControls"].frame.maxY, actions.frame.minY)
            XCTAssertLessThanOrEqual(actions.frame.maxY, app.tabBars.firstMatch.frame.minY)
            let frames = [details.frame, timing.frame, chart.frame, actions.frame, app.tabBars.firstMatch.frame]
            if let baseline {
                for (index, (actual, expected)) in zip(frames, baseline).enumerated() {
                    XCTAssertEqual(actual.minX, expected.minX, accuracy: 1)
                    XCTAssertEqual(actual.width, expected.width, accuracy: 1)
                    // While snoozed, the chart (index 2) makes room for the longer snoozes.
                    if index == 2, scenario.contains("--uitesting-snoozed") { XCTAssertLessThan(actual.height, expected.height); continue }
                    XCTAssertEqual(actual.height, expected.height, accuracy: 1)
                }
            } else { baseline = frames }
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = "Compact \(scenario.first ?? "quiet")"; shot.lifetime = .keepAlways; add(shot)
            app.terminate()
        }
    }

    @MainActor func testGuidedSetupRequiresWatchChecksAndReceiptBeforeMonitoring() {
        let app = XCUIApplication()
        app.launchArguments = ["--uitesting-reset", "--uitesting-offline", "--uitesting-live-sound"]
        app.launch()
        app.tabBars.buttons["Devices"].tap()
        let guided = app.buttons["Guided overnight setup & watch test"]
        for _ in 0..<4 { if guided.isHittable { break }; app.swipeUp() }
        guided.tap()
        XCTAssertTrue(app.navigationBars["Overnight setup"].waitForExistence(timeout: 20))
        app.buttons["Continue to Watch setup"].tap()
        let focus = app.switches["overnightFocusChecked"]
        for _ in 0..<6 { if focus.exists && focus.isHittable && focus.frame.maxY < app.frame.maxY - 140 { break }; app.swipeUp() }
        focus.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        XCTAssertEqual(focus.value as? String, "1")
        let wrist = app.switches["overnightWristChecked"]
        for _ in 0..<6 { if wrist.exists && wrist.isHittable && wrist.frame.maxY < app.frame.maxY - 140 { break }; app.swipeUp() }
        wrist.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        XCTAssertEqual(wrist.value as? String, "1")
        let next = app.buttons["Continue to test"]
        for _ in 0..<4 { if next.isHittable { break }; app.swipeUp() }
        XCTAssertTrue(next.isEnabled); next.tap()
        XCTAssertTrue(app.buttons["testWatchAlert"].waitForExistence(timeout: 20))
        XCTAssertTrue(app.buttons["testWatchAlert"].isEnabled)
        XCTAssertFalse(app.buttons["Continue to monitoring"].isEnabled)
        XCTAssertFalse(app.buttons["confirmWatchAlert"].exists)
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "Guided wrist test"; shot.lifetime = .keepAlways; add(shot)
    }

    @MainActor func testLiveStartStaysConsistentAcrossParentScreensAfterChartGap() {
        let app = XCUIApplication()
        app.launchArguments = ["--uitesting-reset", "--uitesting-offline", "--uitesting-live-sound",
            "--uitesting-listener-started", "--uitesting-standby", "--uitesting-live-once"]
        app.launch()
        let control = app.buttons["nightstandMonitoringControl"]
        XCTAssertTrue(control.waitForExistence(timeout: 20))
        XCTAssertEqual(control.label, "Pause Monitoring")
        app.tabBars.buttons["Devices"].tap()
        let nursery = app.descendants(matching: .any)["pairedDevice_listener"].firstMatch
        XCTAssertTrue(nursery.waitForExistence(timeout: 20))
        XCTAssertTrue(nursery.label.contains("Monitoring"))
        XCTAssertFalse(nursery.label.contains("Standby"))
        app.tabBars.buttons["Activity"].tap()
        XCTAssertTrue(app.staticTexts["Monitoring"].waitForExistence(timeout: 20))
        app.tabBars.buttons["Monitor"].tap()
        XCTAssertEqual(control.label, "Pause Monitoring", "An expired chart frame must not restore the old Standby control")
        XCTAssertFalse(app.buttons["Start Monitoring"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["nurseryMonitoringInstruction"].exists)
    }

    @MainActor func testStandbyNearListenerRestartAsksForUnlockAndOffersOnlyTheHold() {
        let app = XCUIApplication()
        app.launchArguments = ["--uitesting-reset", "--uitesting-offline", "--uitesting-live-sound", "--uitesting-standby", "--uitesting-restart-soon"]
        app.launch()
        let notice = app.descendants(matching: .any)["restartGateNotice"].firstMatch
        XCTAssertTrue(notice.waitForExistence(timeout: 20))
        XCTAssertTrue(notice.label.contains("The nursery iPhone needs unlocking. iOS restarts it around "))
        XCTAssertTrue(notice.label.contains("Unlock it first, then start monitoring here."))
        let controls = app.buttons.matching(identifier: "nightstandMonitoringControl")
        XCTAssertEqual(controls.count, 1, "The hold replaces Start; there is no second Start")
        let hold = controls.firstMatch
        XCTAssertTrue(hold.label.hasPrefix("Hold to start now, until "))
        XCTAssertTrue(hold.isHittable)
        XCTAssertTrue(app.windows.firstMatch.frame.contains(hold.frame))
        XCTAssertGreaterThan(hold.frame.minY, notice.frame.maxY)
        XCTAssertEqual(app.sheets.count, 0)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Standby near Listener restart"; shot.lifetime = .keepAlways; add(shot)
    }

    @MainActor func testParentStartOnALowListenerBatteryOffersOnlyTheHold() {
        let app = XCUIApplication()
        app.launchArguments = ["--uitesting-reset", "--uitesting-offline", "--uitesting-live-sound", "--uitesting-standby", "--uitesting-low-battery"]
        app.launch()
        let notice = app.descendants(matching: .any)["powerGateNotice"].firstMatch
        XCTAssertTrue(notice.waitForExistence(timeout: 20))
        XCTAssertTrue(notice.label.contains("Plug in the nursery iPhone first."))
        XCTAssertTrue(notice.label.contains("On battery at 10%."))
        let controls = app.buttons.matching(identifier: "nightstandMonitoringControl")
        XCTAssertEqual(controls.count, 1, "The hold replaces Start; there is no second Start")
        let hold = controls.firstMatch
        XCTAssertEqual(hold.label, "Hold to start on battery")
        XCTAssertTrue(hold.isHittable)
        XCTAssertTrue(app.windows.firstMatch.frame.contains(hold.frame))
        XCTAssertGreaterThan(hold.frame.minY, notice.frame.maxY)
        XCTAssertFalse(app.descendants(matching: .any)["restartGateNotice"].exists)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Parent Standby with low Listener battery"; shot.lifetime = .keepAlways; add(shot)
    }

    @MainActor func testBatteryNoticeKeepsTheChartHeightWhetherMonitoringOrNot() {
        let app = XCUIApplication()
        var heights: [String: CGFloat] = [:]
        for (name, extra) in [("standby", ["--uitesting-standby"]), ("monitoring", [])] {
            app.launchArguments = ["--uitesting-reset", "--uitesting-offline", "--uitesting-live-sound", "--uitesting-low-battery"] + extra
            app.launch()
            let notice = app.descendants(matching: .any)["powerGateNotice"].firstMatch
            XCTAssertTrue(notice.waitForExistence(timeout: 20), "\(name): the battery notice shows")
            XCTAssertTrue(notice.label.contains(name == "monitoring" ? "Plug in the nursery iPhone." : "Plug in the nursery iPhone first."), "\(name): \(notice.label)")
            let panel = app.descendants(matching: .any)["nightstandSoundPanel"].firstMatch
            XCTAssertTrue(panel.waitForExistence(timeout: 20))
            heights[name] = panel.frame.height
            let control = app.buttons.matching(identifier: "nightstandMonitoringControl").firstMatch
            XCTAssertTrue(name == "monitoring" ? control.label.hasPrefix("Pause") : control.label == "Hold to start on battery", "\(name): \(control.label)")
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = "Battery notice, \(name)"; shot.lifetime = .keepAlways; add(shot)
            app.terminate()
        }
        XCTAssertEqual(heights["standby"], heights["monitoring"], "Starting or pausing on a low battery must not resize the chart")
    }

    @MainActor func testListenerStartOnALowBatteryOffersTheHoldBesideStopMicrophone() {
        let app = XCUIApplication()
        app.launchArguments = ["--uitesting-reset", "--uitesting-offline", "--uitesting-live-sound", "--uitesting-listener",
            "--uitesting-standby", "--uitesting-low-battery"]
        app.launch()
        let notice = app.descendants(matching: .any)["powerGateNotice"].firstMatch
        XCTAssertTrue(notice.waitForExistence(timeout: 20))
        XCTAssertTrue(notice.label.contains("Plug in this iPhone first."))
        let hold = app.buttons["nightstandMonitoringControl"]
        XCTAssertEqual(hold.label, "Hold to start on battery")
        XCTAssertTrue(hold.isHittable)
        XCTAssertTrue(app.windows.firstMatch.frame.contains(hold.frame), "The notice must not push the hold off screen")
        XCTAssertTrue(app.buttons["nightstandStopMicrophone"].exists)
        // A tap is not a hold.
        hold.tap()
        XCTAssertTrue(notice.exists)
        XCTAssertEqual(hold.label, "Hold to start on battery")
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Listener Standby with low battery"; shot.lifetime = .keepAlways; add(shot)
        hold.press(forDuration: 2.5)
        XCTAssertTrue(app.buttons["Pause Monitoring"].waitForExistence(timeout: 20) || app.buttons["nightstandMonitoringControl"].label.contains("Pause"))
        XCTAssertFalse(app.descendants(matching: .any)["powerGateNotice"].exists)
    }

    @MainActor func testRestartNoticeKeepsTheChartHeightWhetherMonitoringOrNot() {
        let app = XCUIApplication()
        var heights: [String: CGFloat] = [:]
        for (name, extra) in [("standby", ["--uitesting-standby"]), ("monitoring", [])] {
            app.launchArguments = ["--uitesting-reset", "--uitesting-offline", "--uitesting-live-sound", "--uitesting-restart-soon"] + extra
            app.launch()
            let notice = app.descendants(matching: .any)["restartGateNotice"].firstMatch
            XCTAssertTrue(notice.waitForExistence(timeout: 20), "\(name): the restart notice shows")
            XCTAssertTrue(notice.label.contains(name == "monitoring" ? "Unlock it so monitoring doesn't stop then." : "Unlock it first, then start monitoring here."), name)
            let panel = app.descendants(matching: .any)["nightstandSoundPanel"].firstMatch
            XCTAssertTrue(panel.waitForExistence(timeout: 20))
            heights[name] = panel.frame.height
            let control = app.buttons.matching(identifier: "nightstandMonitoringControl").firstMatch
            XCTAssertTrue(name == "monitoring" ? control.label.hasPrefix("Pause") : control.label.hasPrefix("Hold to start now, until "), "\(name): \(control.label)")
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = "Restart notice, \(name)"; shot.lifetime = .keepAlways; add(shot)
            app.terminate()
        }
        XCTAssertEqual(heights["standby"], heights["monitoring"], "Starting or pausing near the restart must not resize the chart")
    }

    @MainActor func testLiveReadingsOfferPauseBeforeListenerStatusRefreshes() {
        let app = XCUIApplication()
        for status in ["--uitesting-standby", "--uitesting-microphone-off", "--uitesting-listener-stale"] {
            app.launchArguments = ["--uitesting-reset", "--uitesting-offline", "--uitesting-live-sound",
                "--uitesting-listener-started", status]
            app.launch()
            let control = app.buttons["nightstandMonitoringControl"]
            XCTAssertTrue(control.waitForExistence(timeout: 20))
            XCTAssertEqual(control.label, "Pause Monitoring")
            XCTAssertTrue(control.isEnabled)
            XCTAssertEqual(app.staticTexts["nightstandState"].label, "Quiet")
            app.terminate()
        }
    }

    @MainActor func testParentStartIsDisabledUnlessListenerHasRecentStandbyHeartbeat() {
        let app = XCUIApplication()
        for state in ["--uitesting-standby", "--uitesting-microphone-off", "--uitesting-listener-stale"] {
            app.launchArguments = ["--uitesting-reset", "--uitesting-offline", "--uitesting-live-sound", state]
            app.launch()
            let control = app.buttons["nightstandMonitoringControl"]
            if state == "--uitesting-standby" {
                XCTAssertTrue(control.waitForExistence(timeout: 20))
                XCTAssertEqual(control.label, "Start Monitoring")
                XCTAssertTrue(control.isEnabled)
            } else if state == "--uitesting-listener-stale" {
                XCTAssertTrue(app.buttons["nightstandRetryConnection"].waitForExistence(timeout: 20))
                XCTAssertEqual(app.staticTexts["nightstandState"].label, "Can't reach nursery")
                XCTAssertFalse(control.exists)
            } else {
                let instruction = app.descendants(matching: .any)["nurseryMonitoringInstruction"].firstMatch
                XCTAssertTrue(instruction.waitForExistence(timeout: 20))
                XCTAssertTrue(instruction.label.contains("Use the nursery iPhone"))
                XCTAssertTrue(instruction.label.contains("Open Crib Service and tap Start Monitoring."))
                XCTAssertFalse(control.exists)
                XCTAssertFalse(app.buttons["nurseryMonitoringInstruction"].exists)
            }
            if state == "--uitesting-listener-stale" {
                XCTAssertTrue(app.buttons["nightstandPauseUnconfirmed"].isEnabled, "Cancelling alerts must remain available")
            }
            app.terminate()
        }
    }

    @MainActor func testBothModesShowPauseAndListenerPauseKeepsMicrophoneInStandby() {
        let app = XCUIApplication()
        for listener in [false, true] {
            app.launchArguments = ["--uitesting-reset", "--uitesting-offline", "--uitesting-live-sound"]
            if listener { app.launchArguments.append("--uitesting-listener") }
            app.launch()
            let control = app.buttons["nightstandMonitoringControl"]
            XCTAssertTrue(control.waitForExistence(timeout: 20))
            XCTAssertEqual(control.label, "Pause Monitoring")
            if listener {
                control.tap()
                XCTAssertEqual(app.staticTexts["nightstandState"].label, "Standby")
                XCTAssertEqual(control.label, "Start Monitoring")
                XCTAssertTrue(app.staticTexts["Microphone on · Cry alerts off"].exists)
                XCTAssertTrue(app.buttons["nightstandStopMicrophone"].exists)
            }
            app.terminate()
        }
    }

    @MainActor func testStandbyShowsActiveMicrophoneAndOffersResumeInBothModes() {
        let app = XCUIApplication()
        for listener in [false, true] {
            app.launchArguments = ["--uitesting-reset", "--uitesting-offline", "--uitesting-live-sound", "--uitesting-standby"]
            if listener { app.launchArguments.append("--uitesting-listener") }
            app.launch()
            let state = app.staticTexts["nightstandState"]
            XCTAssertTrue(state.waitForExistence(timeout: 20))
            XCTAssertEqual(state.label, "Standby")
            XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label BEGINSWITH %@", "Microphone on · Cry alerts off")).firstMatch.exists,
                          "Both roles describe Standby the same way")
            let chart = app.descendants(matching: .any)["soundLevelChart"].firstMatch
            XCTAssertTrue((chart.value as? String)?.contains("Inactive") == true)
            let resume = app.buttons["Start Monitoring"]
            for _ in 0..<3 { if resume.isHittable { break }; app.swipeUp() }
            XCTAssertTrue(resume.isEnabled)
            if listener {
                let stop = app.buttons["nightstandStopMicrophone"]
                XCTAssertTrue(stop.exists)
                for _ in 0..<3 { if stop.isHittable { break }; app.swipeUp() }
                stop.tap()
                XCTAssertTrue(app.buttons["Cancel"].waitForExistence(timeout: 20))
                app.buttons["Cancel"].tap()
                XCTAssertEqual(state.label, "Standby")
                stop.tap()
                app.buttons.matching(identifier: "Stop microphone").firstMatch.tap()
                XCTAssertEqual(state.label, "Stopped")
            }
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = listener ? "Listener microphone stopped" : "Parent standby"
            shot.lifetime = .keepAlways; add(shot)
            app.terminate()
        }
    }
    @MainActor func testParentDimsOnlyWithKeepAwakeAndBrightensForAlerts() {
        let app = XCUIApplication()
        let base = ["--uitesting-reset", "--uitesting-offline", "--uitesting-live-sound", "--uitesting-fast-dim"]
        let overlay = app.descendants(matching: .any)["nightDimOverlay"].firstMatch
        app.launchArguments = base + ["--uitesting-keep-awake"]
        app.launch()
        XCTAssertTrue(overlay.waitForExistence(timeout: 20))
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "Dimmed Parent"; shot.lifetime = .keepAlways; add(shot)
        overlay.tap()
        XCTAssertTrue(app.buttons["nightstandMonitoringControl"].waitForExistence(timeout: 20))
        XCTAssertFalse(overlay.exists)
        app.terminate()
        // An active alert keeps the screen bright and the Snooze action reachable.
        app.launchArguments = base + ["--uitesting-keep-awake", "--uitesting-active-alert"]
        app.launch()
        XCTAssertTrue(app.buttons["nightstandSnooze"].waitForExistence(timeout: 20))
        XCTAssertFalse(overlay.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["nightstandSnooze"].isHittable)
        app.terminate()
        // Without Keep screen awake the phone locks normally, so it never dims itself.
        app.launchArguments = base
        app.launch()
        XCTAssertTrue(app.staticTexts["nightstandState"].waitForExistence(timeout: 20))
        XCTAssertFalse(overlay.waitForExistence(timeout: 5))
        app.terminate()
        // The nursery Listener runs locked and never dims itself.
        app.launchArguments = base + ["--uitesting-keep-awake", "--uitesting-listener"]
        app.launch()
        XCTAssertTrue(app.staticTexts["nightstandState"].waitForExistence(timeout: 20))
        XCTAssertFalse(overlay.waitForExistence(timeout: 5))
    }

    @MainActor func testRecentActivitySummaryOpensActivity() {
        let app = XCUIApplication()
        app.launchArguments = ["--uitesting-reset", "--uitesting-offline", "--uitesting-timeline", "--uitesting-listener", "--uitesting-live-sound"]
        app.launch()
        let summary = app.buttons["nightstandSummary"]
        XCTAssertTrue(summary.waitForExistence(timeout: 20))
        XCTAssertEqual(summary.label, "Last 12 h · 1 sound episode · 1 alert · 1 connection gap")
        summary.tap()
        XCTAssertTrue(app.navigationBars["Timeline"].waitForExistence(timeout: 20))
    }

    @MainActor func testBothModesUseSameLiveSoundChart() {
        let app = XCUIApplication()
        var parentValue: String?
        var parentSize: CGSize?
        for listener in [false, true] {
            app.launchArguments = ["--uitesting-reset", "--uitesting-offline", "--uitesting-live-sound"]
            if listener { app.launchArguments.append("--uitesting-listener") }
            app.launch()
            let chart = app.descendants(matching: .any)["soundLevelChart"].firstMatch
            XCTAssertTrue(chart.waitForExistence(timeout: 20))
            XCTAssertTrue(app.staticTexts["nightstandState"].exists)
            XCTAssertGreaterThan(chart.frame.height, 30)
            XCTAssertTrue(app.tabBars.buttons["Monitor"].exists)
            XCTAssertTrue(app.tabBars.buttons["Activity"].exists)
            XCTAssertTrue(app.tabBars.buttons["Devices"].exists)
            let value = chart.value as? String
            XCTAssertTrue(value?.contains("Trigger -45 dBFS") == true)
            XCTAssertFalse(value?.contains("Inactive") == true)
            if listener {
                XCTAssertEqual(value, parentValue)
                if let parentSize {
                    // Each phone sizes the chart to its own free space; both
                    // retain identical readings, scale, width, and accessible content.
                    XCTAssertEqual(chart.frame.width, parentSize.width, accuracy: 0.5)
                } else { XCTFail("Parent chart was not measured") }
            } else { parentValue = value; parentSize = chart.frame.size }
            let image = XCTAttachment(screenshot: app.screenshot())
            image.name = listener ? "Nursery shared sound chart" : "Parent shared sound chart"
            image.lifetime = .keepAlways; add(image)
            if !listener {
                app.tabBars.buttons["Activity"].tap()
                XCTAssertTrue(app.navigationBars["Timeline"].waitForExistence(timeout: 20))
                app.tabBars.buttons["Monitor"].tap()
                XCTAssertEqual(chart.value as? String, parentValue)
                XCTAssertTrue(app.staticTexts["Live · From Listener"].exists)
                XCTAssertFalse(app.staticTexts["Waiting for live readings"].exists)
            }
            app.tabBars.buttons["Devices"].tap()
            XCTAssertTrue(app.navigationBars["Devices"].waitForExistence(timeout: 20))
            XCTAssertTrue(app.descendants(matching: .any)["pairedDevice_listener"].exists)
            XCTAssertTrue(app.descendants(matching: .any)["pairedDevice_parent"].exists)
            app.terminate()
        }
    }
    @MainActor func testParentWarningAndScreenPreferencesDefaultOffAndPersist() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--uitesting-reset", "--uitesting-offline"]
        app.launch()
        let proceed = app.buttons["I understand · Continue"]
        XCTAssertTrue(proceed.waitForExistence(timeout: 20))
        if !proceed.isHittable { app.swipeUp() }; proceed.tap()
        let parent = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Parent Mode")).firstMatch
        XCTAssertTrue(parent.waitForExistence(timeout: 20)); parent.tap()
        XCTAssertTrue(app.buttons["Settings"].waitForExistence(timeout: 20))
        app.buttons["Settings"].tap()
        let form = app.descendants(matching: .any)["settingsForm"]
        let local = app.switches["localConnectionWarning"]
        let awake = app.switches["keepScreenAwake"]
        func reveal(_ toggle: XCUIElement) {
            for _ in 0..<16 {
                if toggle.exists && toggle.isHittable && toggle.frame.maxY < form.frame.maxY - 80 { return }
                scrollDown(in: form)
            }
        }
        reveal(local)
        XCTAssertTrue(local.exists && local.isHittable)
        XCTAssertEqual(local.value as? String, "0")
        local.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        XCTAssertTrue(NSPredicate(format: "value == '1'").evaluate(with: local))
        reveal(awake)
        XCTAssertEqual(awake.value as? String, "0")
        awake.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        XCTAssertTrue(NSPredicate(format: "value == '1'").evaluate(with: awake))
        app.terminate(); app.launchArguments = ["--uitesting-offline"]; app.launch()
        XCTAssertTrue(app.buttons["Settings"].waitForExistence(timeout: 20)); app.buttons["Settings"].tap()
        reveal(local)
        XCTAssertEqual(local.value as? String, "1")
        local.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        reveal(awake)
        XCTAssertEqual(awake.value as? String, "1")
        awake.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
    }


    @MainActor func testParentMonitoringFailureIsProminentAndRemainsVisible() {
        let app = XCUIApplication()
        app.launchArguments = ["--uitesting-reset", "--uitesting-offline", "--uitesting-timeline", "--uitesting-monitoring-rejected"]
        app.launch()
        let start = app.buttons["nightstandMonitoringControl"]
        XCTAssertTrue(start.waitForExistence(timeout: 20))
        let chart = app.descendants(matching: .any)["soundLevelChart"].firstMatch
        let initialChartFrame = chart.frame
        let initialControlFrame = start.frame
        let initialTabFrame = app.tabBars.firstMatch.frame
        start.tap()
        let warning = app.alerts["Monitoring not confirmed"]
        XCTAssertTrue(warning.waitForExistence(timeout: 20))
        XCTAssertTrue(warning.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "could not be started or verified")).firstMatch.exists)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Parent monitoring failure"; screenshot.lifetime = .keepAlways; add(screenshot)
        warning.buttons["OK"].tap()
        XCTAssertTrue(app.staticTexts["Monitoring not confirmed"].exists)
        // Unconfirmed status offers "Pause (unconfirmed)" so alerts can still be cancelled.
        XCTAssertTrue(app.buttons["nightstandPauseUnconfirmed"].isEnabled, "Cancelling alerts must remain available")
        XCTAssertEqual(chart.frame.minY, initialChartFrame.minY, accuracy: 1)
        XCTAssertEqual(chart.frame.height, initialChartFrame.height, accuracy: 1)
        let instruction = app.descendants(matching: .any)["nurseryMonitoringInstruction"].firstMatch
        XCTAssertTrue(instruction.isHittable)
        XCTAssertTrue(instruction.frame.intersects(initialControlFrame))
        XCTAssertEqual(app.tabBars.firstMatch.frame.minY, initialTabFrame.minY, accuracy: 1)
        let details = app.buttons["nightstandDetails"]
        for _ in 0..<4 {
            if details.isHittable && details.frame.maxY < instruction.frame.minY { break }
            app.scrollViews.firstMatch.swipeUp()
        }
        XCTAssertTrue(details.isHittable)
        XCTAssertLessThan(details.frame.maxY, instruction.frame.minY)
        details.tap()
        XCTAssertTrue(app.navigationBars["Monitoring details"].waitForExistence(timeout: 20))
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "could not be started or verified")).firstMatch.exists)
        app.buttons["Done"].tap()
        XCTAssertTrue(app.buttons["nightstandPauseUnconfirmed"].isEnabled, "Cancelling alerts must remain available")
        let stableScreen = XCTAttachment(screenshot: app.screenshot())
        stableScreen.name = "Compact monitoring warning"; stableScreen.lifetime = .keepAlways; add(stableScreen)
    }
    @MainActor func testMonitorSupportsAccessibilityTextAndScrollableDetails() {
        let app = XCUIApplication()
        app.launchArguments = ["--uitesting-reset", "--uitesting-offline", "--uitesting-live-sound",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch()
        XCTAssertTrue(app.staticTexts["nightstandState"].waitForExistence(timeout: 20))
        let control = app.buttons["nightstandMonitoringControl"]
        let details = app.buttons["nightstandDetails"]
        for _ in 0..<12 { if details.isHittable { break }; app.scrollViews.firstMatch.swipeUp() }
        XCTAssertTrue(details.isHittable)
        details.tap()
        XCTAssertTrue(app.navigationBars["Monitoring details"].waitForExistence(timeout: 20))
        XCTAssertTrue(app.buttons["Done"].isHittable)
        app.buttons["Done"].tap()
        for _ in 0..<12 { if control.isHittable { break }; app.scrollViews.firstMatch.swipeUp() }
        XCTAssertTrue(control.isHittable)
        XCTAssertLessThanOrEqual(control.frame.maxY, app.tabBars.firstMatch.frame.minY)
        let largeText = XCTAttachment(screenshot: app.screenshot())
        largeText.name = "Compact monitor with accessibility text"; largeText.lifetime = .keepAlways; add(largeText)
    }
    @MainActor func testTimelineOverviewFilteringAndDetails() {
        let app = XCUIApplication()
        app.launchArguments = ["--uitesting-reset", "--uitesting-offline", "--uitesting-timeline"]
        app.launch()
        let timeline = app.tabBars.buttons["Activity"]
        XCTAssertTrue(timeline.waitForExistence(timeout: 20)); timeline.tap()
        XCTAssertTrue(app.navigationBars["Timeline"].waitForExistence(timeout: 20))
        XCTAssertTrue(app.staticTexts["Last 12 hours"].exists)
        XCTAssertTrue(app.buttons["timelineLegend_noHistory"].exists)
        XCTAssertTrue(app.buttons["timelineLegend_updatesMissing"].exists)
        XCTAssertTrue(app.buttons["timelineLegend_unavailable"].exists)
        let overview = XCTAttachment(screenshot: app.screenshot())
        overview.name = "Timeline coverage distinctions"; overview.lifetime = .keepAlways; add(overview)
        let gap = app.buttons.matching(identifier: "timelineCoverage_updatesMissing").firstMatch
        XCTAssertTrue(gap.exists); gap.tap()
        XCTAssertTrue(app.navigationBars["Timeline status"].waitForExistence(timeout: 20))
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label BEGINSWITH %@", "Last Listener update:")).firstMatch.exists)
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label BEGINSWITH %@", "Updates resumed:")).firstMatch.exists)
        let gapDetail = XCTAttachment(screenshot: app.screenshot())
        gapDetail.name = "Missing Listener updates detail"; gapDetail.lifetime = .keepAlways; add(gapDetail)
        app.buttons["Done"].tap()
        let filter = app.buttons["timelineFilter"]
        for _ in 0..<4 { if filter.isHittable { break }; app.swipeUp() }
        XCTAssertTrue(filter.isHittable); filter.tap()
        app.buttons["Connection"].tap()
        let missing = app.descendants(matching: .any)["timelineEvent_heartbeat_missing"]
        for _ in 0..<4 { if missing.isHittable { break }; app.swipeUp() }
        XCTAssertTrue(missing.exists); missing.tap()
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label BEGINSWITH %@", "No heartbeat arrived")).firstMatch.waitForExistence(timeout: 20))
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Timeline connection event detail"; screenshot.lifetime = .keepAlways; add(screenshot)
    }
    @MainActor func testUnpairedParentPairsFromMonitorAndConfirmsDeletion() {
        let app = XCUIApplication(); app.launchArguments = ["--uitesting-reset", "--uitesting-offline"]; app.launch()
        let proceed = app.buttons["I understand · Continue"]
        XCTAssertTrue(proceed.waitForExistence(timeout: 20)); if !proceed.isHittable { app.swipeUp() }; proceed.tap()
        let parent = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Parent Mode")).firstMatch
        XCTAssertTrue(parent.waitForExistence(timeout: 20)); parent.tap()
        let pair = app.buttons["Pair iPhones"]
        XCTAssertTrue(pair.waitForExistence(timeout: 20))
        XCTAssertEqual(app.staticTexts["nightstandState"].label, "Not paired")
        XCTAssertFalse(app.buttons["Ready for tonight?"].exists)
        pair.tap()
        XCTAssertTrue(app.navigationBars["Pair iPhones"].waitForExistence(timeout: 20))
        app.navigationBars["Pair iPhones"].buttons["Done"].tap()
        app.buttons["Settings"].tap()
        let delete = app.buttons["Delete device & shared history"]
        // Settings is long; swipe within its form until the destructive section appears.
        let form = app.descendants(matching: .any)["settingsForm"]
        for _ in 0..<20 { if delete.exists && delete.isHittable { break }; form.swipeUp() }
        XCTAssertTrue(delete.isHittable); delete.tap()
        XCTAssertTrue(app.staticTexts["Delete device and shared history?"].waitForExistence(timeout: 20))
        app.buttons["Cancel"].tap()
        XCTAssertTrue(app.navigationBars["Settings"].exists)
    }
    @MainActor func testOnboardingSettingsPersistenceAndUnpairedStartGuard() {
        let app = XCUIApplication(); app.launchArguments = ["--uitesting-reset", "--uitesting-offline"]; app.launch()
        let continueButton = app.buttons["I understand · Continue"]
        XCTAssertTrue(continueButton.waitForExistence(timeout: 20))
        if !continueButton.isHittable { app.swipeUp() }
        continueButton.tap()
        let listener = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Listen to Baby")).firstMatch
        XCTAssertTrue(listener.waitForExistence(timeout: 20)); listener.tap()
        XCTAssertTrue(app.buttons["Pair with Parent"].waitForExistence(timeout: 20))
        assertNoAttentionAlert(app)
        XCTAssertFalse(app.buttons["Start Monitoring"].exists)
        XCTAssertFalse(app.buttons["Send test push"].exists)
        app.launchArguments = ["--uitesting-offline"]; app.terminate(); app.launch()
        XCTAssertTrue(app.staticTexts["nightstandState"].waitForExistence(timeout: 20))
        XCTAssertEqual(app.staticTexts["nightstandState"].label, "Not paired")
        XCTAssertTrue(app.buttons["Pair with Parent"].exists)
        assertNoAttentionAlert(app)
        XCTAssertFalse(app.buttons["Check room sound"].exists)
        app.buttons["Settings"].tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 20))
        XCTAssertFalse(app.buttons["Save alert settings"].exists)
        XCTAssertFalse(app.buttons["Custom alert duration"].exists)
        let durationLabels = ["5 seconds", "10 seconds", "30 seconds", "1 minute", "2 minutes", "3 minutes", "5 minutes", "10 minutes"]
        let thresholdLabels = stride(from: -60, through: -10, by: 5).map { "\($0) dBFS" }
        let snoozeLabels = (1...15).map { $0 == 1 ? "1 minute" : "\($0) minutes" }
        let duration = app.sliders["alertDurationSlider"]
        XCTAssertTrue(duration.waitForExistence(timeout: 20))
        XCTAssertEqual(duration.value as? String, "5 seconds")
        XCTAssertFalse(app.buttons["Check room sound"].exists)
        setSlider(duration, stop: 2, in: durationLabels)
        XCTAssertTrue(app.navigationBars["Settings"].exists)
        app.buttons["Done"].tap()
        app.buttons["Settings"].tap()
        XCTAssertEqual(duration.value as? String, "30 seconds")
        setSlider(duration, stop: 1, in: durationLabels)
        let settingsForm = app.descendants(matching: .any)["settingsForm"]
        func reveal(_ element: XCUIElement) {
            for _ in 0..<12 {
                if element.exists && element.isHittable && element.frame.maxY < settingsForm.frame.maxY - 50 { return }
                scrollDown(in: settingsForm)
            }
        }
        let threshold = app.sliders["soundThresholdSlider"]
        reveal(threshold)
        XCTAssertTrue(threshold.waitForExistence(timeout: 20))
        setSlider(threshold, stop: 3, in: thresholdLabels)
        let snooze = app.sliders["snoozeDurationSlider"]
        reveal(snooze)
        XCTAssertTrue(snooze.waitForExistence(timeout: 20))
        XCTAssertEqual(snooze.value as? String, "5 minutes")
        // 7 minutes was not offered by the old picker.
        setSlider(snooze, stop: 6, in: snoozeLabels)
        // Terminate with Settings still open: saving must happen on selection.
        app.terminate(); app.launch()
        XCTAssertTrue(app.buttons["Settings"].waitForExistence(timeout: 20))
        app.buttons["Settings"].tap()
        XCTAssertTrue(duration.waitForExistence(timeout: 20))
        XCTAssertEqual(duration.value as? String, "10 seconds")
        reveal(threshold)
        XCTAssertEqual(threshold.value as? String, "-45 dBFS")
        reveal(snooze)
        XCTAssertEqual(snooze.value as? String, "7 minutes")
        let diagnostics = app.buttons["Diagnostics & simulation"]
        // A swipe from mid-screen can land on the snooze slider and not scroll.
        for _ in 0..<15 where !(diagnostics.exists && diagnostics.isHittable) { scrollDown(in: settingsForm) }
        XCTAssertTrue(diagnostics.exists); diagnostics.tap()
        XCTAssertTrue(app.navigationBars["Diagnostics"].waitForExistence(timeout: 20))
        let form = app.descendants(matching: .any)["diagnosticsForm"]
        XCTAssertTrue(form.waitForExistence(timeout: 20))
        let remoteTest = app.buttons["diagnosticsSendTestPush"]
        // Disabled controls need not be hittable. Scope scrolling to the active
        // form and use identifiers so the underlying Listener cannot match.
        for _ in 0..<10 { if remoteTest.exists { break }; scrollDown(in: form) }
        XCTAssertTrue(remoteTest.exists)
        XCTAssertFalse(remoteTest.isEnabled)
        let trigger = app.buttons["simulationTriggerThreshold"]
        for _ in 0..<10 { if trigger.exists && trigger.isHittable { break }; scrollDown(in: form) }
        guard trigger.exists && trigger.isHittable else { XCTFail("Simulation threshold control is not visible"); return }
        trigger.tap()
        // Form rows are virtualized. The event count is above the trigger and
        // may have scrolled out of the accessibility tree while finding it.
        for _ in 0..<5 {
            if app.staticTexts["Generated events: 1"].exists { break }
            form.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
                .press(forDuration: 0.05, thenDragTo: form.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.65)))
        }
        XCTAssertTrue(app.staticTexts["Generated events: 1"].waitForExistence(timeout: 20))
    }
    /// Drags a stepped slider's thumb from its current stop to `stop`. `labels`
    /// are the spoken values of every stop; UISlider insets its track by half
    /// the 28-point thumb. adjust(toNormalizedSliderPosition:) and fast drags
    /// overshoot stops about 20–30 points apart, so drag slowly and hold.
    @MainActor private func setSlider(_ slider: XCUIElement, stop: Int, in labels: [String]) {
        func offset(_ index: Int) -> CGVector {
            let width = slider.frame.width
            return CGVector(dx: (14 + (width - 28) * CGFloat(index) / CGFloat(labels.count - 1)) / width, dy: 0.5)
        }
        for _ in 0..<3 {
            guard let current = (slider.value as? String).flatMap(labels.firstIndex(of:)), current != stop else { break }
            slider.coordinate(withNormalizedOffset: offset(current))
                .press(forDuration: 0.1, thenDragTo: slider.coordinate(withNormalizedOffset: offset(stop)),
                       withVelocity: 150, thenHoldForDuration: 0.3)
        }
        XCTAssertEqual(slider.value as? String, labels[stop], slider.debugDescription)
    }
    /// Names the app error. An unsigned build (CODE_SIGNING_ALLOWED=NO) cannot use the
    /// Keychain, so the app reports missing device credentials here.
    @MainActor private func assertNoAttentionAlert(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let alert = app.alerts["Attention needed"]
        guard alert.exists else { return }
        let message = alert.staticTexts.allElementsBoundByIndex.map(\.label).joined(separator: " | ")
        XCTFail("Unexpected \"Attention needed\" alert: \(message). If it reports a missing Keychain entitlement, run UI tests with simulator signing on (no CODE_SIGNING_ALLOWED=NO).", file: file, line: line)
    }
    @MainActor private func scrollDown(in element: XCUIElement) {
        element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8))
            .press(forDuration: 0.05, thenDragTo: element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)))
    }
}
