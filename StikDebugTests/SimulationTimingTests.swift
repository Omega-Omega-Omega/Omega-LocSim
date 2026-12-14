import CoreLocation
import XCTest
@testable import StikDebug

@MainActor
final class SimulationTimingTests: XCTestCase {
    private func route(dwell: Double = 0) -> PlannedRoute {
        let stops = [
            SimulationStop(title: "Start", coordinate: .init(latitude: 33, longitude: -112)),
            SimulationStop(title: "Coffee", coordinate: .init(latitude: 33.000001, longitude: -112), dwellSeconds: dwell),
            SimulationStop(title: "Finish", coordinate: .init(latitude: 33.00001, longitude: -112), dwellSeconds: 60)
        ]
        let geometry = RouteGeometry(stops.map(\.coordinate))
        return PlannedRoute(coordinates: stops.map(\.coordinate), stopDistances: Array(geometry.distances.dropFirst()), stops: stops)
    }

    private func waitUntil(_ predicate: @MainActor () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 2
        while !predicate(), ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(predicate(), "Timed out waiting for playback")
        if !predicate() { throw CancellationError() }
    }

    func testETAIncludesIntermediateDwellAndStableRedLightsButNotFinalHold() {
        var planned = route(dwell: 30)
        planned.trafficLights = [.init(distance: 0.05, delaySeconds: 5), .init(distance: 0.07, delaySeconds: 0)]
        XCTAssertEqual(planned.plannedDelaySeconds, 35)
        XCTAssertEqual(planned.duration(atSpeed: 10), planned.distance / 10 + 35, accuracy: 0.0001)
        XCTAssertEqual(planned.duration(atSpeed: 20), planned.distance / 20 + 35, accuracy: 0.0001)
        let date = Date(timeIntervalSince1970: 1_000)
        planned.departureDate = date.addingTimeInterval(120)
        XCTAssertEqual(planned.waitingUntilDeparture(at: date), 120)
        XCTAssertEqual(planned.waitingUntilDeparture(at: date.addingTimeInterval(121)), 0)
        XCTAssertEqual(planned.trafficLights.map(\.delaySeconds), [5, 0], "ETA calculations must not reroll lights")
    }

    func testScheduledDepartureHoldsAndPauseFreezesThenSkipStartsMovement() async throws {
        var accepted: [CLLocationCoordinate2D?] = []
        let session = LocationSimulationSession(tickInterval: 0.01, holdInterval: 0.02, sender: { accepted.append($0); return 0 })
        defer { session.stop() }
        var planned = route()
        planned.departureDate = Date().addingTimeInterval(30)
        let applied = await session.play(planned)
        XCTAssertTrue(applied)
        try await waitUntil { session.playbackState == .playing && accepted.count > 1 }
        XCTAssertEqual(session.currentWait?.kind, .departure)
        XCTAssertEqual(session.traveled, 0)
        _ = await session.pauseAndWait()
        let pausedSeconds = session.currentWait!.remainingSeconds
        try await Task.sleep(for: .milliseconds(90))
        XCTAssertEqual(session.currentWait!.remainingSeconds, pausedSeconds)
        session.resumePlayback()
        try await waitUntil { session.currentWait!.remainingSeconds < pausedSeconds - 0.02 }
        session.skipCurrentWait()
        try await waitUntil { session.traveled > 0 }
        XCTAssertNil(session.currentWait)
    }

    func testHighSpeedCannotLeapOverStopAndSkipContinuesWithoutWaitingAgain() async throws {
        let session = LocationSimulationSession(tickInterval: 0.01, holdInterval: 1, sender: { _ in 0 })
        defer { session.stop() }
        let planned = route(dwell: 30)
        session.speedMetersPerSecond = 1_000
        let applied = await session.play(planned)
        XCTAssertTrue(applied)
        try await waitUntil { session.currentWait?.kind == .stop(title: "Coffee") }
        XCTAssertEqual(session.traveled, planned.stopDistances[0], accuracy: 0.000001)
        XCTAssertEqual(session.coordinate!.latitude, planned.stops[1].coordinate.latitude, accuracy: 0.00000001)
        XCTAssertGreaterThan(session.remainingDuration, 29)
        session.skipCurrentWait()
        try await waitUntil { session.playbackState == .arrived }
        XCTAssertNil(session.currentWait)
        XCTAssertEqual(session.remainingDuration, 0)
        XCTAssertEqual(session.remainingDistance, 0)
    }

    func testColocatedRedLightAndStopRunOnceInOrderAndPausedSkipDoesNotMove() async throws {
        let session = LocationSimulationSession(tickInterval: 0.01, holdInterval: 1, sender: { _ in 0 })
        defer { session.stop() }
        var planned = route(dwell: 30)
        planned.trafficLights = [.init(distance: planned.stopDistances[0], delaySeconds: 90)]
        session.speedMetersPerSecond = 1_000
        let applied = await session.play(planned)
        XCTAssertTrue(applied)
        try await waitUntil { session.currentWait?.kind == .trafficLight }
        XCTAssertGreaterThan(session.remainingDuration, 119)
        session.pausePlayback()
        let held = session.traveled
        session.skipCurrentWait()
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(session.playbackState, .paused)
        XCTAssertEqual(session.traveled, held)
        session.resumePlayback()
        try await waitUntil { session.currentWait?.kind == .stop(title: "Coffee") }
        XCTAssertLessThan(session.remainingDuration, 31)
        session.skipCurrentWait()
        try await waitUntil { session.playbackState == .arrived }
    }

    func testWaitStartsOnlyAfterDeviceAcceptsStopAndPauseCannotLoseIt() async throws {
        var gate: CheckedContinuation<Int32, Never>?
        var calls = 0
        let session = LocationSimulationSession(tickInterval: 0.01, holdInterval: 1, sender: { _ in
            calls += 1
            if calls == 2 { return await withCheckedContinuation { gate = $0 } }
            return 0
        })
        defer { gate?.resume(returning: 0); session.stop() }
        session.speedMetersPerSecond = 1_000
        let applied = await session.play(route(dwell: 30))
        XCTAssertTrue(applied)
        try await waitUntil { gate != nil }
        XCTAssertNil(session.currentWait)
        XCTAssertEqual(session.traveled, 0)
        session.pausePlayback()
        gate?.resume(returning: 0); gate = nil
        try await waitUntil { session.currentWait != nil }
        XCTAssertEqual(session.playbackState, .paused)
        XCTAssertEqual(session.currentWait?.kind, .stop(title: "Coffee"))
        XCTAssertEqual(session.currentWait?.remainingSeconds, 30)
    }

    func testFailedStopTransmissionDoesNotStartItsWait() async throws {
        var calls = 0
        let session = LocationSimulationSession(tickInterval: 0.01, holdInterval: 1, sender: { _ in
            calls += 1
            return calls == 1 ? 0 : -1
        })
        defer { session.stop() }
        session.speedMetersPerSecond = 1_000
        let applied = await session.play(route(dwell: 30))
        XCTAssertTrue(applied)
        try await waitUntil { session.playbackError != nil }
        XCTAssertNil(session.currentWait)
        XCTAssertEqual(session.traveled, 0)
        XCTAssertEqual(session.playbackState, .paused)
        XCTAssertGreaterThan(session.remainingDuration, 30)
    }

    func testElapsedWaitDoesNotTurnIntoMovementAndWallClockChangeDoesNotAlterWait() async throws {
        var clock = 100.0
        var date = Date(timeIntervalSince1970: 1_000)
        let session = LocationSimulationSession(tickInterval: 0.01, holdInterval: 1, monotonicNow: { clock }, wallNow: { date }, sender: { _ in 0 })
        defer { session.stop() }
        var planned = route()
        planned.departureDate = date.addingTimeInterval(10)
        let applied = await session.play(planned)
        XCTAssertTrue(applied)
        try await waitUntil { session.playbackState == .playing }
        date = date.addingTimeInterval(3_600)
        clock += 9
        try await waitUntil { session.currentWait?.remainingSeconds == 1 }
        XCTAssertEqual(session.traveled, 0)
        clock += 10
        try await waitUntil { session.currentWait == nil }
        XCTAssertEqual(session.traveled, 0, "Expired scheduling time must not jump the route")
    }

    func testEndAndRestoreClearPendingWaits() async throws {
        let session = LocationSimulationSession(tickInterval: 0.01, holdInterval: 0.02, sender: { _ in 0 })
        defer { session.stop() }
        var planned = route(dwell: 30)
        planned.departureDate = Date().addingTimeInterval(30)
        var applied = await session.play(planned)
        XCTAssertTrue(applied)
        XCTAssertNotNil(session.currentWait)
        await session.endPlayback()
        XCTAssertNil(session.currentWait)
        XCTAssertNil(session.plannedRoute)
        XCTAssertTrue(session.isActive)
        applied = await session.play(planned)
        XCTAssertTrue(applied)
        await session.restoreRealLocation()
        XCTAssertNil(session.currentWait)
        XCTAssertNil(session.plannedRoute)
        XCTAssertFalse(session.isActive)
    }

    func testRoadProfileIntegratesTimeAcrossBoundariesAndFallbackGaps() {
        let profile = RouteSpeedProfile(segments: [
            .init(startDistance: 0, endDistance: 100, metersPerSecond: 10),
            .init(startDistance: 100, endDistance: 200, metersPerSecond: 20)
        ], length: 300)
        XCTAssertEqual(profile.duration(from: 0, to: 300, fallbackSpeed: 5), 35)
        XCTAssertEqual(profile.advance(from: 50, seconds: 7, upTo: 300, fallbackSpeed: 5), 140)
        XCTAssertEqual(profile.advance(from: 50, seconds: 100, upTo: 150, fallbackSpeed: 5), 150)
        XCTAssertEqual(profile.speed(at: 100, fallbackSpeed: 5), 20)
        XCTAssertEqual(profile.speed(at: 250, fallbackSpeed: 5), 5)
        var planned = route()
        planned.speedSegments = [.init(startDistance: 0, endDistance: planned.distance, metersPerSecond: 25)]
        XCTAssertEqual(planned.duration(atSpeed: 10), planned.distance / 25, accuracy: 0.00001)
        XCTAssertEqual(planned.duration(atSpeed: 10, useRoadSpeeds: false), planned.distance / 10, accuracy: 0.00001)
    }

    func testIndexedProfileMatchesIndependentIntegrationOverLongRoutesAndCaps() {
        // Thousands of short segments with gaps, in reverse order.
        let pieces = (0..<2_000).map { index -> RouteSpeedSegment in
            let start = Double(index * 50)
            return .init(startDistance: start, endDistance: start + 30, metersPerSecond: Double(5 + index % 26))
        }
        let profile = RouteSpeedProfile(segments: pieces.reversed(), length: 100_000)
        for (start, end) in [(0.0, 100_000.0), (23, 81_731), (38, 49), (78_200, 78_225), (99_950, 100_000)] {
            for multiplier in [1.0, 2.5, 100.0] {
                var expected = 0.0, gap = end - start
                for segment in pieces {
                    let overlap = max(0, min(end, segment.endDistance) - max(start, segment.startDistance))
                    gap -= overlap
                    expected += overlap / min(50, segment.metersPerSecond * multiplier)
                }
                expected += gap / min(50, 12 * multiplier)
                let actual = profile.duration(from: start, to: end, fallbackSpeed: 12,
                                              multiplier: multiplier, maximumSpeed: 50)
                XCTAssertEqual(actual, expected, accuracy: 1e-7)
                XCTAssertEqual(profile.advance(from: start, seconds: actual, upTo: 100_000, fallbackSpeed: 12,
                                               multiplier: multiplier, maximumSpeed: 50), end, accuracy: 1e-6)
            }
        }
    }

    func testArriveByUsesClosedFormWhenNoRoadExceedsSimulationCeiling() {
        var probes = 0
        let plan = ArrivalTimingPlan(availableSeconds: 90, fixedWaitSeconds: 10,
                                     redLightSeconds: [30, 40]) { multiplier in
            probes += 1
            return 120 / multiplier
        }
        XCTAssertTrue(plan.isFeasible)
        XCTAssertEqual(plan.speedMultiplier, 1.5, accuracy: 1e-9)
        XCTAssertEqual(plan.skippedLightIndices, [0, 1])
        XCTAssertEqual(probes, 2)
    }

    func testArriveByDoesNotSkipAnotherLightForAnAlreadyElapsedMovementTick() async throws {
        let interval = 0.2
        let session = LocationSimulationSession(tickInterval: interval, sender: { _ in 0 })
        defer { session.stop() }
        session.speedMetersPerSecond = 1
        var planned = route()
        planned.trafficLights = [.init(distance: 0.95, delaySeconds: 5)]
        // Enough time for the full red, one tick of reserve and a 100 ms margin.
        planned.arrivalDate = Date().addingTimeInterval(planned.distance + 5 + interval + 0.1)
        let applied = await session.play(planned)
        XCTAssertTrue(applied)
        try await waitUntil { session.traveled > 0 }
        XCTAssertEqual(session.arrivalAdjustment?.skippedTrafficLightCount, 0)
        XCTAssertEqual(try XCTUnwrap(session.nextRedLightDistance), 0.95 - session.traveled, accuracy: 1e-8)
    }

    func testShiftedRoadBatchDoesNotReplayCurrentRedAndDisplaysOnlyUnservedLights() async throws {
        let session = LocationSimulationSession(tickInterval: 0.01, sender: { _ in 0 })
        defer { session.stop() }
        session.speedMetersPerSecond = 100
        var planned = route()
        planned.trafficLights = [.init(distance: 0.1, delaySeconds: 60)]
        let applied = await session.play(planned)
        XCTAssertTrue(applied)
        try await waitUntil { session.currentWait?.kind == .trafficLight }
        _ = await session.pauseAndWait()
        XCTAssertEqual(session.nextRedLightDistance, 0)
        let wait = try XCTUnwrap(session.currentWait)
        let held = session.traveled
        // A new provider projection moved this intersection slightly forward.
        planned.trafficLights = [.init(distance: 0.2, delaySeconds: 60, sourceNode: 75, sourceVisit: 1),
                                 .init(distance: 0.8, delaySeconds: 5, sourceNode: 83, sourceVisit: 0)]
        planned.speedSegments = [.init(startDistance: 0, endDistance: 0.6, metersPerSecond: 30, isEstimated: true)]
        XCTAssertTrue(session.applyRoadMetadata(planned))
        XCTAssertEqual(session.currentWait, wait)
        XCTAssertEqual(session.currentRoadSegment, planned.speedSegments.first)
        XCTAssertEqual(session.plannedRoute?.trafficLights.first?.sourceNode, 75)
        XCTAssertEqual(session.plannedRoute?.trafficLights.first?.sourceVisit, 1)
        session.skipCurrentWait()
        XCTAssertEqual(try XCTUnwrap(session.nextRedLightDistance), 0.8 - held, accuracy: 1e-8)
        XCTAssertEqual(session.remainingDuration, (0.6 - held) / 30 + (planned.distance - 0.6) / 100 + 5, accuracy: 1e-6)
        session.resumePlayback()
        try await waitUntil { session.currentWait?.kind == .trafficLight }
        XCTAssertEqual(session.traveled, 0.8, accuracy: 1e-8)
        XCTAssertNil(session.currentRoadSegment)
        session.skipCurrentWait()
        XCTAssertNil(session.nextRedLightDistance)
        try await waitUntil { session.playbackState == .arrived }
    }

    func testLiveRedLightSummaryTracksCountdownSkipDeadlineAndRestore() async throws {
        var clock = 100.0
        let now = Date(timeIntervalSince1970: 1_000)
        let session = LocationSimulationSession(tickInterval: 0.01, monotonicNow: { clock },
                                                wallNow: { now }, sender: { _ in 0 })
        defer { session.stop() }
        var planned = route()
        planned.trafficLights = [.init(distance: 0, delaySeconds: 30), .init(distance: 0.3, delaySeconds: 0),
                                 .init(distance: 0.5, delaySeconds: 5), .init(distance: 1, delaySeconds: 45)]
        let applied = await session.play(planned)
        XCTAssertTrue(applied)
        XCTAssertEqual(session.plannedRedLights.map(\.delaySeconds), [30, 5, 45])
        try await waitUntil { session.currentWait?.kind == .trafficLight }
        clock += 6
        try await waitUntil { session.currentWait?.remainingSeconds == 24 }
        XCTAssertEqual(session.plannedRedLights.map(\.delaySeconds), [24, 5, 45])
        XCTAssertEqual(session.plannedRedLights.first?.id, planned.trafficLights.first?.id)
        session.pausePlayback()
        session.skipCurrentWait()
        XCTAssertEqual(session.plannedRedLights.map(\.delaySeconds), [5, 45])
        session.updateArrivalDate(now.addingTimeInterval(10))
        XCTAssertEqual(session.plannedRedLights.map(\.delaySeconds), [5])
        XCTAssertEqual(session.plannedRedLights.first?.distance, 0.5)
        XCTAssertEqual(session.arrivalAdjustment?.skippedTrafficLightCount, 1)
        session.updateArrivalDate(nil)
        planned.trafficLights.append(.init(distance: 0.7, delaySeconds: 25))
        XCTAssertTrue(session.applyRoadMetadata(planned))
        XCTAssertEqual(session.plannedRedLights.map(\.delaySeconds), [5, 25])
        await session.restoreRealLocation()
        XCTAssertTrue(session.plannedRedLights.isEmpty)
    }

    func testLateMetadataPreservesCurrentDwellAndIgnoresPastLightsAndStaleRoute() async throws {
        let session = LocationSimulationSession(tickInterval: 0.01, holdInterval: 1, sender: { _ in 0 })
        defer { session.stop() }
        var planned = route(dwell: 30)
        session.speedMetersPerSecond = 1_000
        let applied = await session.play(planned)
        XCTAssertTrue(applied)
        try await waitUntil { session.currentWait?.kind == .stop(title: "Coffee") }
        session.pausePlayback()
        let held = session.traveled
        let remainingWait = session.currentWait!.remainingSeconds
        planned.trafficLights = [.init(distance: 0.01, delaySeconds: 90), .init(distance: held + 0.1, delaySeconds: 5)]
        planned.speedSegments = [.init(startDistance: 0, endDistance: planned.distance, metersPerSecond: 10)]
        XCTAssertTrue(session.applyRoadMetadata(planned))
        XCTAssertEqual(session.traveled, held)
        XCTAssertEqual(session.currentWait?.remainingSeconds, remainingWait)
        XCTAssertEqual(session.effectiveSpeedMetersPerSecond, 10)
        XCTAssertEqual(session.remainingDuration, (planned.distance - held) / 10 + remainingWait + 5, accuracy: 0.000001)
        XCTAssertTrue(session.applyRoadMetadata(planned), "Reapplying metadata must not duplicate delays")
        XCTAssertEqual(session.remainingDuration, (planned.distance - held) / 10 + remainingWait + 5, accuracy: 0.000001)
        XCTAssertFalse(session.applyRoadMetadata(route()), "A stale route cannot replace metadata")
        session.useRoadSpeeds = false
        XCTAssertEqual(session.effectiveSpeedMetersPerSecond, 1_000)
        XCTAssertEqual(session.remainingDuration, (planned.distance - held) / 1_000 + remainingWait + 5, accuracy: 0.000001)
        session.skipCurrentWait()
        session.resumePlayback()
        try await waitUntil { session.currentWait?.kind == .trafficLight }
        XCTAssertEqual(session.traveled, held + 0.1, accuracy: 0.000001)
        session.skipCurrentWait()
        try await waitUntil { session.playbackState == .arrived }
    }

    func testMetadataDuringInFlightUpdateDoesNotMoveBackToNewlyDiscoveredLight() async throws {
        var gate: CheckedContinuation<Int32, Never>?
        var calls = 0
        let session = LocationSimulationSession(tickInterval: 0.01, holdInterval: 1, sender: { _ in
            calls += 1
            if calls == 2 { return await withCheckedContinuation { gate = $0 } }
            return 0
        })
        defer { gate?.resume(returning: 0); session.stop() }
        var planned = route()
        session.speedMetersPerSecond = 10
        let applied = await session.play(planned)
        XCTAssertTrue(applied)
        try await waitUntil { gate != nil }
        planned.trafficLights = [.init(distance: 0.01, delaySeconds: 90)]
        XCTAssertTrue(session.applyRoadMetadata(planned))
        gate?.resume(returning: 0); gate = nil
        try await waitUntil { session.traveled > 0 }
        session.pausePlayback()
        XCTAssertNil(session.currentWait)
        XCTAssertLessThan(session.remainingDuration, 1)
    }

    func testFailedRefreshDuringScheduledWaitPausesCountdownAndReportsError() async throws {
        var calls = 0
        let session = LocationSimulationSession(tickInterval: 0.01, holdInterval: 0.02, sender: { _ in
            calls += 1
            return calls == 1 ? 0 : -1
        })
        defer { session.stop() }
        var planned = route()
        planned.departureDate = Date().addingTimeInterval(30)
        let applied = await session.play(planned)
        XCTAssertTrue(applied)
        try await waitUntil { session.playbackError != nil }
        XCTAssertEqual(session.playbackState, .paused)
        XCTAssertTrue(session.isActive)
        let remaining = session.currentWait!.remainingSeconds
        try await Task.sleep(for: .milliseconds(70))
        XCTAssertEqual(session.currentWait!.remainingSeconds, remaining)
        XCTAssertEqual(session.traveled, 0)
    }

    func testMetadataDuringRejectedUpdateRetainsUncrossedRedLightForResume() async throws {
        var gate: CheckedContinuation<Int32, Never>?
        var calls = 0
        let session = LocationSimulationSession(tickInterval: 0.01, holdInterval: 1, sender: { _ in
            calls += 1
            if calls == 2 { return await withCheckedContinuation { gate = $0 } }
            return 0
        })
        defer { gate?.resume(returning: 0); session.stop() }
        var planned = route()
        session.speedMetersPerSecond = 10
        let applied = await session.play(planned)
        XCTAssertTrue(applied)
        try await waitUntil { gate != nil }
        planned.trafficLights = [.init(distance: 0.01, delaySeconds: 90)]
        XCTAssertTrue(session.applyRoadMetadata(planned))
        gate?.resume(returning: -1); gate = nil
        try await waitUntil { session.playbackError != nil }
        XCTAssertEqual(session.traveled, 0)
        XCTAssertGreaterThan(session.remainingDuration, 90)
        session.resumePlayback()
        try await waitUntil { session.currentWait?.kind == .trafficLight }
        XCTAssertEqual(session.traveled, 0.01, accuracy: 0.000001)
    }

    func testEditingScheduledRoutePreservesPausedDepartureCountdown() async throws {
        let session = LocationSimulationSession(tickInterval: 0.01, holdInterval: 1, sender: { _ in 0 })
        defer { session.stop() }
        var planned = route()
        planned.departureDate = Date().addingTimeInterval(30)
        let applied = await session.play(planned)
        XCTAssertTrue(applied)
        _ = await session.pauseAndWait()
        let remaining = session.currentWait!.remainingSeconds
        try await Task.sleep(for: .milliseconds(40))
        let replacement = route()
        let edited = await session.play(replacement, preservingCurrentWait: true)
        XCTAssertTrue(edited)
        XCTAssertEqual(session.currentWait?.kind, .departure)
        XCTAssertEqual(session.currentWait!.remainingSeconds, remaining, accuracy: 0.02)
        XCTAssertEqual(session.traveled, 0)
        XCTAssertEqual(session.plannedRoute?.id, replacement.id)
    }

    func testEditingDuringVisitPreservesRemainingVisitWithoutDuplicatingStartDwell() async throws {
        let session = LocationSimulationSession(tickInterval: 0.01, holdInterval: 1, sender: { _ in 0 })
        defer { session.stop() }
        session.speedMetersPerSecond = 1_000
        let planned = route(dwell: 30)
        let applied = await session.play(planned)
        XCTAssertTrue(applied)
        try await waitUntil { session.currentWait?.kind == .stop(title: "Coffee") }
        _ = await session.pauseAndWait()
        let remaining = session.currentWait!.remainingSeconds
        let stops = Array(planned.stops.dropFirst())
        let replacement = PlannedRoute(coordinates: stops.map(\.coordinate), stopDistances: [RouteGeometry(stops.map(\.coordinate)).length], stops: stops)
        let edited = await session.play(replacement, preservingCurrentWait: true)
        XCTAssertTrue(edited)
        XCTAssertEqual(session.currentWait?.kind, .stop(title: "Coffee"))
        XCTAssertEqual(session.currentWait!.remainingSeconds, remaining, accuracy: 0.02)
        XCTAssertLessThan(session.remainingDuration, 31, "The anchor must not create a duplicate visit.")
        session.skipCurrentWait()
        try await waitUntil { session.playbackState == .arrived }
    }
    func testArrivalPlanSkipsMinimumNumberOfLightsBeforeIncreasingSpeed() {
        let travel: (Double) -> Double = { 100 / min(5, $0) }
        let noChange = ArrivalTimingPlan(availableSeconds: 205, fixedWaitSeconds: 10,
            redLightSeconds: [5, 30, 60], travelDuration: travel)
        XCTAssertTrue(noChange.skippedLightIndices.isEmpty)
        XCTAssertEqual(noChange.speedMultiplier, 1)
        let small = ArrivalTimingPlan(availableSeconds: 200, fixedWaitSeconds: 10,
            redLightSeconds: [5, 30, 60], travelDuration: travel)
        XCTAssertEqual(small.skippedLightIndices, [2], "One long red is enough; preserve the others")
        XCTAssertEqual(small.speedMultiplier, 1)
        let medium = ArrivalTimingPlan(availableSeconds: 125, fixedWaitSeconds: 10,
            redLightSeconds: [5, 30, 60], travelDuration: travel)
        XCTAssertEqual(medium.skippedLightIndices, [1, 2])
        XCTAssertEqual(medium.speedMultiplier, 1)
        let short = ArrivalTimingPlan(availableSeconds: 60, fixedWaitSeconds: 10,
            redLightSeconds: [5, 30, 60], travelDuration: travel)
        XCTAssertEqual(short.skippedLightIndices, [0, 1, 2])
        XCTAssertEqual(short.speedMultiplier, 2, accuracy: 0.00001)
        XCTAssertTrue(short.isFeasible)
    }

    func testArrivalPlanReportsImpossibleWaitsAndSpeedWithoutInfinity() {
        let travel: (Double) -> Double = { 100 / min(5, $0) }
        for budget in [0.0, -1, 10, 29, .nan, .infinity] {
            let plan = ArrivalTimingPlan(availableSeconds: budget, fixedWaitSeconds: 10,
                redLightSeconds: [30], travelDuration: travel)
            XCTAssertFalse(plan.isFeasible)
            XCTAssertTrue(plan.speedMultiplier.isFinite)
            XCTAssertEqual(plan.skippedLightIndices, [0])
        }
        let exact = ArrivalTimingPlan(availableSeconds: 30, fixedWaitSeconds: 10,
            redLightSeconds: [], travelDuration: travel)
        XCTAssertTrue(exact.isFeasible)
    }

    func testAdjustedProfileRespectsPerSegmentCapAndSameETAIntegration() {
        let profile = RouteSpeedProfile(segments: [
            .init(startDistance: 0, endDistance: 100, metersPerSecond: 10),
            .init(startDistance: 100, endDistance: 300, metersPerSecond: 100)
        ], length: 300)
        let duration = profile.duration(from: 0, to: 300, fallbackSpeed: 10, multiplier: 2, maximumSpeed: 100)
        XCTAssertEqual(duration, 7, accuracy: 0.00001)
        XCTAssertEqual(profile.advance(from: 0, seconds: duration, upTo: 300,
            fallbackSpeed: 10, multiplier: 2, maximumSpeed: 100), 300, accuracy: 0.00001)
    }

    func testLiveArrivalRetargetPreservesPauseAndDwellThenRecoversWithLaterDeadline() async throws {
        var now = Date(timeIntervalSince1970: 10_000)
        let session = LocationSimulationSession(tickInterval: 0.01, holdInterval: 1,
            wallNow: { now }, sender: { _ in 0 })
        defer { session.stop() }
        session.speedMetersPerSecond = 1_000
        var planned = route(dwell: 30)
        planned.trafficLights = [.init(distance: planned.distance * 0.8, delaySeconds: 60)]
        let applied = await session.play(planned)
        XCTAssertTrue(applied)
        try await waitUntil { session.currentWait?.kind == .stop(title: "Coffee") }
        _ = await session.pauseAndWait()
        let wait = session.currentWait!.remainingSeconds
        session.updateArrivalDate(now.addingTimeInterval(35))
        XCTAssertEqual(session.playbackState, .paused)
        XCTAssertEqual(session.currentWait?.remainingSeconds, wait)
        XCTAssertTrue(session.arrivalAdjustment!.isFeasible)
        XCTAssertEqual(session.arrivalAdjustment?.skippedTrafficLightCount, 1)
        XCTAssertNotNil(session.arrivalAdjustment?.warning)
        now += 40
        session.updateArrivalDate(planned.arrivalDate ?? now.addingTimeInterval(-5))
        XCTAssertFalse(session.arrivalAdjustment!.isFeasible)
        XCTAssertEqual(session.playbackState, .paused)
        XCTAssertEqual(session.currentWait?.remainingSeconds, wait)
        session.updateArrivalDate(now.addingTimeInterval(120))
        XCTAssertTrue(session.arrivalAdjustment!.isFeasible)
        session.resumePlayback()
        try await waitUntil { session.playbackState == .playing }
        XCTAssertNil(session.arrivalAdjustment?.warning)
        session.updateArrivalDate(nil)
        XCTAssertNil(session.arrivalAdjustment)
        XCTAssertEqual(session.currentWait?.kind, .stop(title: "Coffee"))
    }

    func testArrivalRetargetCanReleaseCurrentRedWithoutResumingPausedTrip() async throws {
        let now = Date(timeIntervalSince1970: 10_000)
        let session = LocationSimulationSession(tickInterval: 0.01, holdInterval: 1,
            wallNow: { now }, sender: { _ in 0 })
        defer { session.stop() }
        session.speedMetersPerSecond = 10
        var planned = route()
        planned.trafficLights = [.init(distance: 0, delaySeconds: 60)]
        let applied = await session.play(planned)
        XCTAssertTrue(applied)
        try await waitUntil { session.currentWait?.kind == .trafficLight }
        _ = await session.pauseAndWait()
        session.updateArrivalDate(now.addingTimeInterval(1))
        XCTAssertEqual(session.playbackState, .paused)
        XCTAssertNil(session.currentWait)
        XCTAssertEqual(session.traveled, 0)
        XCTAssertEqual(session.arrivalAdjustment?.skippedTrafficLightCount, 1)
        XCTAssertLessThanOrEqual(session.effectiveSpeedMetersPerSecond, ArrivalAdjustment.maximumSpeedMetersPerSecond)
    }

    func testTinyPositiveRoadSpeedStillCanReachDeadlineSpeedCap() {
        let profile = RouteSpeedProfile(segments: [.init(startDistance: 0, endDistance: 1_000, metersPerSecond: 0.01)], length: 1_000)
        let plan = ArrivalTimingPlan(availableSeconds: 10, fixedWaitSeconds: 0, redLightSeconds: []) {
            profile.duration(from: 0, to: 1_000, fallbackSpeed: 0.01, multiplier: $0,
                             maximumSpeed: ArrivalAdjustment.maximumSpeedMetersPerSecond)
        }
        XCTAssertTrue(plan.isFeasible)
        XCTAssertEqual(profile.duration(from: 0, to: 1_000, fallbackSpeed: 0.01,
            multiplier: plan.speedMultiplier, maximumSpeed: ArrivalAdjustment.maximumSpeedMetersPerSecond), 10, accuracy: 0.00001)
    }

    func testProgressiveMetadataDoesNotReviveOrDoubleCountGreenedLight() async throws {
        let now = Date(timeIntervalSince1970: 10_000)
        let session = LocationSimulationSession(tickInterval: 0.01, holdInterval: 1,
            wallNow: { now }, sender: { _ in 0 })
        defer { session.stop() }
        var planned = route()
        planned.trafficLights = [.init(distance: planned.distance * 0.8, delaySeconds: 60)]
        planned.arrivalDate = now.addingTimeInterval(1)
        let applied = await session.play(planned)
        XCTAssertTrue(applied)
        _ = await session.pauseAndWait()
        XCTAssertEqual(session.arrivalAdjustment?.skippedTrafficLightCount, 1)
        var metadata = planned
        metadata.trafficLights = [.init(distance: planned.distance * 0.8, delaySeconds: 60)]
        XCTAssertTrue(session.applyRoadMetadata(metadata))
        XCTAssertEqual(session.arrivalAdjustment?.skippedTrafficLightCount, 1)
        XCTAssertLessThan(session.remainingDuration, 1)
        session.updateArrivalDate(nil)
        XCTAssertTrue(session.applyRoadMetadata(metadata))
        XCTAssertLessThan(session.remainingDuration, 1, "Clearing a deadline does not reroll an already green light")
    }

    func testLateProgressiveMetadataAfterFallbackStartPreservesLiveDeadlineAndAdaptsOnlyAsNeeded() async throws {
        let now = Date(timeIntervalSince1970: 20_000)
        let session = LocationSimulationSession(tickInterval: 0.01, holdInterval: 1,
            wallNow: { now }, sender: { _ in 0 })
        defer { session.stop() }
        session.speedMetersPerSecond = 10
        let stops = [SimulationStop(title: "Start", coordinate: .init(latitude: 33, longitude: -112)),
                     SimulationStop(title: "Visit", coordinate: .init(latitude: 33.005, longitude: -112), dwellSeconds: 20),
                     SimulationStop(title: "Finish", coordinate: .init(latitude: 33.01, longitude: -112))]
        let geometry = RouteGeometry(stops.map(\.coordinate))
        var initial = PlannedRoute(coordinates: stops.map(\.coordinate), stopDistances: Array(geometry.distances.dropFirst()), stops: stops)
        initial.arrivalDate = now.addingTimeInterval(180)
        let applied = await session.play(initial)
        XCTAssertTrue(applied)
        try await waitUntil { session.playbackState == .playing && session.traveled > 0 }
        XCTAssertEqual(session.effectiveSpeedMetersPerSecond, 10, accuracy: 0.001)
        XCTAssertEqual(session.arrivalAdjustment?.skippedTrafficLightCount, 0)
        let acceptedBeforeMetadata = session.traveled

        // First network chunk arrives after fallback playback has already moved.
        var partial = initial
        partial.speedSegments = [.init(startDistance: 0, endDistance: initial.distance * 0.3, metersPerSecond: 10)]
        partial.trafficLights = [.init(distance: initial.distance * 0.1, delaySeconds: 60),
                                 .init(distance: initial.distance * 0.2, delaySeconds: 30)]
        XCTAssertTrue(session.applyRoadMetadata(partial))
        XCTAssertEqual(session.playbackState, .playing)
        XCTAssertEqual(session.traveled, acceptedBeforeMetadata)
        XCTAssertEqual(session.plannedRoute?.speedSegments, partial.speedSegments)
        XCTAssertEqual(session.plannedRoute?.arrivalDate, initial.arrivalDate)
        XCTAssertEqual(session.arrivalAdjustment?.skippedTrafficLightCount, 1, "Only the longest red needs to change")
        XCTAssertEqual(session.arrivalAdjustment!.speedMultiplier, 1, accuracy: 0.001)
        XCTAssertEqual(session.remainingDuration,
            (initial.distance - session.traveled) / 10 + 20 + 30, accuracy: 0.01)

        // The user adjusts arrival while a second network chunk is pending.
        let updatedDeadline = now.addingTimeInterval(160)
        session.updateArrivalDate(updatedDeadline)
        var complete = initial // Deliberately carries the old 180-second target.
        complete.speedSegments = [.init(startDistance: 0, endDistance: initial.distance, metersPerSecond: 5)]
        complete.trafficLights = [.init(distance: initial.distance * 0.1, delaySeconds: 60),
                                  .init(distance: initial.distance * 0.2, delaySeconds: 30),
                                  .init(distance: initial.distance * 0.8, delaySeconds: 20)]
        XCTAssertTrue(session.applyRoadMetadata(complete))
        XCTAssertEqual(session.playbackState, .playing)
        XCTAssertEqual(session.plannedRoute?.arrivalDate, updatedDeadline, "Metadata cannot overwrite a newer arrival choice")
        XCTAssertEqual(session.plannedRoute?.speedSegments, complete.speedSegments)
        XCTAssertEqual(session.plannedRoute?.trafficLights.count, 3)
        XCTAssertEqual(session.arrivalAdjustment?.skippedTrafficLightCount, 3)
        XCTAssertGreaterThan(session.arrivalAdjustment!.speedMultiplier, 1)
        XCTAssertGreaterThan(session.effectiveSpeedMetersPerSecond, 5)
        XCTAssertLessThanOrEqual(session.effectiveSpeedMetersPerSecond, ArrivalAdjustment.maximumSpeedMetersPerSecond)
        XCTAssertTrue(session.arrivalAdjustment!.isFeasible)
        XCTAssertLessThanOrEqual(session.remainingDuration, updatedDeadline.timeIntervalSince(now))
        XCTAssertGreaterThanOrEqual(session.remainingDuration, 20, "The intermediate stay remains mandatory")
        try await waitUntil { session.traveled > acceptedBeforeMetadata }
    }

    func testLateMappedSpeedReplacesFallbackDuringPlaybackWithoutRestartingRoute() async throws {
        let session = LocationSimulationSession(tickInterval: 0.01, holdInterval: 1, sender: { _ in 0 })
        defer { session.stop() }
        session.speedMetersPerSecond = 10
        let stops = [SimulationStop(title: "Start", coordinate: .init(latitude: 33, longitude: -112)),
                     SimulationStop(title: "Finish", coordinate: .init(latitude: 33.01, longitude: -112))]
        let geometry = RouteGeometry(stops.map(\.coordinate))
        let initial = PlannedRoute(coordinates: stops.map(\.coordinate), stopDistances: [geometry.length], stops: stops)
        let applied = await session.play(initial)
        XCTAssertTrue(applied)
        try await waitUntil { session.traveled > 0 }
        let before = session.traveled
        var metadata = initial
        metadata.speedSegments = [.init(startDistance: 0, endDistance: initial.distance, metersPerSecond: 30)]
        metadata.trafficLights = [.init(distance: initial.distance / 2, delaySeconds: 30)]
        XCTAssertTrue(session.applyRoadMetadata(metadata))
        XCTAssertEqual(session.playbackState, .playing)
        XCTAssertEqual(session.traveled, before)
        XCTAssertEqual(session.plannedRoute?.id, initial.id)
        XCTAssertEqual(session.effectiveSpeedMetersPerSecond, 30, accuracy: 0.001)
        XCTAssertEqual(session.remainingDuration, (initial.distance - before) / 30 + 30, accuracy: 0.01)
        try await waitUntil { session.traveled > before }
    }

    func testInFlightMetadataCommitsSpeedLightsAndArrivalPacingAsOneSnapshot() async throws {
        let now = Date(timeIntervalSince1970: 20_000)
        var gate: CheckedContinuation<Int32, Never>?
        var calls = 0
        let session = LocationSimulationSession(tickInterval: 0.01, holdInterval: 1,
            wallNow: { now }, sender: { _ in
                calls += 1
                if calls == 2 { return await withCheckedContinuation { gate = $0 } }
                return 0
            })
        defer { gate?.resume(returning: 0); session.stop() }
        session.speedMetersPerSecond = 10
        let stops = [SimulationStop(title: "Start", coordinate: .init(latitude: 33, longitude: -112)),
                     SimulationStop(title: "Finish", coordinate: .init(latitude: 33.01, longitude: -112))]
        let geometry = RouteGeometry(stops.map(\.coordinate))
        var initial = PlannedRoute(coordinates: stops.map(\.coordinate), stopDistances: [geometry.length], stops: stops)
        initial.arrivalDate = now.addingTimeInterval(100)
        let applied = await session.play(initial)
        XCTAssertTrue(applied)
        try await waitUntil { gate != nil }
        let oldSpeed = session.effectiveSpeedMetersPerSecond
        let oldDuration = session.remainingDuration
        var partial = initial
        partial.speedSegments = [.init(startDistance: 0, endDistance: initial.distance, metersPerSecond: 7)]
        partial.trafficLights = [.init(distance: initial.distance / 2, delaySeconds: 60)]
        XCTAssertTrue(session.applyRoadMetadata(partial))
        XCTAssertTrue(session.plannedRoute!.speedSegments.isEmpty, "Do not publish half a metadata transaction")
        XCTAssertEqual(session.effectiveSpeedMetersPerSecond, oldSpeed, accuracy: 0.0001)
        XCTAssertEqual(session.remainingDuration, oldDuration, accuracy: 0.0001)
        var complete = initial
        complete.speedSegments = [.init(startDistance: 0, endDistance: initial.distance, metersPerSecond: 5)]
        complete.trafficLights = [.init(distance: initial.distance / 2, delaySeconds: 60),
                                  .init(distance: initial.distance * 0.8, delaySeconds: 30)]
        XCTAssertTrue(session.applyRoadMetadata(complete))
        let newTarget = now.addingTimeInterval(120)
        session.updateArrivalDate(newTarget)
        gate?.resume(returning: 0); gate = nil
        try await waitUntil { session.traveled > 0 && session.plannedRoute?.speedSegments == complete.speedSegments }
        XCTAssertEqual(session.plannedRoute?.arrivalDate, newTarget)
        XCTAssertEqual(session.plannedRoute?.trafficLights.count, 2, "The newest cumulative batch wins")
        XCTAssertEqual(session.arrivalAdjustment?.skippedTrafficLightCount, 2)
        XCTAssertGreaterThan(session.arrivalAdjustment!.speedMultiplier, 1)
        XCTAssertTrue(session.arrivalAdjustment!.isFeasible)
        XCTAssertLessThanOrEqual(session.remainingDuration, newTarget.timeIntervalSince(now))
        XCTAssertEqual(session.playbackState, .playing)
    }

    func testDisablingLightsDuringAcceptedMovementSurvivesNewerMetadataAndPreservesPause() async throws {
        for pauseDuringSend in [false, true] {
            var gate: CheckedContinuation<Int32, Never>?
            var calls = 0
            let session = LocationSimulationSession(tickInterval: 0.01, holdInterval: 1, sender: { _ in
                calls += 1
                if calls == 2 { return await withCheckedContinuation { gate = $0 } }
                return 0
            })
            defer { gate?.resume(returning: 0); session.stop() }
            session.speedMetersPerSecond = 1
            var planned = route()
            planned.trafficLights = [.init(distance: 0.005, delaySeconds: 90)]
            let applied = await session.play(planned)
            XCTAssertTrue(applied)
            try await waitUntil { gate != nil }
            XCTAssertNil(session.currentWait, "The device has not accepted the light's position yet")

            var disabled = planned
            disabled.trafficLights = []
            XCTAssertTrue(session.applyRoadMetadata(disabled, clearCurrentTrafficLight: true))
            var newest = disabled
            newest.speedSegments = [.init(startDistance: 0, endDistance: planned.distance, metersPerSecond: 1)]
            XCTAssertTrue(session.applyRoadMetadata(newest), "A later cumulative batch must keep the queued clear instruction")
            if pauseDuringSend { session.pausePlayback() }
            gate?.resume(returning: 0); gate = nil
            try await waitUntil { session.plannedRoute?.speedSegments == newest.speedSegments }
            XCTAssertGreaterThanOrEqual(session.traveled, 0.005)
            XCTAssertNil(session.currentWait, "Accepting the pending point must not start the old red-light wait")
            XCTAssertEqual(session.playbackState, pauseDuringSend ? .paused : .playing)
            XCTAssertTrue(session.plannedRoute!.trafficLights.isEmpty)
            XCTAssertLessThan(session.remainingDuration, 2)
            session.stop()
        }
    }

    func testDisablingLightsDuringRejectedMovementKeepsRoutePausedWithoutRestoringRed() async throws {
        var gate: CheckedContinuation<Int32, Never>?
        var calls = 0
        let session = LocationSimulationSession(tickInterval: 0.01, holdInterval: 1, sender: { _ in
            calls += 1
            if calls == 2 { return await withCheckedContinuation { gate = $0 } }
            return 0
        })
        defer { gate?.resume(returning: 0); session.stop() }
        session.speedMetersPerSecond = 1
        var planned = route()
        planned.trafficLights = [.init(distance: 0.005, delaySeconds: 90)]
        let applied = await session.play(planned)
        XCTAssertTrue(applied)
        try await waitUntil { gate != nil }
        planned.trafficLights = []
        XCTAssertTrue(session.applyRoadMetadata(planned, clearCurrentTrafficLight: true))
        gate?.resume(returning: -1); gate = nil
        try await waitUntil { session.playbackError != nil }
        XCTAssertEqual(session.playbackState, .paused)
        XCTAssertEqual(session.traveled, 0)
        XCTAssertNil(session.currentWait)
        XCTAssertTrue(session.plannedRoute!.trafficLights.isEmpty)
        session.resumePlayback()
        try await waitUntil { session.traveled > 0.02 }
        XCTAssertNil(session.currentWait, "Resume must not restore a light removed while its first update failed")
    }

    func testDisablingLightsReleasesCurrentRedWithoutResumingPausedRoute() async throws {
        let session = LocationSimulationSession(tickInterval: 0.01, holdInterval: 1, sender: { _ in 0 })
        defer { session.stop() }
        var planned = route()
        planned.trafficLights = [.init(distance: 0, delaySeconds: 90)]
        let applied = await session.play(planned)
        XCTAssertTrue(applied)
        try await waitUntil { session.currentWait?.kind == .trafficLight }
        _ = await session.pauseAndWait()
        planned.trafficLights = []
        XCTAssertTrue(session.applyRoadMetadata(planned, clearCurrentTrafficLight: true))
        XCTAssertNil(session.currentWait)
        XCTAssertEqual(session.playbackState, .paused)
        XCTAssertEqual(session.traveled, 0)
    }

    func testDisablingLightsPreservesPausedStopAndDepartureWaits() async throws {
        for departure in [false, true] {
            let session = LocationSimulationSession(tickInterval: 0.01, holdInterval: 1, sender: { _ in 0 })
            defer { session.stop() }
            session.speedMetersPerSecond = 1_000
            var planned = route(dwell: 30)
            if departure { planned.departureDate = Date().addingTimeInterval(30) }
            let expected: SimulationWait.Kind = departure ? .departure : .stop(title: "Coffee")
            let applied = await session.play(planned)
            XCTAssertTrue(applied)
            try await waitUntil { session.currentWait?.kind == expected }
            _ = await session.pauseAndWait()
            let wait = session.currentWait!
            XCTAssertTrue(session.applyRoadMetadata(planned, clearCurrentTrafficLight: true))
            XCTAssertEqual(session.currentWait?.kind, expected)
            XCTAssertEqual(session.currentWait?.remainingSeconds, wait.remainingSeconds)
            XCTAssertEqual(session.playbackState, .paused)
            session.stop()
        }
    }

}
