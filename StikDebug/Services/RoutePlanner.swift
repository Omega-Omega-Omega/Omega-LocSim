import MapKit

struct SimulationStop: Identifiable {
    let id: UUID
    var title: String
    var coordinate: CLLocationCoordinate2D
    /// A visit at an intermediate stop. The final destination holds until End or Restore.
    var dwellSeconds: TimeInterval
    init(title: String, coordinate: CLLocationCoordinate2D, dwellSeconds: TimeInterval = 0) {
        id = UUID(); self.title = title; self.coordinate = coordinate
        self.dwellSeconds = dwellSeconds
    }
}

struct PlannedRoute {
    var id = UUID()
    var coordinates: [CLLocationCoordinate2D]
    var stopDistances: [Double]
    var stops: [SimulationStop]
    var departureDate: Date? = nil
    var arrivalDate: Date? = nil
    /// Sampled once during route planning. Zero-delay entries represent green lights.
    var trafficLights: [TrafficLightDecision] = []
    var speedSegments: [RouteSpeedSegment] = []
    /// Estimates from the existing directions response. The road matcher uses
    /// these only for gaps. They never count as mapped limits.
    var speedHints: [RouteSpeedSegment] = []
    /// Trimming the same geometry changes request identity, not its signals.
    var roadSampleSeed: UUID? = nil
    var distance: Double { stopDistances.last ?? 0 }

    /// A zero probability makes every known visit green without discarding the
    /// source and visit IDs needed for resampling during a provider outage.
    mutating func clearRedWaits(keepSignals: Bool) {
        guard keepSignals else { trafficLights.removeAll(); return }
        for index in trafficLights.indices { trafficLights[index].delaySeconds = 0 }
    }

    /// Validate the entire path before replacing a live trip or sending any
    /// point. Distinct stops can sometimes snap to the same road coordinate.
    var playableGeometry: RouteGeometry? {
        guard coordinates.count > 1, coordinates.allSatisfy(CLLocationCoordinate2DIsValid) else { return nil }
        let shape = RouteGeometry(coordinates)
        return shape.length.isFinite && shape.length > 0 ? shape : nil
    }

    var plannedDelaySeconds: TimeInterval { timingEvents.reduce(0) { $0 + $1.seconds } }
    func duration(atSpeed speed: Double, useRoadSpeeds: Bool = true) -> TimeInterval {
        let profile = RouteSpeedProfile(segments: useRoadSpeeds ? speedSegments : [], length: distance)
        return profile.duration(from: 0, to: distance, fallbackSpeed: speed) + plannedDelaySeconds
    }
    func waitingUntilDeparture(at date: Date = Date()) -> TimeInterval {
        max(0, departureDate?.timeIntervalSince(date) ?? 0)
    }
}

/// MapKit provides one expected travel time per leg and maneuver distances,
/// but no posted speed limits. Use the average pace when it is plausible.
/// On a highway leg, distribute the time between longer runs and shorter
/// approaches, avoiding language-dependent parsing of maneuver instructions.
struct RouteLegEstimate {
    let distance: Double
    let expectedTravelTime: TimeInterval
    let hasHighways: Bool
    let stepDistances: [Double]

    func speedHints(from start: Double, to end: Double) -> [RouteSpeedSegment] {
        guard distance.isFinite, distance >= 150, expectedTravelTime.isFinite, expectedTravelTime > 0,
              end > start, (0.8...1.2).contains((end - start) / distance) else { return [] }
        let average = distance / expectedTravelTime
        guard (2...40).contains(average) else { return [] }
        let steps = stepDistances.filter { $0.isFinite && $0 > 0 }
        let total = steps.reduce(0, +)
        let throughDistance = steps.filter { $0 >= 1_500 }.reduce(0, +)
        let maximum = 75 * 0.44704
        guard hasHighways, average >= 12, (0.9...1.1).contains(total / distance),
              throughDistance > 0, throughDistance < total else {
            return [.init(startDistance: start, endDistance: end, metersPerSecond: min(average, maximum), isEstimated: true)]
        }
        // Allow up to twice the pace on long runs, without accelerating a
        // short approach to freeway speeds when the trip is mostly highway.
        let throughSpeed = min(maximum, average * (2 - throughDistance / total))
        let approachSpeed = throughSpeed / 2
        var hints: [RouteSpeedSegment] = []
        var offset = 0.0
        for step in steps {
            let speed = step >= 1_500 ? throughSpeed : approachSpeed
            let previous = hints.last?.endDistance ?? start
            offset += step
            let next = start + (end - start) * (offset / total)
            if hints.last?.metersPerSecond == speed {
                hints[hints.count - 1].endDistance = next
            } else {
                hints.append(.init(startDistance: previous, endDistance: next, metersPerSecond: speed, isEstimated: true))
            }
        }
        return hints
    }
}

@MainActor
protocol RouteLegRequest: AnyObject {
    var estimate: RouteLegEstimate? { get }
    func coordinates() async throws -> [CLLocationCoordinate2D]
    func cancel()
}

extension RouteLegRequest {
    var estimate: RouteLegEstimate? { nil }
}

@MainActor
private final class MapKitLegRequest: RouteLegRequest {
    private let directions: MKDirections
    private(set) var estimate: RouteLegEstimate?

    init(start: SimulationStop, end: SimulationStop) {
        func mapItem(at point: CLLocationCoordinate2D) -> MKMapItem {
            if #available(iOS 26, macOS 26, *) {
                return MKMapItem(location: CLLocation(latitude: point.latitude, longitude: point.longitude), address: nil)
            } else {
                return MKMapItem(placemark: MKPlacemark(coordinate: point))
            }
        }
        let request = MKDirections.Request()
        request.source = mapItem(at: start.coordinate)
        request.destination = mapItem(at: end.coordinate)
        request.transportType = .automobile
        directions = MKDirections(request: request)
    }

    func coordinates() async throws -> [CLLocationCoordinate2D] {
        let response = try await directions.calculate()
        guard let route = response.routes.first else { throw URLError(.resourceUnavailable) }
        if route.transportType == .automobile {
            estimate = RouteLegEstimate(distance: route.distance, expectedTravelTime: route.expectedTravelTime,
                                        hasHighways: route.hasHighways, stepDistances: route.steps.map(\.distance))
        }
        var points = Array(repeating: CLLocationCoordinate2D(), count: route.polyline.pointCount)
        route.polyline.getCoordinates(&points, range: NSRange(location: 0, length: points.count))
        return points
    }

    func cancel() { directions.cancel() }
}

@MainActor
final class RoutePlanner {
    typealias LegRequestFactory = @MainActor (SimulationStop, SimulationStop) -> any RouteLegRequest

    private struct CachedLeg {
        let points: [CLLocationCoordinate2D]
        let estimate: RouteLegEstimate?
        let loadedAt = Date()
    }

    private var cache: [String: CachedLeg] = [:]
    private var pending: (any RouteLegRequest)?
    private var calculationID: UUID?
    private let makeLegRequest: LegRequestFactory

    init(makeLegRequest: @escaping LegRequestFactory = { MapKitLegRequest(start: $0, end: $1) }) {
        self.makeLegRequest = makeLegRequest
    }

    func cancel() {
        calculationID = nil
        pending?.cancel()
        pending = nil
    }

    func calculate(stops: [SimulationStop]) async throws -> PlannedRoute {
        try Task.checkCancellation()
        cancel()
        guard stops.count >= 2, stops.allSatisfy({ CLLocationCoordinate2DIsValid($0.coordinate) }) else {
            throw URLError(.badURL)
        }
        let id = UUID()
        calculationID = id
        defer {
            if calculationID == id {
                pending = nil
                calculationID = nil
            }
        }
        var coordinates: [CLLocationCoordinate2D] = []
        var distances: [Double] = []
        var hints: [RouteSpeedSegment] = []
        var total = 0.0
        for (start, end) in zip(stops, stops.dropFirst()) {
            try checkCurrentCalculation(id)
            let key = "\(start.coordinate.latitude),\(start.coordinate.longitude):\(end.coordinate.latitude),\(end.coordinate.longitude)"
            let leg: CachedLeg
            if let saved = cache[key], Date().timeIntervalSince(saved.loadedAt) < 1_800 {
                leg = saved
            } else {
                let request = makeLegRequest(start, end)
                pending = request
                let points: [CLLocationCoordinate2D]
                do {
                    points = try await withTaskCancellationHandler {
                        try await request.coordinates()
                    } onCancel: {
                        // Cancel this request only: a later calculation may already own pending.
                        Task { @MainActor in request.cancel() }
                    }
                } catch {
                    try checkCurrentCalculation(id)
                    throw error
                }
                try checkCurrentCalculation(id)
                guard points.count > 1 else { throw URLError(.zeroByteResource) }
                guard points.allSatisfy(CLLocationCoordinate2DIsValid) else { throw URLError(.badServerResponse) }
                pending = nil
                leg = CachedLeg(points: points, estimate: request.estimate)
                if cache.count >= 64, let oldest = cache.min(by: { $0.value.loadedAt < $1.value.loadedAt })?.key {
                    cache[oldest] = nil
                }
                cache[key] = leg
            }
            var legStart = total
            for (index, point) in leg.points.enumerated() {
                if let previous = coordinates.last {
                    total += CLLocation(latitude: previous.latitude, longitude: previous.longitude)
                        .distance(from: CLLocation(latitude: point.latitude, longitude: point.longitude))
                }
                // A connector between two snapped legs isn't covered by either estimate.
                if index == 0 { legStart = total }
                coordinates.append(point)
            }
            if let estimate = leg.estimate {
                hints += estimate.speedHints(from: legStart, to: total)
            }
            distances.append(total)
        }
        try checkCurrentCalculation(id)
        guard total.isFinite, total > 0 else { throw URLError(.zeroByteResource) }
        return PlannedRoute(coordinates: coordinates, stopDistances: distances, stops: stops, speedHints: hints)
    }

    private func checkCurrentCalculation(_ id: UUID) throws {
        try Task.checkCancellation()
        guard calculationID == id else { throw CancellationError() }
    }
}

struct RouteGeometry {
    let points: [CLLocationCoordinate2D]
    let distances: [Double]
    init(_ points: [CLLocationCoordinate2D]) {
        self.points = points
        var distances = [0.0]
        for (a, b) in zip(points, points.dropFirst()) {
            distances.append(distances.last! + CLLocation(latitude: a.latitude, longitude: a.longitude)
                .distance(from: CLLocation(latitude: b.latitude, longitude: b.longitude)))
        }
        self.distances = points.isEmpty ? [] : distances
    }
    var length: Double { distances.last ?? 0 }

    /// First stored vertex strictly beyond the accepted point. Skip duplicates
    /// where MapKit legs meet so the leading edge stays on the moving marker.
    private func nextVertex(after distance: Double) -> Int {
        var low = 0, high = distances.count
        while low < high {
            let mid = (low + high) / 2
            if distances[mid] <= distance { low = mid + 1 } else { high = mid }
        }
        return low
    }

    func remainingCoordinates(from distance: Double) -> [CLLocationCoordinate2D] {
        guard distance < length, let point = coordinate(at: distance) else { return [] }
        guard distance > 0 else { return points }
        return [point] + points[nextVertex(after: distance)...]
    }

    func coordinate(at distance: Double) -> CLLocationCoordinate2D? {
        guard let first = points.first else { return nil }
        if distance <= 0 { return first }
        guard distance < length else { return points.last }
        let low = nextVertex(after: distance)
        if distances[low - 1] == distance { return points[low - 1] }
        let span = distances[low] - distances[low - 1]
        let fraction = span > 0 ? (distance - distances[low - 1]) / span : 1
        let a = points[low - 1], b = points[low]
        var delta = b.longitude - a.longitude
        if delta > 180 { delta -= 360 }; if delta < -180 { delta += 360 }
        let longitude = (a.longitude + delta * fraction + 540).truncatingRemainder(dividingBy: 360) - 180
        return CLLocationCoordinate2D(latitude: a.latitude + (b.latitude - a.latitude) * fraction, longitude: longitude)
    }
}

extension PlannedRoute {
    /// Trim a preview from the live accepted position, keeping route distances
    /// and timing metadata in the same coordinate system. A far-off preview must
    /// be replanned on roads instead of drawing a long straight-line shortcut.
    func rebased(at point: CLLocationCoordinate2D, omittingStopIDs: Set<UUID> = []) -> PlannedRoute? {
        let allVisits = Array(zip(stops.dropFirst(), stopDistances))
        guard let firstPendingIndex = allVisits.firstIndex(where: { !omittingStopIDs.contains($0.0.id) }) else { return nil }
        // Removing an interior stop changes road choice. Replan rather than
        // retaining the old detour through a stop that is no longer pending.
        guard !allVisits.dropFirst(firstPendingIndex).contains(where: { omittingStopIDs.contains($0.0.id) }) else { return nil }
        let visits = Array(allVisits.dropFirst(firstPendingIndex))
        let lowerBound = firstPendingIndex > 0 ? allVisits[firstPendingIndex - 1].1 : 0
        let geometry = RouteGeometry(coordinates)
        guard let projection = geometry.projection(of: point, from: lowerBound, upTo: visits[0].1), projection.offset <= 35 else { return nil }
        let tail = zip(coordinates, geometry.distances).filter { $0.1 > projection.distance + 0.000_001 }.map(\.0)
        let newCoordinates = [point, projection.coordinate] + tail
        let connector = CLLocation(latitude: point.latitude, longitude: point.longitude)
            .distance(from: CLLocation(latitude: projection.coordinate.latitude, longitude: projection.coordinate.longitude))
        let shift = connector - projection.distance
        var replacement = self
        // Old enrichment requests refer to the original distance system.
        replacement.id = UUID()
        replacement.roadSampleSeed = roadSampleSeed ?? id
        replacement.coordinates = newCoordinates
        replacement.stops = [SimulationStop(title: "Simulated Location", coordinate: point)] + visits.map(\.0)
        replacement.stopDistances = visits.map { max(0, $0.1 + shift) }
        replacement.trafficLights = trafficLights.filter { $0.distance > projection.distance + 0.000_001 }.map {
            var light = $0; light.distance += shift; return light
        }
        func trimmed(_ segments: [RouteSpeedSegment]) -> [RouteSpeedSegment] {
            segments.compactMap { original in
                guard original.endDistance > projection.distance else { return nil }
                var segment = original
                segment.startDistance = max(connector, segment.startDistance + shift)
                segment.endDistance += shift
                return segment
            }
        }
        replacement.speedSegments = trimmed(speedSegments)
        replacement.speedHints = trimmed(speedHints)
        return replacement
    }
}

extension RouteGeometry {
    struct Projection {
        let coordinate: CLLocationCoordinate2D
        let distance: Double
        let offset: Double
    }

    /// Search only the next leg so a looping route cannot jump to a later lap.
    func projection(of point: CLLocationCoordinate2D, from lowerBound: Double = 0, upTo limit: Double) -> Projection? {
        guard points.count > 1 else { return nil }
        var best: Projection?
        var candidates: [Projection] = []
        let longitudeScale = cos(point.latitude * .pi / 180)
        func longitudeDelta(_ value: Double) -> Double {
            var delta = value - point.longitude
            if delta > 180 { delta -= 360 }; if delta < -180 { delta += 360 }
            return delta * longitudeScale
        }
        for index in 1..<points.count where distances[index - 1] <= limit && distances[index] >= lowerBound {
            let a = points[index - 1], b = points[index]
            let ax = longitudeDelta(a.longitude), ay = a.latitude - point.latitude
            let bx = longitudeDelta(b.longitude), by = b.latitude - point.latitude
            let dx = bx - ax, dy = by - ay
            let squared = dx * dx + dy * dy
            let span = distances[index] - distances[index - 1]
            let upper = span > 0 ? min(1, max(0, limit - distances[index - 1]) / span) : 0
            let lower = span > 0 ? max(0, min(1, (lowerBound - distances[index - 1]) / span)) : 0
            let fraction = squared > 0 ? min(upper, max(lower, -(ax * dx + ay * dy) / squared)) : lower
            let distance = distances[index - 1] + fraction * span
            guard let coordinate = coordinate(at: distance) else { continue }
            let offset = CLLocation(latitude: point.latitude, longitude: point.longitude)
                .distance(from: CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude))
            let candidate = Projection(coordinate: coordinate, distance: distance, offset: offset)
            candidates.append(candidate)
            if best == nil || offset < best!.offset { best = candidate }
        }
        // A single road leg can double back over itself. Coordinates alone do
        // not identify which pass is current, so ambiguous projections replan.
        if let best, candidates.contains(where: {
            $0.offset <= best.offset + 2 && abs($0.distance - best.distance) > 35
        }) { return nil }
        return best
    }
}
