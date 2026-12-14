import Foundation

struct RouteSpeedSegment: Equatable {
    var startDistance: Double
    var endDistance: Double
    var metersPerSecond: Double
    var isEstimated: Bool = false
}

/// A normalized, non-overlapping profile. Gaps use the user's fallback speed.
/// Integrating time across boundaries prevents a high-speed tick from carrying
/// the previous road's speed into a slower road.
struct RouteSpeedProfile {
    private struct Entry {
        let segment: RouteSpeedSegment
        /// Cumulative non-gap totals through the end of this segment.
        let distance: Double
        let duration: TimeInterval
    }
    private let entries: [Entry]
    private let fastest: Double

    init(segments: [RouteSpeedSegment], length: Double) {
        var normalized: [Entry] = []
        normalized.reserveCapacity(segments.count)
        var cursor = 0.0, maximum = 0.0, covered = 0.0, seconds = 0.0
        for var segment in segments.sorted(by: { $0.startDistance < $1.startDistance }) {
            guard segment.startDistance.isFinite, segment.endDistance.isFinite,
                  segment.metersPerSecond.isFinite, segment.metersPerSecond > 0 else { continue }
            segment.metersPerSecond = max(0.1, segment.metersPerSecond)
            segment.startDistance = max(cursor, segment.startDistance, 0)
            segment.endDistance = min(length, segment.endDistance)
            guard segment.endDistance > segment.startDistance else { continue }
            let size = segment.endDistance - segment.startDistance
            covered += size
            seconds += size / segment.metersPerSecond
            maximum = max(maximum, segment.metersPerSecond)
            normalized.append(Entry(segment: segment, distance: covered, duration: seconds))
            cursor = segment.endDistance
        }
        entries = normalized
        fastest = maximum
    }

    private func safeSpeed(_ speed: Double) -> Double { speed.isFinite ? max(0.1, speed) : 0.1 }

    private func firstIndex(after distance: Double) -> Int {
        var low = 0, high = entries.count
        while low < high {
            let mid = (low + high) / 2
            if entries[mid].segment.endDistance <= distance { low = mid + 1 } else { high = mid }
        }
        return low
    }

    func segment(at distance: Double) -> RouteSpeedSegment? {
        let index = firstIndex(after: distance)
        guard index < entries.count, entries[index].segment.startDistance <= distance else { return nil }
        return entries[index].segment
    }

    func speed(at distance: Double, fallbackSpeed: Double) -> Double {
        segment(at: distance)?.metersPerSecond ?? safeSpeed(fallbackSpeed)
    }

    private func totals(through distance: Double) -> (covered: Double, seconds: Double) {
        let index = firstIndex(after: distance)
        if index < entries.count, entries[index].segment.startDistance < distance {
            let entry = entries[index]
            let excess = entry.segment.endDistance - distance
            return (entry.distance - excess, entry.duration - excess / entry.segment.metersPerSecond)
        }
        if index == 0 { return (0, 0) }
        return (entries[index - 1].distance, entries[index - 1].duration)
    }

    func duration(from start: Double, to end: Double, fallbackSpeed: Double,
                  multiplier: Double = 1, maximumSpeed: Double = .greatestFiniteMagnitude) -> TimeInterval {
        guard end > start else { return 0 }
        let from = totals(through: start), to = totals(through: end)
        let gap = max(0, (end - start) - (to.covered - from.covered))
        let gapTime = gap / min(maximumSpeed, safeSpeed(fallbackSpeed) * multiplier)
        // The usual ETA needs two binary lookups, independent of the number
        // of roads ahead. Only a deadline hitting the pace cap needs a scan.
        if fastest * multiplier <= maximumSpeed {
            return gapTime + max(0, to.seconds - from.seconds) / multiplier
        }
        var result = gapTime
        for entry in entries[firstIndex(after: start)...] {
            let segment = entry.segment
            guard segment.startDistance < end else { break }
            let distance = min(end, segment.endDistance) - max(start, segment.startDistance)
            result += distance / min(maximumSpeed, segment.metersPerSecond * multiplier)
        }
        return result
    }

    func advance(from start: Double, seconds: TimeInterval, upTo end: Double, fallbackSpeed: Double,
                 multiplier: Double = 1, maximumSpeed: Double = .greatestFiniteMagnitude) -> Double {
        guard end > start, seconds > 0 else { return start }
        let fallback = min(maximumSpeed, safeSpeed(fallbackSpeed) * multiplier)
        var remaining = seconds, cursor = start
        // Consume only the pieces touched by this playback tick. Never build
        // an array of every speed change still ahead of the dot.
        for entry in entries[firstIndex(after: start)...] {
            let piece = entry.segment
            if piece.startDistance >= end { break }
            if cursor < piece.startDistance {
                let gap = (piece.startDistance - cursor) / fallback
                if remaining <= gap { return min(piece.startDistance, cursor + remaining * fallback) }
                remaining -= gap
                cursor = piece.startDistance
            }
            let speed = min(maximumSpeed, piece.metersPerSecond * multiplier)
            let boundary = min(end, piece.endDistance)
            let duration = (boundary - cursor) / speed
            if remaining <= duration { return min(boundary, cursor + remaining * speed) }
            remaining -= duration
            cursor = boundary
            if cursor >= end { return end }
        }
        return min(end, cursor + remaining * fallback)
    }
}

struct TrafficLightDecision: Identifiable, Equatable {
    let id: UUID
    var distance: Double
    var delaySeconds: TimeInterval
    /// Preserve which pass through a mapped intersection this decision belongs
    /// to when an edit trims an earlier lap from the remaining route.
    var sourceNode: Int64?
    var sourceVisit: Int?

    init(id: UUID = UUID(), distance: Double, delaySeconds: TimeInterval,
         sourceNode: Int64? = nil, sourceVisit: Int? = nil) {
        self.id = id
        self.distance = distance
        self.delaySeconds = delaySeconds
        self.sourceNode = sourceNode
        self.sourceVisit = sourceVisit
    }
}

struct SimulationWait: Equatable {
    enum Kind: Equatable {
        case departure
        case stop(title: String)
        case trafficLight
    }
    let kind: Kind
    var remainingSeconds: TimeInterval
}

struct RouteTimingEvent {
    let distance: Double
    let kind: SimulationWait.Kind
    var seconds: TimeInterval
    var trafficLight: TrafficLightDecision? = nil
    var trafficLightID: UUID? { trafficLight?.id }
}

extension PlannedRoute {
    /// The destination is intentionally excluded: arrival already holds indefinitely.
    /// Stable sorting makes co-located lights and stops run once, in a fixed order.
    var timingEvents: [RouteTimingEvent] { timingEvents(upTo: distance) }

    func timingEvents(upTo length: Double) -> [RouteTimingEvent] {
        var events: [RouteTimingEvent] = trafficLights.compactMap { light in
            guard light.distance.isFinite, light.distance >= 0, light.distance <= length,
                  light.delaySeconds.isFinite, light.delaySeconds > 0 else { return nil }
            return RouteTimingEvent(distance: light.distance, kind: .trafficLight,
                                    seconds: min(90, max(5, light.delaySeconds)), trafficLight: light)
        }
        if stops.count > 2 {
            for index in 1..<(stops.count - 1) where index - 1 < stopDistances.count {
                let stop = stops[index]
                let distance = stopDistances[index - 1]
                guard distance.isFinite, distance >= 0, distance <= length,
                      stop.dwellSeconds.isFinite, stop.dwellSeconds > 0 else { continue }
                events.append(RouteTimingEvent(distance: distance, kind: .stop(title: stop.title),
                                               seconds: min(86_400, stop.dwellSeconds)))
            }
        }
        return events.enumerated().sorted {
            $0.element.distance == $1.element.distance ? $0.offset < $1.offset : $0.element.distance < $1.element.distance
        }.map(\.element)
    }
}

/// A bounded simulator deadline, never a promise about a real journey or a
/// disconnected device. Waits at destinations and user pauses remain authoritative.
struct ArrivalAdjustment: Equatable {
    static let maximumSpeedMetersPerSecond = 111.76 // 250 mph, simulator ceiling
    let speedMultiplier: Double
    let skippedTrafficLightCount: Int
    let isFeasible: Bool
    let warning: String?
}

/// Deterministic, minimal-count red-light removal. Longest waits are removed
/// first, with route order breaking ties; speed changes are a last resort.
struct ArrivalTimingPlan {
    let skippedLightIndices: Set<Int>
    let speedMultiplier: Double
    let isFeasible: Bool

    init(availableSeconds: TimeInterval, fixedWaitSeconds: TimeInterval,
         redLightSeconds: [TimeInterval], travelDuration: (Double) -> TimeInterval) {
        let available = availableSeconds.isFinite ? availableSeconds : 0
        let baseTravel = travelDuration(1)
        var delay = redLightSeconds.reduce(0) { $0 + max(0, $1) }
        var skipped = Set<Int>()
        if baseTravel + fixedWaitSeconds + delay > available + 0.001 {
            let candidates = redLightSeconds.indices.sorted {
                redLightSeconds[$0] == redLightSeconds[$1] ? $0 < $1 : redLightSeconds[$0] > redLightSeconds[$1]
            }
            for index in candidates {
                guard baseTravel + fixedWaitSeconds + delay > available + 0.001 else { break }
                skipped.insert(index)
                delay -= max(0, redLightSeconds[index])
            }
        }
        skippedLightIndices = skipped
        let movementBudget = available - fixedWaitSeconds - delay
        if baseTravel <= movementBudget + 0.001 {
            speedMultiplier = 1; isFeasible = true
        } else {
            // Profile speeds have a floor of 0.1 m/s and a finite 250 mph cap.
            // This multiplier can reach that cap even for the slowest profile.
            let upper = ArrivalAdjustment.maximumSpeedMetersPerSecond / 0.1
            // The simple ratio is exact until an individual road hits the
            // cap. Only capped profiles need the more expensive solver.
            let ratio = movementBudget > 0 ? min(upper, baseTravel / movementBudget) : upper
            if movementBudget > 0, travelDuration(ratio) <= movementBudget + 0.000_001 {
                speedMultiplier = ratio; isFeasible = true
            } else if movementBudget <= 0 || travelDuration(upper) > movementBudget + 0.001 {
                speedMultiplier = upper; isFeasible = false
            } else {
                var low = ratio, high = upper
                for _ in 0..<32 {
                    let mid = (low + high) / 2
                    if travelDuration(mid) > movementBudget { low = mid } else { high = mid }
                }
                speedMultiplier = high; isFeasible = true
            }
        }
    }
}
