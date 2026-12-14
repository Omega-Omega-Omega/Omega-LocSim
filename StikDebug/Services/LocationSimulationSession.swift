import Foundation
import CoreLocation
import Combine

@MainActor
final class LocationSimulationSession: ObservableObject {
    static let shared = LocationSimulationSession()

    enum PlaybackState { case idle, playing, paused, arrived }
    @Published private(set) var isActive = false
    @Published private(set) var coordinate: CLLocationCoordinate2D?
    @Published private(set) var routeCoordinates: [CLLocationCoordinate2D]?
    @Published private(set) var playbackState = PlaybackState.idle {
        didSet {
            if oldValue != playbackState { arrivedAt = playbackState == .arrived ? wallNow() : nil }
        }
    }
    /// The arrival card keeps this time while the final point is held.
    private(set) var arrivedAt: Date?
    @Published private(set) var playbackError: String?
    @Published private(set) var traveled = 0.0 {
        didSet { remainingPath = nil }
    }
    @Published var speedMetersPerSecond = 13.4112 {
        didSet { refreshArrivalAdjustment() }
    }
    @Published var useRoadSpeeds = true {
        didSet {
            if managesBackground { UserDefaults.standard.set(useRoadSpeeds, forKey: "omegaUseRoadSpeeds") }
            refreshArrivalAdjustment()
        }
    }
    @Published private(set) var plannedRoute: PlannedRoute?
    @Published private(set) var isSendingLocation = false
    @Published private(set) var currentWait: SimulationWait?
    @Published private(set) var arrivalAdjustment: ArrivalAdjustment?

    private var adjustedSpeedMultiplier = 1.0
    private var greenLightIDs = Set<UUID>()
    private var reachedLightIDs = Set<UUID>()
    private var currentLight: TrafficLightDecision?
    private var lastTransportSeconds = 0.0
    private let replanEditedRoute: @MainActor ([SimulationStop]) async throws -> PlannedRoute

    private var futureRedLights: [TrafficLightDecision]?
    private var timingEvents: [RouteTimingEvent] = [] {
        didSet { futureRedLights = nil }
    }
    private var nextTimingEvent = 0 {
        didSet { futureRedLights = nil }
    }
    private var pendingMovementDistance: Double?
    private struct PendingRoadMetadata {
        var route: PlannedRoute
        var clearCurrentTrafficLight: Bool
    }
    private var pendingRoadMetadata: PendingRoadMetadata?
    private var roadSpeedProfile = RouteSpeedProfile(segments: [], length: 0)
    private var waitClock: TimeInterval?
    private var movementResumedAt: TimeInterval?
    private let monotonicNow: @MainActor () -> TimeInterval
    private let wallNow: @MainActor () -> Date

    private var playbackTask: Task<Void, Never>?
    private var resumeTask: Task<Void, Never>?
    private var holdTask: Task<Void, Never>?
    private var geometry = RouteGeometry([])
    private var remainingPath: [CLLocationCoordinate2D]?
    private var routeID: UUID?
    private var actionID = UUID()
    private var editCommitID: UUID?
    private var pauseRevision = 0
    private var settlingPauseCount = 0
    private var transportWaiters: [CheckedContinuation<Void, Never>] = []
    private var resendTimer: Timer?
    private let sender: (@MainActor (CLLocationCoordinate2D?) async -> Int32)?
    private let managesBackground: Bool
    private let tickInterval: Double
    private let holdInterval: Double

    private init() {
        sender = nil; managesBackground = true
        tickInterval = 0.5; holdInterval = 4
        monotonicNow = { ProcessInfo.processInfo.systemUptime }
        wallNow = { Date() }
        replanEditedRoute = { try await RoutePlanner().calculate(stops: $0) }
        useRoadSpeeds = UserDefaults.standard.object(forKey: "omegaUseRoadSpeeds") as? Bool ?? true
    }

    // The same holding and playback paths run with an injected test transport.
    init(tickInterval: Double = 0.5, holdInterval: Double = 4,
         monotonicNow: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         wallNow: @escaping @MainActor () -> Date = { Date() },
         replanEditedRoute: @escaping @MainActor ([SimulationStop]) async throws -> PlannedRoute = {
             try await RoutePlanner().calculate(stops: $0)
         },
         sender: @escaping @MainActor (CLLocationCoordinate2D?) async -> Int32) {
        self.sender = sender; managesBackground = false
        self.tickInterval = tickInterval; self.holdInterval = holdInterval
        self.monotonicNow = monotonicNow; self.wallNow = wallNow
        self.replanEditedRoute = replanEditedRoute
    }

    private struct Transmission {
        let code: Int32
        let seconds: Double
    }

    private func acquireTransport() async {
        if isSendingLocation {
            await withCheckedContinuation { transportWaiters.append($0) }
        } else { isSendingLocation = true }
    }

    private func releaseTransport() {
        if transportWaiters.isEmpty { isSendingLocation = false }
        else { transportWaiters.removeFirst().resume() }
    }

    private func waitForTransport() async {
        await acquireTransport()
        releaseTransport()
    }

    /// A canceled waiter does not send. An FFI call already started must finish;
    /// its successful coordinate is always recorded before the next command runs.
    private func transmit(_ point: CLLocationCoordinate2D?, valid: () -> Bool = { true }) async -> Transmission? {
        await acquireTransport()
        defer { releaseTransport() }
        guard !Task.isCancelled, valid() else { return nil }
        let result: Transmission
        if let sender {
            let started = monotonicNow()
            let code = await sender(point)
            result = Transmission(code: code, seconds: max(0, monotonicNow() - started))
        } else {
            let ip = DeviceConnectionContext.targetIPAddress
            let path = PairingFileStore.prepareURL().path
            result = await withCheckedContinuation { continuation in
                LocationSimulationCommandQueue.shared.async {
                    // Measure inside the bridge queue, excluding app scheduling delay.
                    let started = ProcessInfo.processInfo.systemUptime
                    let code = point.map { simulate_location(ip, $0.latitude, $0.longitude, path) }
                        ?? clear_simulated_location()
                    continuation.resume(returning: Transmission(code: code,
                        seconds: ProcessInfo.processInfo.systemUptime - started))
                }
            }
        }
        if result.code == 0 {
            if let point { start(at: point) }
            else { finishRestoration() }
        }
        return result
    }

    private func beginAction() -> UUID {
        actionID = UUID()
        editCommitID = nil
        pausePlayback()
        stopHolding()
        pauseResending()
        return actionID
    }

    @discardableResult
    func setStationary(_ point: CLLocationCoordinate2D) async -> Bool {
        guard CLLocationCoordinate2DIsValid(point) else {
            playbackError = "Choose a valid location on the map."
            return false
        }
        let id = beginAction()
        guard let result = await transmit(point, valid: { self.actionID == id }), actionID == id else { return false }
        guard result.code == 0 else {
            playbackError = "Could not set location (error \(result.code)). Check pairing, VPN, and developer disk image."
            holdPosition(); return false
        }
        clearPlaybackRoute()
        playbackError = nil
        holdPosition()
        return true
    }

    /// Returns true only when this route was accepted. A failed replacement
    /// leaves the original route/progress paused and lets the UI retain its draft.
    @discardableResult
    func play(_ route: PlannedRoute, preservingCurrentWait: Bool = false) async -> Bool {
        guard let newGeometry = route.playableGeometry, let first = route.coordinates.first else {
            playbackError = "Choose two different locations for your route."
            return false
        }
        let id = beginAction()
        let requestedPauseRevision = pauseRevision
        guard let result = await transmit(first, valid: { self.actionID == id }), actionID == id else { return false }
        guard result.code == 0 else {
            playbackError = "Could not apply route (error \(result.code)). Check the connection and try again." + (plannedRoute == nil ? "" : " Your previous route is paused.")
            holdPosition(); return false
        }
        let retainedWait = preservingCurrentWait ? currentWait : nil
        let retainedLight = preservingCurrentWait ? currentLight : nil
        greenLightIDs = []; reachedLightIDs = []; currentLight = nil; lastTransportSeconds = result.seconds
        plannedRoute = route
        geometry = newGeometry
        roadSpeedProfile = RouteSpeedProfile(segments: route.speedSegments, length: geometry.length)
        traveled = 0
        timingEvents = route.timingEvents(upTo: geometry.length)
        nextTimingEvent = 0
        currentWait = nil; waitClock = nil
        _ = startRoute(at: first, coordinates: route.coordinates)
        playbackState = .paused
        let departureDelay = route.waitingUntilDeparture(at: wallNow())
        if let retainedWait { currentLight = retainedLight; beginWait(retainedWait.kind, seconds: retainedWait.remainingSeconds) }
        else if departureDelay > 0 { beginWait(.departure, seconds: departureDelay) }
        refreshArrivalAdjustment()
        if pauseRevision == requestedPauseRevision { resumePlayback() }
        else { holdPosition() }
        return true
    }

    /// Editing does not interrupt playback. Only committing the draft drains
    /// the active transport, then swaps in a route from its last accepted point.
    /// A user-paused route remains paused; stale edits cannot replace a new trip.
    @discardableResult
    func applyEditedRoute(_ draft: PlannedRoute, replacingRouteID originalID: UUID) async -> Bool {
        guard plannedRoute?.id == originalID, draft.stops.count > 1 else {
            playbackError = "This route changed while you were editing. Open Edit Route again."
            return false
        }
        guard !Task.isCancelled else { return false }
        let wasPlaying = playbackState == .playing
        let oldLoop = playbackTask
        let id = beginAction()
        let requestedPauseRevision = pauseRevision
        editCommitID = id
        defer {
            // A newer Go, End or Restore owns its own lifecycle. An older
            // pending directions request must never block that new action.
            if editCommitID == id {
                editCommitID = nil
                if wasPlaying && pauseRevision == requestedPauseRevision {
                    resumePlayback(clearError: false)
                } else {
                    holdPosition()
                }
            }
        }
        await oldLoop?.value
        await waitForTransport()
        guard actionID == id, !Task.isCancelled, let original = plannedRoute,
              original.id == originalID, let point = coordinate else { return false }
        // A replaced pin keeps its row ID. Reaching the old address while
        // editing does not mean the new address has already been visited.
        let completedIDs = Set(zip(original.stops.dropFirst(), original.stopDistances)
            .filter { stop, distance in
                guard distance <= traveled + 0.000_001 else { return false }
                guard let changed = draft.stops.first(where: { $0.id == stop.id }) else { return true }
                return changed.coordinate.latitude == stop.coordinate.latitude
                    && changed.coordinate.longitude == stop.coordinate.longitude
            }.map { $0.0.id })
        var replacement: PlannedRoute
        if let rebased = draft.rebased(at: point, omittingStopIDs: completedIDs) {
            replacement = rebased
        } else {
            let futureStops = draft.stops.dropFirst().filter { !completedIDs.contains($0.id) }
            guard !futureStops.isEmpty else {
                playbackError = "All remaining stops were completed while editing. Add a destination to continue."
                return false
            }
            holdPosition()
            do {
                replacement = try await replanEditedRoute([SimulationStop(title: "Simulated Location", coordinate: point)] + futureStops)
                replacement.roadSampleSeed = original.roadSampleSeed ?? original.id
                replacement.departureDate = draft.departureDate
                replacement.arrivalDate = draft.arrivalDate
            } catch {
                guard actionID == id, !Task.isCancelled else { return false }
                playbackError = "Could not update this route. Your previous route is unchanged. Try again."
                return false
            }
        }
        guard !Task.isCancelled, actionID == id, plannedRoute?.id == originalID else { return false }
        guard let newGeometry = replacement.playableGeometry else {
            playbackError = "Choose a different destination. Your previous route is unchanged."
            return false
        }
        // Skip/Leave Now remains authoritative even while a road replan awaits.
        let retainedWait = currentWait
        let retainedLight = currentLight
        // The route may be waiting at a signal at the exact location of a
        // visit. That stop is already behind the editor's anchor but its
        // countdown still needs to run once after the signal clears.
        let queuedVisits = timingEvents.dropFirst(nextTimingEvent).compactMap { event -> RouteTimingEvent? in
            guard case .stop = event.kind, event.distance <= traveled + 0.000_001 else { return nil }
            return RouteTimingEvent(distance: 0, kind: event.kind, seconds: event.seconds)
        }
        greenLightIDs.formIntersection(replacement.trafficLights.map(\.id))
        reachedLightIDs = []
        plannedRoute = replacement
        geometry = newGeometry
        roadSpeedProfile = RouteSpeedProfile(segments: replacement.speedSegments, length: geometry.length)
        traveled = 0
        timingEvents = queuedVisits + replacement.timingEvents(upTo: geometry.length)
        for index in timingEvents.indices {
            if let light = timingEvents[index].trafficLightID, greenLightIDs.contains(light) {
                timingEvents[index].seconds = 0
            }
        }
        nextTimingEvent = 0
        pendingRoadMetadata = nil
        currentWait = retainedWait; currentLight = retainedLight; waitClock = nil
        _ = startRoute(at: point, coordinates: replacement.coordinates)
        playbackState = .paused
        playbackError = nil
        refreshArrivalAdjustment()
        return true
    }

    /// A deadline changes the simulation, not the user's pause or visit choices.
    func updateArrivalDate(_ date: Date?) {
        guard var route = plannedRoute else { return }
        guard date?.timeIntervalSinceReferenceDate.isFinite != false else { return }
        route.arrivalDate = date
        plannedRoute = route
        refreshArrivalAdjustment()
    }

    func pausePlayback() {
        settleWait()
        waitClock = nil
        pauseRevision += 1
        resumeTask?.cancel(); resumeTask = nil
        playbackTask?.cancel(); playbackTask = nil
        if playbackState == .playing { playbackState = .paused }
        refreshArrivalAdjustment()
        holdPosition()
    }

    /// Editing waits for the one in-flight update, so the edit anchor is honest.
    func pauseAndWait() async -> CLLocationCoordinate2D? {
        settlingPauseCount += 1
        defer { settlingPauseCount -= 1 }
        pausePlayback()
        await waitForTransport()
        return coordinate
    }

    func resumePlayback(clearError: Bool = true) {
        guard settlingPauseCount == 0, editCommitID == nil, plannedRoute != nil,
              playbackState != .playing, playbackState != .arrived else { return }
        stopHolding()
        resumeTask?.cancel()
        // Go and Resume should not render an intermediate Paused frame when
        // nothing needs to drain. The slower path still serializes bridge work.
        if !isSendingLocation, pendingMovementDistance == nil {
            beginMovement(clearError: clearError)
            return
        }
        let id = actionID
        resumeTask = Task { @MainActor in
            await waitForTransport()
            guard !Task.isCancelled, actionID == id, plannedRoute != nil else { return }
            beginMovement(clearError: clearError)
        }
    }

    private func beginMovement(clearError: Bool) {
        if clearError, playbackError != nil { playbackError = nil }
        playbackState = .playing
        refreshArrivalAdjustment()
        if currentWait != nil { waitClock = monotonicNow(); holdPosition() }
        startPlaybackLoop()
    }

    private func startPlaybackLoop() {
        let activeRouteID = routeID
        movementResumedAt = nil
        playbackTask = Task { @MainActor in
            var transportSeconds = 0.0
            while !Task.isCancelled, playbackState == .playing {
                let sleepStarted = monotonicNow()
                do { try await Task.sleep(for: .seconds(tickInterval)) } catch { return }
                guard !Task.isCancelled, routeID == activeRouteID else { return }
                if currentWait != nil {
                    refreshArrivalAdjustment()
                    // Waiting time never becomes movement, even after an interrupted
                    // timer or a slow hold transmission. Pause freezes this countdown.
                    transportSeconds = 0
                    continue
                }
                if beginReachedWait() {
                    transportSeconds = 0
                    continue
                }
                if traveled >= geometry.length {
                    playbackState = .arrived; holdPosition(); return
                }
                // Recompute deadline pressure after movement is accepted,
                // not while elapsed time is already clocked but the same
                // distance has yet to be advanced. An early skip partway
                // through this tick can only move for its remaining fraction.
                let scheduledSeconds = max(0, monotonicNow() - max(sleepStarted, movementResumedAt ?? sleepStarted))
                movementResumedAt = nil
                // Only unexpected scheduling gaps are capped. A slow, active device
                // transmission contributes its full measured duration to the next step.
                let elapsed = transportSeconds + min(scheduledSeconds, tickInterval * 2)
                let speed = speedMetersPerSecond.isFinite ? max(plannedRoute?.arrivalDate == nil ? 0 : 0.1, speedMetersPerSecond) : 0.1
                let barrier = nextTimingEvent < timingEvents.count ? timingEvents[nextTimingEvent].distance : geometry.length
                let limit = min(geometry.length, barrier)
                let next = useRoadSpeeds
                    ? roadSpeedProfile.advance(from: traveled, seconds: elapsed, upTo: limit, fallbackSpeed: speed,
                        multiplier: adjustedSpeedMultiplier, maximumSpeed: arrivalMaximumSpeed)
                    : min(limit, traveled + min(arrivalMaximumSpeed, speed * adjustedSpeedMultiplier) * elapsed)
                guard let point = geometry.coordinate(at: next) else { return }
                pendingMovementDistance = next
                let transmission = await transmit(point)
                pendingMovementDistance = nil
                guard let result = transmission else {
                    if let metadata = pendingRoadMetadata {
                        pendingRoadMetadata = nil
                        _ = applyRoadMetadata(metadata.route, clearCurrentTrafficLight: metadata.clearCurrentTrafficLight)
                    }
                    return
                }
                lastTransportSeconds = result.seconds
                if result.code == 0, routeID == activeRouteID {
                    traveled = next
                    // Record a wait even if Pause happened during the uninterruptible
                    // transport: the accepted stop must not be silently skipped.
                    _ = beginReachedWait()
                    refreshArrivalAdjustment()
                }
                if let metadata = pendingRoadMetadata {
                    pendingRoadMetadata = nil
                    _ = applyRoadMetadata(metadata.route, clearCurrentTrafficLight: metadata.clearCurrentTrafficLight)
                }
                if result.code != 0, routeID == activeRouteID {
                    playbackState = .paused
                    playbackError = "Location update failed (error \(result.code)). Check the connection, then Resume."
                    holdPosition(); return
                }
                guard !Task.isCancelled, routeID == activeRouteID else { return }
                transportSeconds = currentWait == nil ? result.seconds : 0
                if next >= geometry.length, currentWait == nil {
                    playbackState = .arrived; holdPosition(); return
                }
            }
        }
    }

    private func beginWait(_ kind: SimulationWait.Kind, seconds: TimeInterval) {
        currentWait = SimulationWait(kind: kind, remainingSeconds: seconds)
        waitClock = playbackState == .playing ? monotonicNow() : nil
        holdPosition()
    }

    @discardableResult
    private func beginReachedWait() -> Bool {
        while nextTimingEvent < timingEvents.count, timingEvents[nextTimingEvent].seconds <= 0 { nextTimingEvent += 1 }
        guard currentWait == nil, nextTimingEvent < timingEvents.count else { return false }
        let event = timingEvents[nextTimingEvent]
        guard event.distance <= traveled + 0.000_001 else { return false }
        nextTimingEvent += 1
        currentLight = event.trafficLight
        if let light = currentLight { reachedLightIDs.insert(light.id) }
        beginWait(event.kind, seconds: event.seconds)
        return true
    }

    private func settleWait() {
        guard var wait = currentWait, let last = waitClock else { return }
        let now = monotonicNow()
        wait.remainingSeconds = max(0, wait.remainingSeconds - max(0, now - last))
        waitClock = now
        if wait.remainingSeconds <= 0 {
            currentWait = nil; waitClock = nil; currentLight = nil
            if playbackState == .playing { stopHolding() }
        } else { currentWait = wait }
    }

    var canSkipWait: Bool { currentWait != nil }

    /// Skip only the current wait. A paused route stays paused until Resume.
    func skipCurrentWait() {
        guard currentWait != nil else { return }
        releaseCurrentWait()
        refreshArrivalAdjustment()
    }

    private func releaseCurrentWait() {
        currentWait = nil; waitClock = nil; currentLight = nil
        if playbackState == .playing {
            movementResumedAt = monotonicNow()
            stopHolding()
        }
    }

    private var arrivalMaximumSpeed: Double {
        plannedRoute?.arrivalDate == nil ? .greatestFiniteMagnitude : ArrivalAdjustment.maximumSpeedMetersPerSecond
    }

    private func travelDuration(multiplier: Double) -> TimeInterval {
        let speed = speedMetersPerSecond.isFinite ? max(0.1, speedMetersPerSecond) : 0.1
        return useRoadSpeeds
            ? roadSpeedProfile.duration(from: traveled, to: geometry.length, fallbackSpeed: speed,
                multiplier: multiplier, maximumSpeed: arrivalMaximumSpeed)
            : remainingDistance / min(arrivalMaximumSpeed, speed * multiplier)
    }

    var remainingDuration: TimeInterval {
        travelDuration(multiplier: adjustedSpeedMultiplier) + (currentWait?.remainingSeconds ?? 0)
            + timingEvents.dropFirst(nextTimingEvent).reduce(0) { $0 + $1.seconds }
    }

    var effectiveSpeedMetersPerSecond: Double {
        let base = useRoadSpeeds ? roadSpeedProfile.speed(at: traveled, fallbackSpeed: speedMetersPerSecond) : max(plannedRoute?.arrivalDate == nil ? 0 : 0.1, speedMetersPerSecond)
        return min(arrivalMaximumSpeed, max(0, base.isFinite ? base : 0) * adjustedSpeedMultiplier)
    }

    /// Raw road pace, before any Arrive By adjustment. A gap uses the selected
    /// fallback speed and must never be presented as a known speed limit.
    var currentRoadSegment: RouteSpeedSegment? {
        roadSpeedProfile.segment(at: traveled)
    }

    /// The same red lights used in the live ETA. Cache until a wait is
    /// reached or timing changes, not on every position or camera update.
    var plannedRedLights: [TrafficLightDecision] {
        if futureRedLights == nil {
            futureRedLights = timingEvents.dropFirst(nextTimingEvent).compactMap { event in
                guard event.seconds > 0, var light = event.trafficLight else { return nil }
                light.delaySeconds = event.seconds
                return light
            }
        }
        let future = futureRedLights ?? []
        guard var current = currentLight, let wait = currentWait, wait.kind == .trafficLight else { return future }
        current.distance = traveled
        current.delaySeconds = wait.remainingSeconds
        return [current] + future
    }

    /// Meters to the next actual wait, excluding signals changed by Arrive By.
    var nextRedLightDistance: Double? {
        if currentWait?.kind == .trafficLight { return 0 }
        let next = timingEvents.dropFirst(nextTimingEvent).first { $0.trafficLightID != nil && $0.seconds > 0 }
        return next.map { max(0, $0.distance - traveled) }
    }

    /// Keep the highlighted path anchored at the last accepted dot. Changing
    /// the camera, opening a sheet or waiting at a light reuses this snapshot.
    var remainingRouteCoordinates: [CLLocationCoordinate2D] {
        if let remainingPath { return remainingPath }
        let path = geometry.remainingCoordinates(from: traveled)
        remainingPath = path
        return path
    }

    private func refreshArrivalAdjustment() {
        settleWait()
        guard let deadline = plannedRoute?.arrivalDate else {
            if arrivalAdjustment != nil { arrivalAdjustment = nil }
            adjustedSpeedMultiplier = 1
            return
        }
        var fixedWait = currentWait?.kind == .trafficLight ? 0 : currentWait?.remainingSeconds ?? 0
        var lights: [(index: Int?, id: UUID, seconds: Double)] = []
        if let wait = currentWait, wait.kind == .trafficLight, let light = currentLight {
            lights.append((nil, light.id, wait.remainingSeconds))
        }
        for index in nextTimingEvent..<timingEvents.count {
            let event = timingEvents[index]
            if let lightID = event.trafficLightID {
                if event.seconds > 0 { lights.append((index, lightID, event.seconds)) }
            } else { fixedWait += event.seconds }
        }
        // Reserve the last observed bridge latency and a playback tick. This
        // makes the target conservative, while stalled transport remains visible.
        let transportReserve = remainingDistance > 0 ? max(0, lastTransportSeconds) + tickInterval : 0
        let plan = ArrivalTimingPlan(availableSeconds: deadline.timeIntervalSince(wallNow()) - transportReserve,
            fixedWaitSeconds: fixedWait, redLightSeconds: lights.map(\.seconds), travelDuration: travelDuration)
        for index in plan.skippedLightIndices {
            let light = lights[index]
            greenLightIDs.insert(light.id)
            if let eventIndex = light.index { timingEvents[eventIndex].seconds = 0 }
            else { releaseCurrentWait() }
        }
        adjustedSpeedMultiplier = plan.speedMultiplier
        let warning: String?
        if !plan.isFeasible {
            warning = "This arrival time cannot be met with the remaining stays and simulation speed limit. Choose a later time or shorten stays."
        } else if playbackState == .paused {
            warning = "Paused. Resume to keep this arrival time."
        } else { warning = nil }
        let adjustment = ArrivalAdjustment(speedMultiplier: plan.speedMultiplier,
            skippedTrafficLightCount: greenLightIDs.count, isFeasible: plan.isFeasible, warning: warning)
        if arrivalAdjustment != adjustment { arrivalAdjustment = adjustment }
    }

    /// Metadata is optional and may arrive after Go. Identity prevents an old
    /// network response from modifying an edited/replaced route. Accepted
    /// progress and pending visits remain untouched. An explicit lights-off
    /// preference also releases the current red, including one reached by a
    /// location update that was already in flight when the preference changed.
    @discardableResult
    func applyRoadMetadata(_ metadataRoute: PlannedRoute, clearCurrentTrafficLight: Bool = false) -> Bool {
        guard var route = plannedRoute, route.id == metadataRoute.id else { return false }
        if pendingMovementDistance != nil {
            // Commit speed, lights and deadline pacing together after the device
            // accepts or rejects the pending point. Publishing only the speed
            // profile here would combine new limits with an old pace/ETA.
            // Later cumulative batches replace the data, but must not discard
            // an explicit request to release the traffic-light wait.
            pendingRoadMetadata = PendingRoadMetadata(route: metadataRoute,
                clearCurrentTrafficLight: clearCurrentTrafficLight || (pendingRoadMetadata?.clearCurrentTrafficLight ?? false))
            return true
        }
        // A progressive provider may return its final callback's exact value.
        // Skip the duplicate publication and profile rebuild, not an explicit
        // change to a current wait.
        if !clearCurrentTrafficLight, route.speedSegments == metadataRoute.speedSegments,
           route.trafficLights == metadataRoute.trafficLights { return true }
        route.speedSegments = metadataRoute.speedSegments
        // Prefer stable IDs. For batches using different IDs, pair the old
        // and new positions once in route order. This avoids a quadratic
        // scan and prevents a new light from stealing a known green's ID.
        let incoming = metadataRoute.trafficLights.filter { $0.distance.isFinite }.sorted { $0.distance < $1.distance }
        let stableIDs = Set(route.trafficLights.map(\.id)).intersection(incoming.map(\.id))
        let knownLights = route.trafficLights.filter {
            $0.distance.isFinite && !stableIDs.contains($0.id)
        }.sorted { $0.distance < $1.distance }
        var index = 0
        route.trafficLights = incoming.map { light in
            guard !stableIDs.contains(light.id) else { return light }
            while index < knownLights.count, knownLights[index].distance <= light.distance - 2 { index += 1 }
            guard index < knownLights.count, abs(knownLights[index].distance - light.distance) < 2 else { return light }
            defer { index += 1 }
            return TrafficLightDecision(id: knownLights[index].id, distance: light.distance,
                                        delaySeconds: light.delaySeconds, sourceNode: light.sourceNode,
                                        sourceVisit: light.sourceVisit)
        }
        plannedRoute = route
        roadSpeedProfile = RouteSpeedProfile(segments: route.speedSegments, length: geometry.length)
        let pendingVisits = timingEvents.dropFirst(nextTimingEvent).filter {
            if case .stop = $0.kind { return true }
            return false
        }
        let futureLights = route.timingEvents(upTo: geometry.length).filter { event in
            guard let id = event.trafficLightID, !reachedLightIDs.contains(id) else { return false }
            return event.distance > traveled + 0.000_001
        }.map { event in
            var event = event
            if let id = event.trafficLightID, greenLightIDs.contains(id) { event.seconds = 0 }
            return event
        }
        timingEvents = (futureLights + pendingVisits).enumerated().sorted {
            $0.element.distance == $1.element.distance ? $0.offset < $1.offset : $0.element.distance < $1.element.distance
        }.map(\.element)
        nextTimingEvent = 0
        if clearCurrentTrafficLight, currentWait?.kind == .trafficLight {
            skipCurrentWait()
        } else {
            refreshArrivalAdjustment()
        }
        return true
    }

    func endPlayback() async {
        let id = beginAction()
        await waitForTransport()
        guard actionID == id else { return }
        clearPlaybackRoute()
        holdPosition()
    }

    func restoreRealLocation() async {
        let id = beginAction()
        guard let result = await transmit(nil, valid: { self.actionID == id }) else { return }
        guard actionID == id else { return }
        if result.code != 0 {
            playbackError = "Restore failed (error \(result.code)). The last simulated location may still be active. Check the connection and try again."
            holdPosition()
        } else { playbackError = nil }
    }

    private func stopHolding() { holdTask?.cancel(); holdTask = nil }

    private func holdPosition() {
        stopHolding()
        guard coordinate != nil else { return }
        holdTask = Task { @MainActor in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(holdInterval)) } catch { return }
                await waitForTransport()
                guard !Task.isCancelled, let point = coordinate else { return }
                guard let result = await transmit(point) else { return }
                guard !Task.isCancelled else { return }
                if result.code != 0 {
                    if playbackState == .playing, currentWait != nil {
                        settleWait(); waitClock = nil
                        playbackTask?.cancel(); playbackTask = nil
                        playbackState = .paused
                    }
                    playbackError = "Could not hold location (error \(result.code)). Check the device connection."
                    return
                }
            }
        }
    }

    private func clearPlaybackRoute() {
        plannedRoute = nil; clearRoute(); geometry = RouteGeometry([])
        traveled = 0; playbackState = .idle
        timingEvents = []; nextTimingEvent = 0; currentWait = nil; waitClock = nil
        pendingRoadMetadata = nil
        roadSpeedProfile = RouteSpeedProfile(segments: [], length: 0)
        greenLightIDs = []; reachedLightIDs = []; currentLight = nil; arrivalAdjustment = nil; adjustedSpeedMultiplier = 1
    }

    private func finishRestoration() {
        stopHolding(); pauseResending(); clearPlaybackRoute()
        let wasActive = isActive
        isActive = false; coordinate = nil
        if managesBackground, wasActive {
            BackgroundAudioManager.shared.requestStop()
            BackgroundLocationManager.shared.requestStop()
        }
    }

    var remainingStops: [SimulationStop] {
        guard let route = plannedRoute else { return [] }
        return zip(route.stops.dropFirst(), route.stopDistances).filter { $0.1 > traveled + 0.000_001 }.map { $0.0 }
    }
    var remainingDistance: Double { max(0, geometry.length - traveled) }

    // Preserve upstream lifecycle entry points used by external location actions.
    func start(at coordinate: CLLocationCoordinate2D) {
        // Each publication is also a receipt for an accepted hold refresh.
        self.coordinate = coordinate
        if !isActive {
            isActive = true
            if managesBackground {
                BackgroundAudioManager.shared.requestStart()
                BackgroundLocationManager.shared.requestStart()
            }
        }
    }
    func startResending(at coordinate: CLLocationCoordinate2D, _ operation: @escaping () -> Void) {
        start(at: coordinate); pauseResending()
        let timer = Timer(timeInterval: 4, repeats: true) { _ in operation() }
        RunLoop.main.add(timer, forMode: .common); resendTimer = timer
    }
    func startRoute(at coordinate: CLLocationCoordinate2D, coordinates: [CLLocationCoordinate2D]) -> UUID {
        let id = UUID(); routeID = id; routeCoordinates = coordinates; start(at: coordinate); return id
    }
    func isCurrentRoute(_ id: UUID) -> Bool { routeID == id }
    func clearRoute() { routeID = nil; routeCoordinates = nil }
    func pauseResending() { resendTimer?.invalidate(); resendTimer = nil }
    func updateCoordinate(_ coordinate: CLLocationCoordinate2D) { self.coordinate = coordinate }
    func stop() {
        let id = beginAction()
        Task { @MainActor in
            await waitForTransport()
            guard actionID == id else { return }
            finishRestoration()
        }
    }
}
