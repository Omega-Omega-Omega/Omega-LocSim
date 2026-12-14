import CoreLocation
import Testing
@testable import StikDebug

@MainActor
struct RoutePlannerTests {
    private var stops: [SimulationStop] {
        [SimulationStop(title: "Start", coordinate: CLLocationCoordinate2D(latitude: 33, longitude: -112)),
         SimulationStop(title: "Finish", coordinate: CLLocationCoordinate2D(latitude: 33.01, longitude: -112))]
    }

    @Test func cancelRejectsLateResponseWithoutCachingIt() async throws {
        let requestedStops = stops
        let points = requestedStops.map(\.coordinate)
        let first = ControlledRouteLeg()
        let second = ControlledRouteLeg(readyCoordinates: points)
        var calls = 0
        let planner = RoutePlanner { _, _ in
            calls += 1
            return calls == 1 ? first : second
        }
        let task = Task { try await planner.calculate(stops: requestedStops) }
        await first.waitUntilStarted()
        planner.cancel()
        #expect(first.cancelCount == 1)
        first.complete(points) // Simulate a provider returning after cancellation.
        await expectCancellation(of: task)

        let replacement = try await planner.calculate(stops: requestedStops)
        #expect(calls == 2)
        #expect(replacement.coordinates.count == points.count)
    }

    @Test func staleCompletionAndCancellationCannotAffectTheNewRequest() async {
        let requestedStops = stops
        let points = requestedStops.map(\.coordinate)
        let first = ControlledRouteLeg()
        let second = ControlledRouteLeg()
        var calls = 0
        let planner = RoutePlanner { _, _ in
            calls += 1
            return calls == 1 ? first : second
        }
        let oldTask = Task { try await planner.calculate(stops: requestedStops) }
        await first.waitUntilStarted()
        let newTask = Task { try await planner.calculate(stops: requestedStops) }
        await second.waitUntilStarted()
        #expect(first.cancelCount == 1)
        #expect(second.cancelCount == 0)
        oldTask.cancel()
        await first.waitUntilCancelled(count: 2)
        #expect(second.cancelCount == 0)
        first.complete(points)
        await expectCancellation(of: oldTask)

        planner.cancel()
        #expect(second.cancelCount == 1)
        second.complete(points)
        await expectCancellation(of: newTask)
    }

    @Test func taskCancellationCancelsOnlyItsOwnLeg() async {
        let requestedStops = stops
        let request = ControlledRouteLeg()
        let planner = RoutePlanner { _, _ in request }
        let task = Task { try await planner.calculate(stops: requestedStops) }
        await request.waitUntilStarted()
        task.cancel()
        await request.waitUntilCancelled()
        #expect(request.cancelCount == 1)
        request.complete(requestedStops.map(\.coordinate))
        await expectCancellation(of: task)
    }

    @Test func alreadyCancelledCallerDoesNotInterruptCurrentCalculation() async throws {
        let requestedStops = stops
        let request = ControlledRouteLeg()
        var calls = 0
        let planner = RoutePlanner { _, _ in
            calls += 1
            return request
        }
        let current = Task { try await planner.calculate(stops: requestedStops) }
        await request.waitUntilStarted()
        let cancelled = Task { try await planner.calculate(stops: requestedStops) }
        cancelled.cancel()
        await expectCancellation(of: cancelled)
        #expect(request.cancelCount == 0)
        #expect(calls == 1)
        request.complete(requestedStops.map(\.coordinate))
        _ = try await current.value
    }

    @Test func unchangedCompletedLegIsReused() async throws {
        let requestedStops = stops
        var calls = 0
        let planner = RoutePlanner { start, end in
            calls += 1
            return ControlledRouteLeg(readyCoordinates: [start.coordinate, end.coordinate])
        }
        _ = try await planner.calculate(stops: requestedStops)
        let route = try await planner.calculate(stops: requestedStops)
        #expect(calls == 1)
        #expect(route.stops.map(\.id) == requestedStops.map(\.id))
    }

    @Test func mapKitHintsFollowCachedLegsAndRebaseWithoutPretendingToBePostedLimits() async throws {
        let requested = stops + [SimulationStop(title: "Further", coordinate: .init(latitude: 33.02, longitude: -112))]
        var calls = 0
        let planner = RoutePlanner { start, end in
            calls += 1
            let points = [start.coordinate, end.coordinate]
            let request = ControlledRouteLeg(readyCoordinates: points)
            let length = RouteGeometry(points).length
            request.estimate = RouteLegEstimate(distance: length, expectedTravelTime: length / Double(calls * 10),
                                                hasHighways: false, stepDistances: [length])
            return request
        }
        let first = try await planner.calculate(stops: requested)
        let cached = try await planner.calculate(stops: requested)
        #expect(calls == 2)
        #expect(cached.speedSegments.isEmpty)
        #expect(cached.speedHints == first.speedHints)
        #expect(cached.speedHints.allSatisfy { $0.isEstimated })
        try #require(cached.speedHints.count == 2)
        #expect(cached.speedHints[0].endDistance == cached.stopDistances[0])
        #expect(cached.speedHints[1].startDistance == cached.stopDistances[0])
        let live = try #require(cached.rebased(at: requested[1].coordinate, omittingStopIDs: [requested[1].id]))
        #expect(live.id != cached.id)
        #expect(live.roadSampleSeed == cached.id)
        let trimmedAgain = try #require(live.rebased(at: requested[1].coordinate))
        #expect(trimmedAgain.id != live.id)
        #expect(trimmedAgain.roadSampleSeed == cached.id)
        try #require(live.speedHints.count == 1)
        #expect(live.speedHints[0].startDistance == 0)
        #expect(live.speedHints[0].endDistance == live.distance)
        #expect(abs(live.speedHints[0].metersPerSecond - 20) < 1e-6)
    }

    @Test func mapKitEstimatesSplitHighwayApproachesAndDeclineUnreliableInputs() throws {
        let highway = RouteLegEstimate(distance: 6_000, expectedTravelTime: 240, hasHighways: true,
                                       stepDistances: [350, 150, 5_000, 500])
        let hints = highway.speedHints(from: 0, to: 6_000)
        try #require(hints.count == 3)
        #expect(hints.map(\.endDistance) == [500, 5_500, 6_000])
        #expect(hints[1].metersPerSecond > hints[0].metersPerSecond)
        #expect(hints.allSatisfy { $0.isEstimated })
        let duration = RouteSpeedProfile(segments: hints, length: 6_000).duration(from: 0, to: 6_000, fallbackSpeed: 1)
        #expect(abs(duration - 240) < 0.001)
        #expect(highway.speedHints(from: 0, to: 600).isEmpty)
        for time in [0.0, -1, .infinity, .nan, 1, 10_000] {
            let invalid = RouteLegEstimate(distance: 6_000, expectedTravelTime: time, hasHighways: false, stepDistances: [])
            #expect(invalid.speedHints(from: 0, to: 6_000).isEmpty)
        }
    }

    private func expectCancellation(of task: Task<PlannedRoute, Error>) async {
        switch await task.result {
        case .success:
            Issue.record("A cancelled route calculation published a result.")
        case .failure(let error):
            #expect(error is CancellationError)
        }
    }
}

@MainActor
private final class ControlledRouteLeg: RouteLegRequest {
    var estimate: RouteLegEstimate?
    private let readyCoordinates: [CLLocationCoordinate2D]?
    private var result: CheckedContinuation<[CLLocationCoordinate2D], Error>?
    private var startWaiter: CheckedContinuation<Void, Never>?
    private var cancelWaiter: CheckedContinuation<Void, Never>?
    private var awaitedCancelCount = 1
    private var didStart = false
    private(set) var cancelCount = 0

    init(readyCoordinates: [CLLocationCoordinate2D]? = nil) {
        self.readyCoordinates = readyCoordinates
    }

    func coordinates() async throws -> [CLLocationCoordinate2D] {
        didStart = true
        startWaiter?.resume()
        startWaiter = nil
        if let readyCoordinates { return readyCoordinates }
        return try await withCheckedThrowingContinuation { result = $0 }
    }

    func waitUntilStarted() async {
        if didStart { return }
        await withCheckedContinuation { startWaiter = $0 }
    }

    func waitUntilCancelled(count: Int = 1) async {
        if cancelCount >= count { return }
        awaitedCancelCount = count
        await withCheckedContinuation { cancelWaiter = $0 }
    }

    func complete(_ coordinates: [CLLocationCoordinate2D]) {
        result?.resume(returning: coordinates)
        result = nil
    }

    func cancel() {
        cancelCount += 1
        if cancelCount >= awaitedCancelCount {
            cancelWaiter?.resume()
            cancelWaiter = nil
        }
        // Intentionally retain the result continuation to model late provider completion.
    }
}
