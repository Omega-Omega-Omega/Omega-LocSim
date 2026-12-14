
    // Simulator review fixtures only; never copied into the device target.
    init() {
        let args = ProcessInfo.processInfo.arguments
        let start = SimulationStop(title: "Apple Park", coordinate: .init(latitude: 37.3349, longitude: -122.0090))
        let middle = SimulationStop(title: "Visitor Center", coordinate: .init(latitude: 37.3328, longitude: -122.0054), dwellSeconds: 60)
        let finish = SimulationStop(title: "Cupertino Library", coordinate: .init(latitude: 37.3172, longitude: -122.0286))
        _camera = State(initialValue: .region(MKCoordinateRegion(center: start.coordinate, latitudinalMeters: 5000, longitudinalMeters: 5000)))
        if args.contains("--seed") {
            let suite = "com.omega.locsim.preview.ui33"
            let defaults = UserDefaults(suiteName: suite)!
            defaults.removePersistentDomain(forName: suite)
            let lib = OmegaPlaceLibrary(defaults: defaults)
            lib.savePin(kind: .home, place: start)
            lib.savePin(kind: .work, place: middle)
            lib.savePin(kind: .school, name: "School", place: finish)
            lib.recordSpot(middle)
            lib.recordRoute([start, middle, finish])
            _ = lib.saveRoute(stops: [start, finish], name: "Afternoon Drive")
            _ = lib.saveRoute(stops: [start, middle, finish], name: "Campus Stops")
            _library = StateObject(wrappedValue: lib)
        }
        if args.contains("--fixture-legs") { _planner = State(initialValue: RoutePlanner(makeLegRequest: { MotionReviewLegRequest(start: $0, end: $1) })) }
        if args.contains("--motion-autotest") {
            _planner = State(initialValue: RoutePlanner(makeLegRequest: { MotionReviewLegRequest(start: $0, end: $1) }))
            _detent = State(initialValue: .large)
        }
        if args.contains("--schedule") { _arriveBy = State(initialValue: true) }
        if args.contains("--expanded") { _detent = State(initialValue: .large) }
        if args.contains("--place") { _selected = State(initialValue: middle); _detent = State(initialValue: .height(250)) }
        if args.contains("--preview") || args.contains("--active") || args.contains("--timing") {
            let stops = [start, middle, finish]
            let geometry = RouteGeometry(stops.map(\.coordinate))
            let route = PlannedRoute(coordinates: stops.map(\.coordinate), stopDistances: Array(geometry.distances.dropFirst()), stops: stops)
            _stops = State(initialValue: stops)
            _preview = State(initialValue: route)
            _detent = State(initialValue: args.contains("--expanded") ? .large : .height(466))
        }
    }

    @State private var motionReviewStarted = false

    // Only the planner transport is faked. The review invokes the production
    // choose/build/remove/undo/play/edit/cancel/end/restore UI entry points.
    @MainActor private final class MotionReviewLegRequest: RouteLegRequest {
        let start: SimulationStop
        let end: SimulationStop
        private var cancelled = false
        init(start: SimulationStop, end: SimulationStop) { self.start = start; self.end = end }
        func coordinates() async throws -> [CLLocationCoordinate2D] {
            try await Task.sleep(for: .milliseconds(220))
            try Task.checkCancellation()
            if cancelled { throw CancellationError() }
            return [start.coordinate, end.coordinate]
        }
        func cancel() { cancelled = true }
    }

    @MainActor private func runMotionReview() async {
        guard !motionReviewStarted else { return }
        motionReviewStarted = true
        let started = Date.now
        var events: [[String: Any]] = []
        let output = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("motion-review.json")
        func record(_ stage: String, checks: [String: Bool] = [:]) {
            let event: [String: Any] = ["stage": stage, "elapsedSeconds": Date.now.timeIntervalSince(started),
                "playback": String(describing: session.playbackState), "traveledMeters": session.traveled,
                "stopTitles": stops.map(\.title), "selectedPlace": selected?.title ?? "",
                "editing": editing, "reduceMotion": reduceMotion,
                "reduceMotionSource": ProcessInfo.processInfo.arguments.contains("--reduce-motion") ? "forced application branch; system accessibility preference unchanged" : "system preference",
                "sheet": String(describing: sheetContentIdentity), "checks": checks]
            events.append(event)
            let allPassed = events.allSatisfy { ($0["checks"] as? [String: Bool] ?? [:]).values.allSatisfy { $0 } }
            let report: [String: Any] = ["complete": stage == "restored", "allPassed": allPassed,
                "transport": "simulator fake bridge and fixture route legs; no physical device", "events": events]
            if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: output, options: .atomic)
            }
        }
        func settle(_ seconds: Double = 1.8) async { try? await Task.sleep(for: .seconds(seconds)) }
        let start = SimulationStop(title: "Apple Park", coordinate: .init(latitude: 37.3349, longitude: -122.0090))
        let middle = SimulationStop(title: "Visitor Center", coordinate: .init(latitude: 37.3328, longitude: -122.0054), dwellSeconds: 60)
        let finish = SimulationStop(title: "Cupertino Library", coordinate: .init(latitude: 37.3172, longitude: -122.0286))
        roadMetadataAllowed = false
        await session.restoreRealLocation()
        cancelDraft(); selected = nil; setDetent(.large)
        await settle(); record("browse", checks: ["browsing": sheetContentIdentity == .browse])
        choose(middle)
        await settle(); record("place", checks: ["selected": selected?.id == middle.id])
        _ = await session.setStationary(start.coordinate)
        directions(to: middle)
        await settle()
        beginStopSearch(.addStop); choose(finish)
        await settle(); record("editor", checks: ["threeStops": stops.count == 3, "previewReady": preview != nil])
        let originalIDs = stops.map(\.id)
        if stops.count == 3 { removeStop(stops[1].id) }
        await settle(); record("removed", checks: ["twoStops": stops.count == 2, "undoAvailable": removedStop != nil])
        undoRemoveStop()
        await settle(); record("undo", checks: ["identitiesRestored": stops.map(\.id) == originalIDs])
        if stops.count == 3 {
            let id = stops[1].id
            moveStop(id, by: 1)
            await settle(0.08)
            moveStop(id, by: -1)
        }
        await settle(); record("interruptedReorder", checks: ["identitiesRestored": stops.map(\.id) == originalIDs])
        if let ready = preview { applyPreview(ready) }
        await settle(2.4); record("active", checks: ["playing": session.playbackState == .playing, "moving": session.traveled > 0])
        let originalSeed = session.plannedRoute.map { $0.roadSampleSeed ?? $0.id }
        let beforeEdit = session.traveled
        editRoute()
        await settle(2.4); record("editing", checks: ["playingWhileEditing": editing && session.playbackState == .playing,
            "continuedMoving": session.traveled > beforeEdit, "previewReady": preview != nil,
            "sameSignalDraw": originalSeed != nil && preview?.roadSampleSeed == originalSeed])
        let now = Date.now
        arriveBy = true
        arrivalDate = now.addingTimeInterval(7200)
        let prediction = previewArrival(duration: 600, at: now)
        arriveBy = false
        record("looseDeadline", checks: ["etaIsPredictedArrival": prediction != arrivalDate.formatted(date: .omitted, time: .shortened)])
        cancelDraft(); setDetent(compactDetent)
        await settle(); record("cancelEdit", checks: ["playing": session.playbackState == .playing, "tripVisible": tripIsVisible])
        for _ in 0..<3 {
            editRoute()
            await settle(0.08)
            cancelDraft(); setDetent(compactDetent)
            await settle(0.08)
        }
        await settle(); record("interruptedEdit", checks: ["playing": session.playbackState == .playing,
            "noDraft": !editing && preview == nil, "noError": error == nil])
        concludeRoute(restoring: false)
        await settle(); record("ended", checks: ["routeEnded": session.plannedRoute == nil, "holdingLocation": session.isActive])
        concludeRoute(restoring: true)
        await settle(); record("restored", checks: ["inactive": !session.isActive, "coordinateCleared": session.coordinate == nil,
            "noError": error == nil && session.playbackError == nil])
    }

    /// Optional public-street integration review. Uses MapKit for the shape
    /// and the packaged OSM index only for the road details.
    @MainActor private func runRoadReview() async {
        let args = ProcessInfo.processInfo.arguments
        let start = SimulationStop(title: "Central Avenue", coordinate: .init(latitude: 33.50947, longitude: -112.07257))
        let end = SimulationStop(title: "Scottsdale Road", coordinate: .init(latitude: 33.50950, longitude: -111.97201))
        let output = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("roads-review.json")
        var checks = [String: Bool]()
        var evidence = [String: String]()
        func record(_ name: String, _ success: Bool, _ value: String = "") {
            checks[name] = success
            evidence[name] = value
            let item: [String: Any] = ["checks":checks, "values":evidence,
                "complete":name == "restored", "allPassed":checks.values.allSatisfy { $0 }]
            try? JSONSerialization.data(withJSONObject: item, options: [.prettyPrinted, .sortedKeys]).write(to: output)
        }
        func wait(_ seconds: Double) async { try? await Task.sleep(for: .seconds(seconds)) }
        roadMetadataAllowed = false
        mappedTrafficLights = true
        redLightProbability = 0.5
        session.useRoadSpeeds = true
        moveCamera(to: .region(MKCoordinateRegion(center: start.coordinate, latitudinalMeters: 3500, longitudinalMeters: 3500)))
        let demo = args.contains("--road-demo")
        await wait(demo ? 5 : 2)
        if demo {
            setDetent(.large)
            await wait(2.4)
            choose(end, subtitle: "Camelback Road")
            await wait(3.2)
        }
        loadRoute([start, end])
        for _ in 0..<150 {
            if let preview, roadMetadataRequests[preview.id]?.isLoading == false { break }
            if error != nil { break }
            await wait(0.2)
        }
        guard let route = preview else { record("MapKit route", false, error ?? "timeout"); return }
        let req = roadMetadataRequests[route.id]
        record("MapKit route", route.distance > 8000, "\(Int(route.distance)) m")
        record("offline mapping", req?.source == .offline && (req?.mappedLimitFraction ?? 0) > 0.5, "\(req?.mappedLimitFraction ?? 0)")
        record("mapped lights", route.trafficLights.count > 5, "\(route.trafficLights.count)")
        record("preview markers", previewSignals.count == plannedReds(route).count, "\(previewSignals.count)")
        if args.contains("--preview-only") { return }
        await wait(3.5)
        openTiming(forActiveRoute: false)
        await wait(2.4)
        redLightProbability = 0
        await wait(demo ? 2.5 : 1.5)
        let zero = preview.map { previewDuration($0) } ?? 0
        record("all green", preview?.trafficLights.count == route.trafficLights.count && previewSignals.isEmpty, "\(zero)")
        redLightProbability = 1
        await wait(demo ? 2.5 : 1.5)
        guard let allRed = preview else { return }
        record("all red", previewSignals.count == route.trafficLights.count, "\(previewSignals.count)")
        record("ETA includes delays", abs(previewDuration(allRed) - zero - allRed.plannedDelaySeconds) < 0.1 && allRed.plannedDelaySeconds > 0)
        setDetent(previewDetent); requestSheetScroll(.top)
        await wait(demo ? 2.5 : 1.5)
        applyPreview(allRed)
        await wait(demo ? 5 : 3)
        record("automatic playback", session.currentRoadSegment != nil && session.traveled > 0, liveSpeedSource)
        session.updateArrivalDate(.now.addingTimeInterval(zero + 12))
        await wait(demo ? 4 : 2)
        record("Arrive By", session.remainingDuration <= zero + 13 && session.arrivalAdjustment?.isFeasible == true,
               "\(session.remainingDuration) remaining")
        session.pausePlayback()
        await wait(1.5)
        record("paused", session.playbackState == .paused)
        session.resumePlayback()
        await wait(1.5)
        record("resumed", session.playbackState == .playing)
        concludeRoute(restoring: true)
        await wait(2)
        record("restored", !session.isActive && session.coordinate == nil)
    }
