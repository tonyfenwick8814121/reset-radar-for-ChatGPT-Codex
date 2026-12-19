import Foundation
import XCTest
@testable import ResetRadar

@MainActor
final class RuleNotificationTests: XCTestCase {
    private func makeModel(directory: URL? = nil) -> (MonitorModel, URL) {
        let directory = directory ?? FileManager.default.temporaryDirectory.appendingPathComponent("rr-rules-" + UUID().uuidString)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RuleFeedProtocol.self]
        let model = MonitorModel(store: LocalStore(directory: directory), client: FeedClient(session: URLSession(configuration: config)), scheduler: RecordingScheduler())
        RuleFeedProtocol.posts = []
        RuleFeedProtocol.summary = ""
        RuleFeedProtocol.publication = Date().addingTimeInterval(-120)
        return (model, directory)
    }

    func testOctober20CampaignDeliveryNotifiesOnce() async throws {
        let (model, dir) = makeModel()
        defer { try? FileManager.default.removeItem(at: dir) }
        RuleFeedProtocol.posts = [
            ("2106845241357824205", "Over the next 28 days, each day we’ll either ship one thing that is a clear improvement and relevant for most codex/work users or ship a full reset. Let the improvements begin."),
            ("2112432076767289678", "Day 15/ Nevermind, we're still cooking... and reset. Enjoy. https://t.co/RZ9WhtI802")
        ]
        var completions = 0
        model.onNewCompletedReset = { _ in completions += 1 }
        await model.refresh()
        await model.refresh()
        XCTAssertEqual(completions, 1)
        XCTAssertEqual(model.activeEvent?.state, .announcedComplete)
        XCTAssertEqual(model.activeEvent?.id, "status-2112432076767289678")
        XCTAssertNotNil(model.activeEvent?.completionNotifiedAt)
        XCTAssertNil(model.activeEvent?.countdownAt)
    }

    func testUpgradeBackfillsCampaignCompletionFromCachedOriginalsOnlyOnce() async throws {
        let (model, dir) = makeModel()
        defer { model.stop(); try? FileManager.default.removeItem(at: dir) }
        let now = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) - 120)
        let anchor = AIOriginalPost(FeedItem(id: "1", title: "", body: "Over the next 28 days, each day we’ll either ship one thing that is a clear improvement and relevant for most codex/work users or ship a full reset.", url: URL(string: "https://x.com/thsottiaux/status/1"), publishedAt: now.addingTimeInterval(-15 * 86_400)))!
        let current = FeedItem(id: "20", title: "", body: "Day 15/ Nevermind, we're still cooking... and reset. Enjoy.", url: URL(string: "https://x.com/thsottiaux/status/20"), publishedAt: now)
        let source = FeedSource.defaults.first { $0.id == "codex-reset-json" }!
        var legacy = try XCTUnwrap(AnnouncementClassifier().classify(current, source: source, fetchedAt: now))
        legacy.classifierVersion = 8
        var dismissed = legacy; dismissed.id = "dismissed"; dismissed.state = .dismissed
        var ai = AIReviewState(); ai.posts = [anchor, AIOriginalPost(current)!]
        let store = LocalStore(directory: dir)
        try await store.saveAIReview(ai); try await store.saveEvents([legacy, dismissed])
        var completions = 0; model.onNewCompletedReset = { _ in completions += 1 }
        await model.start().value
        XCTAssertEqual(completions, 1)
        XCTAssertEqual(model.activeEvent?.state, .announcedComplete)
        XCTAssertEqual(model.activeEvent?.firstSeenAt, legacy.firstSeenAt)
        XCTAssertEqual(model.events.first { $0.id == "dismissed" }?.state, .dismissed)
        model.stop()
        let (restarted, _) = makeModel(directory: dir)
        defer { restarted.stop() }
        restarted.onNewCompletedReset = { _ in completions += 1 }
        await restarted.start().value
        XCTAssertEqual(completions, 1)
        XCTAssertNotNil(restarted.activeEvent?.completionNotifiedAt)
    }

    func testDeadlinePreviewCompletesEarlyWithoutCreatingAnotherOpportunity() async throws {
        let (model, dir) = makeModel()
        defer { try? FileManager.default.removeItem(at: dir) }
        RuleFeedProtocol.posts = [("10", "Global reset landing by EOD PST time. Enjoy")]
        var previews = 0
        var completions = 0
        model.onNewActionableEvent = { _ in previews += 1 }
        model.onNewCompletedReset = { _ in completions += 1 }
        await model.refresh()
        XCTAssertTrue(model.activeEvent?.isResetDeadline == true)
        XCTAssertTrue(try XCTUnwrap(model.activeEvent?.targetAt) > RuleFeedProtocol.publication)
        RuleFeedProtocol.posts.append(("11", "Resets all propagated. That will be all."))
        await model.refresh()
        await model.refresh()
        XCTAssertEqual(previews, 1)
        XCTAssertEqual(completions, 1)
        XCTAssertEqual(model.events.count, 1)
        XCTAssertEqual(model.activeEvent?.id, "status-10")
        XCTAssertEqual(model.activeEvent?.state, .announcedComplete)
        XCTAssertNil(model.activeEvent?.countdownAt)
        XCTAssertFalse(model.activeEvent?.isResetDeadline == true)
    }

    func testUpgradeRestoresSavedEODDeadlineSilentlyAndPreservesDismissals() async throws {
        let (model, dir) = makeModel()
        defer { model.stop(); try? FileManager.default.removeItem(at: dir) }
        let published = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) - 120)
        let source = try XCTUnwrap(FeedSource.defaults.first { $0.id == "codex-reset-json" })
        let item = FeedItem(id: "10", title: "", body: "Global reset landing by EOD PST time. Enjoy", url: URL(string: "https://x.com/thsottiaux/status/10"), publishedAt: published)
        var legacy = try XCTUnwrap(AnnouncementClassifier().classify(item, source: source, fetchedAt: published))
        legacy.kind = .lead; legacy.state = .unresolved; legacy.precision = .unknown
        legacy.targetAt = nil; legacy.resetDeadlineZone = nil; legacy.timeMeaning = .unknown
        legacy.classifierVersion = 7
        var dismissed = legacy
        dismissed.id = "dismissed"; dismissed.state = .dismissed
        try await LocalStore(directory: dir).saveEvents([legacy, dismissed])
        var alerts = 0
        model.onNewActionableEvent = { _ in alerts += 1 }
        await model.start().value
        let revised = try XCTUnwrap(model.activeEvent)
        XCTAssertTrue(revised.isResetDeadline)
        XCTAssertEqual(revised.precision, .approximate)
        XCTAssertEqual(revised.firstSeenAt, legacy.firstSeenAt)
        XCTAssertEqual(revised.classifierVersion, AnnouncementClassifier.version)
        XCTAssertEqual(alerts, 0)
        XCTAssertEqual(model.events.first { $0.id == "dismissed" }?.state, .dismissed)
    }

    func testUpgradeRestoresClockDeadlineFromStoredPreviewWithoutAnotherAlert() async throws {
        let (model, dir) = makeModel()
        defer { model.stop(); try? FileManager.default.removeItem(at: dir) }
        let published = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) - 120)
        let text = "OK fine. Reset landing tomorrow by 4pm PST. Merry GPT-6.3 Astra."
        let legacy = ResetEvent(id: "status-10", revision: 1, kind: .lead, confirmedAnnouncement: true,
            state: .unresolved, precision: .unknown, title: "额度重置预告", titleEN: "Quota reset announced",
            products: ["astra"], audience: "unknown",
            evidence: [Evidence(sourceID: "codex-reset-json", itemID: "10", sourceKind: .communityFeed,
                url: URL(string: "https://x.com/thsottiaux/status/10"), publishedAt: published, fetchedAt: published,
                excerpt: text, contentHash: "legacy")], firstSeenAt: published, updatedAt: published,
            classifierVersion: 9, evidenceRank: 3, announcementStage: "preview")
        let store = LocalStore(directory: dir)
        try await store.saveEvents([legacy])
        var alerts = 0
        model.onNewActionableEvent = { _ in alerts += 1 }
        await model.start().value
        let revised = try XCTUnwrap(model.activeEvent)
        XCTAssertEqual(revised.state, .scheduled)
        XCTAssertTrue(revised.isResetDeadline)
        XCTAssertEqual(revised.firstSeenAt, published)
        XCTAssertEqual(revised.revision, legacy.revision)
        let saved = await store.loadEventsResult()
        XCTAssertEqual(saved.value.first?.countdownAt, revised.countdownAt)
        RuleFeedProtocol.publication = published
        RuleFeedProtocol.posts = [("10", text)]
        await model.refresh()
        XCTAssertEqual(model.events.count, 1)
        XCTAssertEqual(model.activeEvent?.countdownAt, revised.countdownAt)
        XCTAssertEqual(alerts, 0)
    }

    func testNewCompletionNotifiesOnceWithoutAnUpcomingCountdown() async throws {
        let (model, dir) = makeModel()
        defer { try? FileManager.default.removeItem(at: dir) }
        RuleFeedProtocol.posts = [("10", "Therefore ... the reset has been processed. Enjoy!")]
        RuleFeedProtocol.summary = "The Codex reset has been processed. Source: https://x.com/thsottiaux/status/10"
        var completions = 0
        var previews = 0
        model.onNewCompletedReset = { _ in completions += 1 }
        model.onNewActionableEvent = { _ in previews += 1 }
        await model.refresh()
        await model.refresh()
        XCTAssertEqual(completions, 1)
        XCTAssertEqual(previews, 0)
        XCTAssertEqual(model.events.count, 1)
        XCTAssertEqual(model.activeEvent?.state, .announcedComplete)
        XCTAssertNil(model.activeEvent?.countdownAt)
        XCTAssertNotNil(model.activeEvent?.completionNotifiedAt)
        let saved = await LocalStore(directory: dir).loadEventsResult()
        XCTAssertNotNil(saved.value.first?.completionNotifiedAt)
    }

    func testEODPreviewAndSplitCompletionNotifyInSeparatePhasesOnlyOnce() async {
        let (model, dir) = makeModel()
        defer { try? FileManager.default.removeItem(at: dir) }
        RuleFeedProtocol.posts = [("10", "Global reset by EOD. May the tokens do good things for you.")]
        var previews = 0
        var completions = 0
        model.onNewActionableEvent = { _ in previews += 1 }
        model.onNewCompletedReset = { _ in completions += 1 }
        await model.refresh()
        await model.refresh()
        XCTAssertEqual(previews, 1)
        XCTAssertEqual(completions, 0)
        RuleFeedProtocol.posts.append(("11", "Put the reset in the bag. All propagated. https://t.co/HGxaD3Zdcj"))
        await model.refresh()
        await model.refresh()
        XCTAssertEqual(previews, 1)
        XCTAssertEqual(completions, 1)
        XCTAssertEqual(model.events.count, 1)
        XCTAssertEqual(model.activeEvent?.state, .announcedComplete)
        XCTAssertNil(model.activeEvent?.countdownAt)
        RuleFeedProtocol.posts.append(("12", "Codex reset. All propagated."))
        await model.refresh()
        XCTAssertEqual(completions, 1)
        XCTAssertEqual(model.events.count, 1)
    }

    func testUpgradeJoinsMissedEODPreviewAndSplitCompletion() async throws {
        let (model, dir) = makeModel()
        defer { model.stop(); try? FileManager.default.removeItem(at: dir) }
        let posts = [("10", "Global reset by EOD."), ("11", "Put the reset in the bag. All propagated.")]
        var legacy: [ResetEvent] = []
        for (id, text) in posts {
            let item = FeedItem(id: id, title: "", body: text, url: URL(string: "https://x.com/thsottiaux/status/\(id)"), publishedAt: RuleFeedProtocol.publication)
            var event = try XCTUnwrap(AnnouncementClassifier().classify(item, source: FeedSource.defaults[0], fetchedAt: RuleFeedProtocol.publication))
            event.kind = .lead
            event.state = .unresolved
            event.confirmedAnnouncement = false
            event.announcementStage = "unverified"
            event.classifierVersion = 6
            event.completedAt = nil
            legacy.append(event)
        }
        try await LocalStore(directory: dir).saveEvents(legacy)
        RuleFeedProtocol.posts = posts
        var previews = 0
        var completions = 0
        model.onNewActionableEvent = { _ in previews += 1 }
        model.onNewCompletedReset = { _ in completions += 1 }
        await model.start().value
        await model.refresh()
        XCTAssertEqual(previews, 0)
        XCTAssertEqual(completions, 1)
        XCTAssertEqual(model.events.count, 1)
        XCTAssertEqual(model.activeEvent?.state, .announcedComplete)
        let receipt = try XCTUnwrap(model.activeEvent?.completionNotifiedAt)
        model.markEvent(try XCTUnwrap(model.activeEvent?.id), as: .dismissed)
        await model.refresh()
        XCTAssertNil(model.activeEvent, "Acknowledging the completion must not reveal its old preview")
        XCTAssertEqual(completions, 1)
        XCTAssertEqual(model.events.first?.completionNotifiedAt, receipt)
    }

    func testCompletionReceiptSurvivesRestart() async {
        let (model, dir) = makeModel()
        defer { try? FileManager.default.removeItem(at: dir) }
        RuleFeedProtocol.posts = [("10", "The Codex reset has been processed.")]
        await model.refresh()
        let (restarted, _) = makeModel(directory: dir)
        defer { restarted.stop() }
        RuleFeedProtocol.posts = [("10", "The Codex reset has been processed.")]
        var completions = 0
        restarted.onNewCompletedReset = { _ in completions += 1 }
        await restarted.start().value
        await restarted.refresh()
        XCTAssertEqual(completions, 0)
        XCTAssertEqual(restarted.activeEvent?.state, .announcedComplete)
        XCTAssertNotNil(restarted.activeEvent?.completionNotifiedAt)
    }

    func testCompletionReceiptAndAliasesSurviveRuleUpgrade() async throws {
        let (model, dir) = makeModel()
        defer { try? FileManager.default.removeItem(at: dir) }
        RuleFeedProtocol.posts = [("10", "We will reset Codex tomorrow."), ("11", "The Codex reset has been processed.")]
        await model.refresh()
        var saved = model.events
        let receipt = try XCTUnwrap(saved.first?.completionNotifiedAt)
        saved[0].classifierVersion = 4
        try await LocalStore(directory: dir).saveEvents(saved)
        let (restarted, _) = makeModel(directory: dir)
        defer { restarted.stop() }
        var completions = 0
        restarted.onNewCompletedReset = { _ in completions += 1 }
        await restarted.start().value
        XCTAssertEqual(completions, 0)
        XCTAssertEqual(restarted.activeEvent?.announcementStage, "completed")
        XCTAssertEqual(restarted.activeEvent?.relatedPostIDs, ["status-11"])
        XCTAssertEqual(restarted.activeEvent?.completionNotifiedAt?.timeIntervalSince1970 ?? 0, receipt.timeIntervalSince1970, accuracy: 1)
    }

    func testOldOrFutureDatedCompletionDoesNotNotify() async {
        for offset in [-172_800.0, 900.0] {
            let (model, dir) = makeModel()
            defer { try? FileManager.default.removeItem(at: dir) }
            RuleFeedProtocol.publication = Date().addingTimeInterval(offset)
            RuleFeedProtocol.posts = [("10", "The Codex reset has been processed.")]
            var completions = 0
            model.onNewCompletedReset = { _ in completions += 1 }
            await model.refresh()
            XCTAssertEqual(completions, 0)
            XCTAssertNil(model.activeEvent)
        }
    }

    func testPreviewCompletionAndPropagationShareOneReceipt() async {
        let (model, dir) = makeModel()
        defer { try? FileManager.default.removeItem(at: dir) }
        RuleFeedProtocol.posts = [("10", "We will reset Codex tomorrow.")]
        var completions = 0
        model.onNewCompletedReset = { _ in completions += 1 }
        await model.refresh()
        RuleFeedProtocol.posts.append(("11", "The Codex reset has been processed."))
        await model.refresh()
        let completedAt = model.activeEvent?.completedAt
        RuleFeedProtocol.posts.append(("12", "Codex reset all propagated. Enjoy."))
        await model.refresh()
        await model.refresh()
        XCTAssertEqual(completions, 1)
        XCTAssertEqual(model.events.count, 1)
        XCTAssertEqual(model.activeEvent?.state, .announcedComplete)
        XCTAssertEqual(model.activeEvent?.completedAt, completedAt)
        XCTAssertNil(model.activeEvent?.countdownAt)
        XCTAssertEqual(Set(model.activeEvent?.relatedPostIDs ?? []), Set(["status-11", "status-12"]))
    }

    func testDismissedPreviewDoesNotReappearAsACompletion() async throws {
        let (model, dir) = makeModel()
        defer { try? FileManager.default.removeItem(at: dir) }
        RuleFeedProtocol.posts = [("10", "We will reset Codex tomorrow.")]
        await model.refresh()
        model.markEvent(try XCTUnwrap(model.activeEvent?.id), as: .dismissed)
        var completions = 0
        model.onNewCompletedReset = { _ in completions += 1 }
        RuleFeedProtocol.posts.append(("11", "The Codex reset has been processed."))
        await model.refresh()
        XCTAssertEqual(completions, 0)
        XCTAssertNil(model.activeEvent)
        XCTAssertEqual(model.events.count, 1)
    }

    func testAcknowledgedCompletionStaysHiddenOnReplay() async throws {
        let (model, dir) = makeModel()
        defer { try? FileManager.default.removeItem(at: dir) }
        RuleFeedProtocol.posts = [("10", "The Codex reset has been processed.")]
        var completions = 0
        model.onNewCompletedReset = { _ in completions += 1 }
        await model.refresh()
        model.markEvent(try XCTUnwrap(model.activeEvent?.id), as: .dismissed)
        await model.refresh()
        RuleFeedProtocol.posts.append(("11", "Codex reset all propagated. Enjoy."))
        await model.refresh()
        XCTAssertEqual(completions, 1)
        XCTAssertNil(model.activeEvent)
        XCTAssertEqual(model.events.count, 1)
    }

    func testIndependentSecondCompletionStillNotifies() async {
        let (model, dir) = makeModel()
        defer { try? FileManager.default.removeItem(at: dir) }
        RuleFeedProtocol.posts = [("10", "The Codex reset has been processed.")]
        var completions = 0
        model.onNewCompletedReset = { _ in completions += 1 }
        await model.refresh()
        RuleFeedProtocol.posts.append(("11", "Another Codex reset has been processed."))
        await model.refresh()
        XCTAssertEqual(completions, 2)
        XCTAssertEqual(model.events.count, 2)
        XCTAssertEqual(model.activeEvent?.id, "status-11")
    }

    func testIndependentCompletionDoesNotCloseAnUpcomingPreview() async throws {
        let (model, dir) = makeModel()
        defer { try? FileManager.default.removeItem(at: dir) }
        RuleFeedProtocol.posts = [("10", "We will reset Codex tomorrow.")]
        await model.refresh()
        RuleFeedProtocol.posts.append(("11", "Another Codex reset has been processed."))
        await model.refresh()
        XCTAssertEqual(model.events.count, 2)
        XCTAssertEqual(model.events.first { $0.id == "status-10" }?.state, .unresolved)
        XCTAssertEqual(model.activeEvent?.state, .announcedComplete)
        model.markEvent(try XCTUnwrap(model.activeEvent?.id), as: .dismissed)
        XCTAssertEqual(model.activeEvent?.id, "status-10")
    }

    func testCompletionReturnsToIdleAfter24Hours() async throws {
        let (model, dir) = makeModel()
        defer { try? FileManager.default.removeItem(at: dir) }
        RuleFeedProtocol.posts = [("10", "The Codex reset has been processed.")]
        await model.refresh()
        let event = try XCTUnwrap(model.activeEvent)
        let publication = try XCTUnwrap(event.completedAt)
        var events = model.events
        XCTAssertTrue(MonitorModel.advanceLifecycle(&events, now: publication.addingTimeInterval(86_400)))
        XCTAssertNil(MonitorModel.selectActiveEvent(events, now: publication.addingTimeInterval(86_400)))
        XCTAssertEqual(events.first?.state, .archived)
        XCTAssertNotNil(events.first?.completionNotifiedAt)
    }

    func testUpgradeBackfillsMissedFreshCompletionOnce() async throws {
        let (model, dir) = makeModel()
        defer { model.stop(); try? FileManager.default.removeItem(at: dir) }
        let published = Date().addingTimeInterval(-120)
        let item = FeedItem(id: "10", title: "", body: "The reset has been processed.", url: URL(string: "https://x.com/thsottiaux/status/10"), publishedAt: published)
        var legacy = try XCTUnwrap(AnnouncementClassifier().classify(item, source: FeedSource.defaults[0], fetchedAt: published))
        legacy.kind = .lead
        legacy.state = .unresolved
        legacy.confirmedAnnouncement = false
        legacy.announcementStage = "unverified"
        legacy.classifierVersion = 4
        legacy.completedAt = nil
        try await LocalStore(directory: dir).saveEvents([legacy])
        var completions = 0
        model.onNewCompletedReset = { _ in completions += 1 }
        await model.start().value
        await model.refresh()
        XCTAssertEqual(completions, 1)
        XCTAssertEqual(model.activeEvent?.state, .announcedComplete)
        XCTAssertNotNil(model.activeEvent?.completionNotifiedAt)
    }

    func testNewPreviewStillAlertsAfterCompletion() async {
        let (model, dir) = makeModel()
        defer { try? FileManager.default.removeItem(at: dir) }
        RuleFeedProtocol.posts = [("10", "The Codex reset has been processed.")]
        await model.refresh()
        RuleFeedProtocol.posts.append(("11", "We will reset Codex again tomorrow."))
        var previews = 0
        model.onNewActionableEvent = { _ in previews += 1 }
        await model.refresh()
        XCTAssertEqual(previews, 1)
        XCTAssertEqual(model.activeEvent?.announcementStage, "preview")
        XCTAssertNil(model.completionNoticeID)
    }

    func testMixedPostNeverClosesItsOwnNewPreviewOnReplay() async {
        let (model, dir) = makeModel()
        defer { try? FileManager.default.removeItem(at: dir) }
        RuleFeedProtocol.posts = [("10", "Codex resets all propagated. We will reset Codex again tomorrow.")]
        var alerts = 0
        model.onNewActionableEvent = { _ in alerts += 1 }
        await model.refresh()
        await model.refresh()
        XCTAssertEqual(alerts, 1)
        XCTAssertEqual(model.activeEvent?.announcementStage, "preview")
        XCTAssertEqual(model.events.filter { $0.state == .announcedComplete }.count, 1)
    }

    func testPreviewAndGrantDistributionAreOneOpportunityWithPhaseUpdates() async {
        let (model, dir) = makeModel()
        defer { try? FileManager.default.removeItem(at: dir) }
        RuleFeedProtocol.posts = [("10", "I promised a reset for Wednesday.")]
        var stages: [String] = []
        model.onNewActionableEvent = { stages.append($0.announcementStage ?? "") }
        await model.refresh()
        RuleFeedProtocol.posts.append(("11", "We are loading a banked reset into all Pro accounts."))
        await model.refresh()
        RuleFeedProtocol.posts.append(("12", "Your banked reset is now available in Codex."))
        await model.refresh()
        await model.refresh()
        XCTAssertEqual(stages, ["preview", "rollingOut", "available"])
        XCTAssertEqual(model.events.count, 1)
        XCTAssertEqual(model.activeEvent?.state, .available)
        // A relay replay of an earlier phase must not downgrade an available grant.
        RuleFeedProtocol.posts = [("10", "I promised a reset for Wednesday.")]
        await model.refresh()
        XCTAssertEqual(stages.count, 3)
        XCTAssertEqual(model.activeEvent?.state, .available)
    }

    func testSummaryCannotSuppressOriginalOrCauseRepeatedAlerts() async {
        let (model, dir) = makeModel()
        defer { try? FileManager.default.removeItem(at: dir) }
        RuleFeedProtocol.posts = [("10", "Codex limits will reset tomorrow.")]
        RuleFeedProtocol.summary = "Codex reset expected tomorrow. Source: https://x.com/thsottiaux/status/10"
        var alerts = 0
        model.onNewActionableEvent = { _ in alerts += 1 }
        await model.refresh()
        await model.refresh()
        XCTAssertEqual(alerts, 1)
        XCTAssertTrue(model.activeEvent?.confirmedAnnouncement == true)
        XCTAssertEqual(model.activeEvent?.evidenceRank, 3)
    }

    func testFutureGrantAnnouncesNowWithoutPretendingItHasArrived() async {
        let (model, dir) = makeModel()
        defer { try? FileManager.default.removeItem(at: dir) }
        let target = ISO8601DateFormatter().string(from: Date().addingTimeInterval(7200))
        RuleFeedProtocol.posts = [("10", "We will give Codex users a banked reset at \(target).")]
        var alerts = 0
        model.onNewActionableEvent = { _ in alerts += 1 }
        await model.refresh()
        await model.refresh()
        XCTAssertEqual(alerts, 1)
        XCTAssertEqual(model.activeEvent?.state, .unresolved)
        XCTAssertEqual(model.activeEvent?.announcementStage, "preview")
        XCTAssertNil(model.activeEvent?.expiresAt)
    }

    func testUpgradeReclassifiesOldFalseGrantSilentlyAndPreservesDismissal() async throws {
        let (model, dir) = makeModel()
        defer { model.stop(); try? FileManager.default.removeItem(at: dir) }
        let now = Date()
        let text = "No new banked reset for Codex users."
        var legacy = ResetEvent(id: "status-10", revision: 1, kind: .bankedResetGrant,
            state: .available, precision: .unknown, title: "Reset", titleEN: "Reset",
            products: ["codex"], audience: "all",
            evidence: [Evidence(sourceID: "codex-reset-json", itemID: "10", sourceKind: .communityFeed,
                url: URL(string: "https://x.com/thsottiaux/status/10"), publishedAt: now, fetchedAt: now, excerpt: text, contentHash: "legacy")],
            firstSeenAt: now, updatedAt: now)
        var dismissed = legacy
        dismissed.id = "dismissed"
        dismissed.state = .dismissed
        legacy.confirmedAnnouncement = false
        try await LocalStore(directory: dir).saveEvents([legacy, dismissed])
        var alerts = 0
        model.onNewActionableEvent = { _ in alerts += 1 }
        await model.start().value
        XCTAssertEqual(alerts, 0)
        XCTAssertNil(model.activeEvent)
        XCTAssertEqual(model.events.first { $0.id == "dismissed" }?.state, .dismissed)
    }

    func testNewMetadataSurvivesPersistence() throws {
        let now = Date()
        let item = FeedItem(id: "10", title: "", body: "More resets coming next week.", url: URL(string: "https://x.com/thsottiaux/status/10"), publishedAt: now)
        let event = try XCTUnwrap(AnnouncementClassifier().classify(item, source: FeedSource.defaults[0], fetchedAt: now))
        let decoded = try JSONDecoder().decode(ResetEvent.self, from: JSONEncoder().encode(event))
        XCTAssertEqual(decoded, event)
        XCTAssertNotNil(decoded.reviewUntil)
    }

    func testUpgradeRestoresCountdownForSavedPreviewWithoutNewDiscovery() async throws {
        let (model, dir) = makeModel()
        defer { model.stop(); try? FileManager.default.removeItem(at: dir) }
        let published = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) - 120)
        let text = "Global reset landing tomorrow 10am PST for all paid ChatGPT accounts."
        let source = try XCTUnwrap(FeedSource.defaults.first { $0.id == "codex-reset-json" })
        let item = FeedItem(id: "10", title: "", body: text, url: URL(string: "https://x.com/thsottiaux/status/10"), publishedAt: published)
        var legacy = try XCTUnwrap(AnnouncementClassifier().classify(item, source: source, fetchedAt: published))
        legacy.kind = .lead
        legacy.state = .unresolved
        legacy.precision = .unknown
        legacy.targetAt = nil
        legacy.timeMeaning = .unknown
        legacy.classifierVersion = 3
        var dismissed = legacy
        dismissed.id = "dismissed"
        dismissed.state = .dismissed
        try await LocalStore(directory: dir).saveEvents([legacy, dismissed])
        var alerts = 0
        model.onNewActionableEvent = { _ in alerts += 1 }
        await model.start().value
        let revised = try XCTUnwrap(model.activeEvent)
        XCTAssertEqual(revised.kind, .automaticReset)
        XCTAssertEqual(revised.state, .scheduled)
        XCTAssertNotNil(revised.countdownAt)
        XCTAssertEqual(revised.firstSeenAt, legacy.firstSeenAt)
        XCTAssertEqual(revised.classifierVersion, AnnouncementClassifier.version)
        XCTAssertEqual(alerts, 0)
        XCTAssertEqual(model.events.first { $0.id == "dismissed" }?.state, .dismissed)
    }

    func testSeparateCancellationPostClearsFutureReset() async {
        let (model, dir) = makeModel()
        defer { try? FileManager.default.removeItem(at: dir) }
        let target = ISO8601DateFormatter().string(from: Date().addingTimeInterval(7200))
        RuleFeedProtocol.posts = [("10", "Codex limits will reset at \(target).")]
        var alerts = 0
        model.onNewActionableEvent = { _ in alerts += 1 }
        await model.refresh()
        XCTAssertNotNil(model.activeEvent)
        RuleFeedProtocol.posts.append(("11", "The Codex reset is cancelled."))
        await model.refresh()
        XCTAssertEqual(alerts, 1)
        XCTAssertNil(model.activeEvent)
    }

    func testSeparateCancellationPostClearsGrantPreview() async {
        let (model, dir) = makeModel()
        defer { try? FileManager.default.removeItem(at: dir) }
        RuleFeedProtocol.posts = [("10", "Codex users will receive a banked reset tomorrow.")]
        await model.refresh()
        XCTAssertNotNil(model.activeEvent)
        RuleFeedProtocol.posts.append(("11", "The banked reset for Codex is cancelled."))
        await model.refresh()
        XCTAssertNil(model.activeEvent)
    }
}

private final class RuleFeedProtocol: URLProtocol {
    static var posts: [(String, String)] = []
    static var summary = ""
    static var publication = Date().addingTimeInterval(-120)
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let data: Data
        if request.url?.path == "/api/feed" {
            let tweets = Self.posts.enumerated().map { index, entry in
                ["id": entry.0, "url": "https://x.com/thsottiaux/status/\(entry.0)", "text": entry.1,
                 "at": ISO8601DateFormatter().string(from: Self.publication.addingTimeInterval(Double(index)))]
            }
            data = try! JSONSerialization.data(withJSONObject: ["stale": false, "tweets": tweets])
        } else {
            let item = request.url?.host == "codex-reset.com" && !Self.summary.isEmpty
                ? "<item><guid>summary</guid><title>Codex reset</title><description>\(Self.summary)</description></item>" : ""
            data = Data("<rss><channel>\(item)</channel></rss>".utf8)
        }
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
