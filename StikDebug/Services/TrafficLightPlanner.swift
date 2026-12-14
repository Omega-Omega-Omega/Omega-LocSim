import Foundation
import CoreLocation
import CryptoKit

enum RoadDetailSource: Equatable {
    case offline, estimate, online, combined
}

struct TrafficLightPlanResult {
    var route: PlannedRoute
    var notice: String
    var signalCount: Int
    var source: RoadDetailSource = .estimate
    /// Share of the checked distance with a numeric, mapped speed limit.
    var mappedLimitFraction = 0.0
    var progress = 1.0
    var signalCoordinates: [UUID: CLLocationCoordinate2D] = [:]

    mutating func locateSignals(on geometry: RouteGeometry) {
        signalCoordinates.removeAll(keepingCapacity: true)
        for light in route.trafficLights {
            signalCoordinates[light.id] = geometry.coordinate(at: light.distance)
        }
    }
}

/// A 307/308 redirect can forward the POST body (the route) to a different
/// operator. Only the caller's explicit, approved failover may change hosts.
private final class RoadRequestPolicy: NSObject, URLSessionTaskDelegate {
    static let shared = RoadRequestPolicy()

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// MapKit creates the route first. Match the local pack off the UI thread,
/// then optionally fill uncovered sections from the two approved services.
/// Neither the network nor the local matcher blocks Go.
@MainActor
final class TrafficLightPlanner {
    private static let roadSession = URLSession(configuration: .ephemeral)
    private final class CachedRoads {
        let time: Date
        let response: RoadMetadataResponse
        init(_ response: RoadMetadataResponse, at time: Date) {
            self.time = time
            self.response = response
        }
    }
    // Keep route queries in memory only. Bounding the cost as well as the
    // count prevents successive long, dense city trips pinning huge payloads.
    private let cache = NSCache<NSString, CachedRoads>()
    private var prefersMirror = false
    private var providerCooldowns: [String: Date] = [:]
    private var blockedProviders = Set<String>()
    private let session: URLSession
    private let now: @MainActor () -> Date
    private let index: OfflineRoadIndex?

    init(session: URLSession? = nil, index: OfflineRoadIndex? = .bundled,
         now: @escaping @MainActor () -> Date = Date.init) {
        self.session = session ?? Self.roadSession
        self.index = index
        self.now = now
        cache.countLimit = 64
        cache.totalCostLimit = 24 * 1024 * 1024
    }

    func enrich(_ route: PlannedRoute, probability: Double,
                includeTrafficLights: Bool = true, allowOnline: Bool = false,
                onUpdate: (@MainActor (TrafficLightPlanResult) -> Void)? = nil) async throws -> TrafficLightPlanResult {
        try Task.checkCancellation()
        let geometry = RouteGeometry(route.coordinates)
        guard geometry.length > 0 else {
            let empty = TrafficLightPlanResult(route: route, notice: "No road details for this route.", signalCount: 0)
            onUpdate?(empty)
            return empty
        }
        let coverageEnd = min(geometry.length, 300_000)
        let offline = Task.detached(priority: .userInitiated) { [index] in
            let elements = try index?.elements(for: geometry, upTo: coverageEnd) ?? []
            try Task.checkCancellation()
            var base = route
            // Turning off online lookup must discard prior online matches.
            base.speedSegments = []
            base.trafficLights = []
            let local = RoadMetadataMatcher.makeResult(
                route: base, elements: elements, coverageEnd: coverageEnd, probability: probability,
                includeTrafficLights: includeTrafficLights, source: .offline, previousLights: route.trafficLights
            )
            return (local, elements)
        }
        let (local, localElements) = try await withTaskCancellationHandler {
            try await offline.value
        } onCancel: { offline.cancel() }
        try Task.checkCancellation()
        let pending = allowOnline ? missingSections(through: coverageEnd, local: local.route.speedSegments) : []
        var result = local
        result.route.speedSegments = RoadMetadataMatcher.fillingGaps(in: local.route.speedSegments, with: route.speedHints)
        guard !pending.isEmpty else {
            onUpdate?(result)
            return result
        }

        // Do not replace a prior successful prefix with only estimates on retry.
        // Probability changes sample the same OSM IDs from cached responses.
        let retained = !route.speedSegments.isEmpty || !route.trafficLights.isEmpty
        var base = retained ? route : result.route
        if retained, !route.trafficLights.isEmpty {
            // A probability edit is local. Publish the new waits immediately,
            // even if the raw query cache expired and both hosts are offline.
            let seed = route.roadSampleSeed ?? route.id
            base.trafficLights = includeTrafficLights ? route.trafficLights.map { old in
                guard let node = old.sourceNode, let visit = old.sourceVisit else { return old }
                var light = old
                light.delaySeconds = RoadMetadataMatcher.delay(routeID: seed, signalID: node,
                                                               visit: visit, probability: probability)
                return light
            } : []
            let known = base.speedSegments.filter { !$0.isEstimated }.reduce(0.0) { $0 + ($1.endDistance - $1.startDistance) }
            result = .init(route: base, notice: "Using previously loaded road details.", signalCount: base.trafficLights.count,
                           source: local.source == .offline ? .combined : .online,
                           mappedLimitFraction: min(1, known / geometry.length), progress: 0)
            result.locateSignals(on: geometry)
            onUpdate?(result)
        } else if !retained, !result.route.speedSegments.isEmpty || !result.route.trafficLights.isEmpty {
            result.progress = pending[0].lowerBound / geometry.length
            onUpdate?(result)
        }
        let matchingBase = base
        var elements: [String: RoadMetadataElement] = [:]
        for (index, section) in pending.enumerated() {
            try Task.checkCancellation()
            let queries = await Task.detached(priority: .utility) {
                let points = RoadMetadataMatcher.queryPoints(geometry, from: section.lowerBound, to: section.upperBound)
                let all = Self.query(points: points, includeLights: true)
                return (all, includeTrafficLights ? all : Self.query(points: points, includeLights: false))
            }.value
            try Task.checkCancellation()
            let (withLights, query) = queries
            let response: RoadMetadataResponse
            if let saved = cached(query) ?? cached(withLights) {
                response = saved
            } else {
                response = try await fetch(query: query)
                let cost = response.elements.reduce(0) { sum, element in
                    let geometryBytes = (element.geometry?.count ?? 0) * 16 + (element.nodes?.count ?? 0) * 8
                    return sum + geometryBytes + (element.tags?.count ?? 0) * 128 + 256
                }
                cache.setObject(CachedRoads(response, at: now()), forKey: query as NSString, cost: cost)
            }
            try Task.checkCancellation()
            for element in response.elements { elements["\(element.type):\(element.id)"] = element }
            // Each OSM way can span multiple offline cells. A fresh whole way
            // replaces all of its tile pieces, while unrelated roads survive.
            let live = elements
            let end = index + 1 < pending.count ? pending[index + 1].lowerBound : coverageEnd
            let matching = Task.detached(priority: .utility) {
                let available = localElements.filter { live["\($0.type):\($0.id)"] == nil } + Array(live.values)
                var matched = RoadMetadataMatcher.makeResult(
                    route: matchingBase, elements: available, coverageEnd: end, probability: probability,
                    includeTrafficLights: includeTrafficLights, source: local.source == .offline ? .combined : .online
                )
                matched.route.speedSegments = RoadMetadataMatcher.fillingGaps(in: matched.route.speedSegments, with: route.speedHints)
                return matched
            }
            result = await withTaskCancellationHandler { await matching.value } onCancel: { matching.cancel() }
            try Task.checkCancellation()
            onUpdate?(result)
        }
        return result
    }

    private func cached(_ query: String) -> RoadMetadataResponse? {
        guard let item = cache.object(forKey: query as NSString),
              now().timeIntervalSince(item.time) < 3_600 else { return nil }
        return item.response
    }

    /// A parking lot or an untagged speed in an otherwise well-covered tile
    /// does not warrant sending a route to a remote provider. Check matched
    /// *roads*, including class estimates, before filling gaps with MapKit pace.
    private func missingSections(through end: Double, local: [RouteSpeedSegment]) -> [Range<Double>] {
        var pending: [Range<Double>] = []
        var start = 0.0
        while start < end {
            let next = min(end, start + (start == 0 ? 1_500 : 6_000))
            let covered = local.reduce(0.0) { sum, segment in
                sum + max(0, min(segment.endDistance, next) - max(segment.startDistance, start))
            }
            if covered < (next - start) * 0.75 { pending.append(start..<next) }
            start = next
        }
        return pending
    }

    private func fetch(query: String) async throws -> RoadMetadataResponse {
        let primary = "https://overpass-api.de/api/interpreter"
        let mirror = "https://overpass.private.coffee/api/interpreter"
        let providers = prefersMirror ? [mirror, primary] : [primary, mirror]
        // Bound a failed pass to two short requests. A busy host gets a cooldown;
        // the route-owned task retries later while playback keeps moving.
        for provider in providers where !blockedProviders.contains(provider) {
            try Task.checkCancellation()
            if let until = providerCooldowns[provider], until > now() { continue }
            do {
                let response = try await fetch(query: query, provider: provider)
                prefersMirror = provider == mirror
                providerCooldowns[provider] = nil
                return response
            } catch is ProviderRefused {
                // Some endpoints send a permanent refusal in an HTTP 200
                // JSON response. Do not keep hitting that host on every retry.
                blockedProviders.insert(provider)
                providerCooldowns[provider] = nil
            } catch let failure as ProviderFailure {
                providerCooldowns[provider] = now().addingTimeInterval(max(30, failure.delay))
            }
        }
        try Task.checkCancellation()
        guard let nextAttempt = providers.compactMap({ providerCooldowns[$0] }).min() else {
            throw RoadMetadataError.unavailable
        }
        throw RoadMetadataError.serviceUnavailable(retryAfter: max(0, nextAttempt.timeIntervalSince(now())))
    }

    private struct ProviderFailure: Error {
        var delay: Double = 30
    }
    private struct ProviderRefused: Error {}

    private static let transientStatuses = [408, 429, 500, 502, 503, 504]

    private func fetch(query: String, provider: String) async throws -> RoadMetadataResponse {
        var request = URLRequest(url: URL(string: provider)!)
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "local"
        request.setValue("OmegaLocSim/\(version) (https://github.com/Omega-Omega-Omega/Omega-LocSim)", forHTTPHeaderField: "User-Agent")
        var body = URLComponents()
        body.queryItems = [URLQueryItem(name: "data", value: query)]
        request.httpBody = body.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B").data(using: .utf8)
        try Task.checkCancellation()
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request, delegate: RoadRequestPolicy.shared)
        } catch {
            try Task.checkCancellation()
            if error is CancellationError || (error as? URLError)?.code == .cancelled {
                throw CancellationError()
            }
            guard let error = error as? URLError,
                  [.timedOut, .notConnectedToInternet, .networkConnectionLost, .cannotConnectToHost,
                   .cannotFindHost, .dnsLookupFailed].contains(error.code) else { throw RoadMetadataError.unavailable }
            throw ProviderFailure()
        }
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else { throw RoadMetadataError.unavailable }
        if http.statusCode == 403 || (data.count < 4_096 &&
            String(decoding: data, as: UTF8.self).localizedCaseInsensitiveContains("permanently banned")) {
            throw ProviderRefused()
        }
        if Self.transientStatuses.contains(http.statusCode) {
            throw ProviderFailure(delay: Self.providerDelay(response: http, now: now()))
        }
        guard (200...299).contains(http.statusCode), data.count < 24_000_000 else {
            throw RoadMetadataError.unavailable
        }
        // Overpass can return HTTP 200 with a runtime-error remark, or an HTML
        // provider error. Neither is usable metadata and neither is cached.
        let responseTask = Task.detached(priority: .utility) {
            try? JSONDecoder().decode(RoadMetadataResponse.self, from: data)
        }
        guard let decoded = await responseTask.value,
              decoded.remark == nil else { throw ProviderFailure() }
        return decoded
    }

    private static func providerDelay(response: HTTPURLResponse, now: Date) -> Double {
        let backoff = 30.0
        guard let header = response.value(forHTTPHeaderField: "Retry-After") else { return backoff }
        let seconds: Double
        if let value = Double(header.trimmingCharacters(in: .whitespaces)), value.isFinite {
            seconds = value
        } else {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss z"
            guard let date = formatter.date(from: header) else { return backoff }
            seconds = date.timeIntervalSince(now)
        }
        // Retain the full server cooldown across requests, including manual Retry.
        return max(backoff, seconds)
    }

    nonisolated private static func query(points: [CLLocationCoordinate2D], includeLights: Bool) -> String {
        let locale = Locale(identifier: "en_US_POSIX")
        let path = points.map { String(format: "%.6f,%.6f", locale: locale, $0.latitude, $0.longitude) }.joined(separator: ",")
        let roads = "way(around:45,\(path))[\"highway\"~\"^(motorway|motorway_link|trunk|trunk_link|primary|primary_link|secondary|secondary_link|tertiary|tertiary_link|residential|unclassified|service|living_street)$\"];"
        let lights = includeLights ? "node(around:35,\(path))[\"highway\"=\"traffic_signals\"];" : ""
        return "[out:json][timeout:8][maxsize:33554432];(\(roads)\(lights));out body geom qt;"
    }
}

enum RoadMetadataError: LocalizedError {
    case unavailable
    case serviceUnavailable(retryAfter: TimeInterval)

    var retryAfter: TimeInterval? {
        if case .serviceUnavailable(let seconds) = self { return seconds }
        return nil
    }
    var errorDescription: String? {
        switch self {
        case .unavailable:
            return "Online road details are unavailable. Existing limits and estimates stay in use."
        case .serviceUnavailable:
            return "The road services are busy. Existing limits and estimates stay in use."
        }
    }
}

struct RoadMetadataResponse: Decodable {
    var elements: [RoadMetadataElement]
    var remark: String?
}

struct RoadMetadataElement: Decodable {
    struct Point: Decodable { var lat: Double; var lon: Double }
    var type: String
    var id: Int64
    var lat: Double?
    var lon: Double?
    var tags: [String: String]?
    var geometry: [Point]?
    var nodes: [Int64]?
}

enum RoadMetadataMatcher {
    struct XY { var x: Double; var y: Double }
    struct Projection { var distance: Double; var offset: Double; var alignment: Double; var forward: Bool }
    private struct RoadPiece { var a: XY; var b: XY; var tags: [String: String]; var wayID: Int64 }
    private struct Cell: Hashable { var x: Int; var y: Int }
    private struct Plane {
        var reference: CLLocationCoordinate2D
        func point(_ coordinate: CLLocationCoordinate2D) -> XY {
            var delta = coordinate.longitude - reference.longitude
            if delta > 180 { delta -= 360 }; if delta < -180 { delta += 360 }
            return XY(x: delta * cos(reference.latitude * .pi / 180) * 111_195,
                      y: (coordinate.latitude - reference.latitude) * 111_195)
        }

        func edge(from a: RoadMetadataElement.Point, to b: RoadMetadataElement.Point) -> (XY, XY) {
            let start = point(.init(latitude: a.lat, longitude: a.lon))
            var delta = b.lon - a.lon
            if delta > 180 { delta -= 360 }; if delta < -180 { delta += 360 }
            // Keep each remote edge continuous at the date line. Independently
            // wrapping both endpoints can draw a distant edge across the world.
            let end = XY(x: start.x + delta * cos(reference.latitude * .pi / 180) * 111_195,
                         y: (b.lat - reference.latitude) * 111_195)
            return (start, end)
        }
    }

    static func parseSpeed(_ raw: String?) -> Double? {
        guard let raw = raw?.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        // Conditional and lane-dependent restrictions are not represented as a
        // single known limit. They deliberately use the estimated fallback.
        guard !raw.contains(";"), !raw.contains("|"), !raw.contains("@") else { return nil }
        let digits = raw.prefix { $0.isNumber || $0 == "." }
        guard let value = Double(digits), value.isFinite, value > 0 else { return nil }
        let unit = raw.dropFirst(digits.count).trimmingCharacters(in: .whitespaces)
        let multiplier: Double
        switch unit {
        case "mph": multiplier = 0.44704
        case "", "km/h", "kph", "kmh": multiplier = 1 / 3.6
        case "knots": multiplier = 0.514444
        default: return nil
        }
        let speed = value * multiplier
        return speed <= 60 ? speed : nil
    }

    /// Ordered, non-overlapping location spans take precedence over MapKit
    /// hints, including when a single hint straddles several mapped sections.
    static func fillingGaps(in profile: [RouteSpeedSegment], with hints: [RouteSpeedSegment]) -> [RouteSpeedSegment] {
        guard !hints.isEmpty else { return profile }
        var result: [RouteSpeedSegment] = []
        var index = 0
        var cursor = 0.0
        func fill(until end: Double) {
            while index < hints.count, hints[index].startDistance < end {
                var hint = hints[index]
                hint.startDistance = max(cursor, hint.startDistance)
                hint.endDistance = min(end, hint.endDistance)
                hint.isEstimated = true
                if hint.endDistance > hint.startDistance { result.append(hint) }
                if hints[index].endDistance > end { break }
                index += 1
            }
        }
        for segment in profile {
            fill(until: segment.startDistance)
            result.append(segment)
            cursor = segment.endDistance
        }
        fill(until: .infinity)
        return result
    }

    static func estimatedSpeed(for highway: String) -> Double {
        let mph: Double
        switch highway {
        case "motorway": mph = 65
        case "trunk": mph = 55
        case "primary": mph = 45
        case "secondary": mph = 35
        case "tertiary", "unclassified": mph = 30
        case "motorway_link", "trunk_link": mph = 35
        case "primary_link", "secondary_link", "tertiary_link", "residential": mph = 25
        case "service": mph = 15
        case "living_street": mph = 10
        default: mph = 30
        }
        return mph * 0.44704
    }

    /// Stable per-route sampling keeps partial results, retries and ETA updates
    /// consistent. 0% is always green and 100% always red.
    static func delay(routeID: UUID, signalID: Int64, visit: Int, probability: Double) -> Double {
        var state: UInt64 = 14_695_981_039_346_656_037
        for byte in "\(routeID.uuidString):\(signalID):\(visit)".utf8 { state = (state ^ UInt64(byte)) &* 1_099_511_628_211 }
        func next() -> Double {
            state &+= 0x9e3779b97f4a7c15
            var z = state
            z = (z ^ (z >> 30)) &* 0xbf58476d1ce4e5b9
            z = (z ^ (z >> 27)) &* 0x94d049bb133111eb
            return Double(z ^ (z >> 31)) / Double(UInt64.max)
        }
        let probability = probability.isFinite ? min(1, max(0, probability)) : 0.5
        let red = next() < probability || probability == 1
        return red ? Double(5 + min(85, Int(next() * 86))) : 0
    }

    /// Refreshes and changes to red-light probability leave each intersection's
    /// identity intact. Repeated visits on a loop get independent decisions.
    private static func signalID(routeID: UUID, node: Int64, visit: Int) -> UUID {
        let key = "\(routeID.uuidString):\(node):\(visit)"
        var bytes = SHA256.hash(data: Data(key.utf8)).withUnsafeBytes { $0.loadUnaligned(as: uuid_t.self) }
        bytes.6 = (bytes.6 & 0x0f) | 0x80
        bytes.8 = (bytes.8 & 0x3f) | 0x80
        return UUID(uuid: bytes)
    }

    static func queryPoints(_ geometry: RouteGeometry, from start: Double, to end: Double) -> [CLLocationCoordinate2D] {
        guard let first = geometry.coordinate(at: start), let last = geometry.coordinate(at: end) else { return [] }
        var points = [first]
        for (point, distance) in zip(geometry.points, geometry.distances) where distance > start && distance < end { points.append(point) }
        points.append(last)
        // Ramer-Douglas-Peucker retains bends within 10 m instead of cutting
        // corners with equally-spaced samples.
        let plane = Plane(reference: first)
        let xy = points.map(plane.point)
        var keep = Set([0, points.count - 1])
        var stack = [(0, points.count - 1)]
        while let (a, b) = stack.popLast() {
            guard b > a + 1 else { continue }
            var farthest = 0.0, index = a
            for i in (a + 1)..<b {
                let offset = project(xy[i], onto: xy[a], xy[b]).offset
                if offset > farthest { farthest = offset; index = i }
            }
            if farthest > 10 { keep.insert(index); stack.append((a,index)); stack.append((index,b)) }
        }
        return keep.sorted().map { points[$0] }
    }

    private static func project(_ p: XY, onto a: XY, _ b: XY) -> (fraction: Double, offset: Double) {
        let dx = b.x - a.x, dy = b.y - a.y
        let squared = dx * dx + dy * dy
        let fraction = squared > 0 ? min(1, max(0, ((p.x-a.x)*dx + (p.y-a.y)*dy) / squared)) : 0
        return (fraction, hypot(p.x - (a.x + fraction * dx), p.y - (a.y + fraction * dy)))
    }

    /// Overpass returns whole ways, including geometry well outside the queried
    /// corridor. Clip before subdivision so long or irrelevant remote edges
    /// cannot allocate a world-sized spatial index.
    private static func clip(_ a: XY, _ b: XY, minimum: XY, maximum: XY) -> (XY, XY)? {
        var lower = 0.0, upper = 1.0
        for (origin, delta, minimum, maximum) in [
            (a.x, b.x - a.x, minimum.x, maximum.x),
            (a.y, b.y - a.y, minimum.y, maximum.y)
        ] {
            if delta == 0 {
                guard origin >= minimum, origin <= maximum else { return nil }
            } else {
                let first = (minimum - origin) / delta, second = (maximum - origin) / delta
                lower = max(lower, min(first, second))
                upper = min(upper, max(first, second))
                guard lower <= upper else { return nil }
            }
        }
        return (XY(x: a.x + (b.x - a.x) * lower, y: a.y + (b.y - a.y) * lower),
                XY(x: a.x + (b.x - a.x) * upper, y: a.y + (b.y - a.y) * upper))
    }

    private static func validCoordinate(latitude: Double, longitude: Double) -> Bool {
        latitude.isFinite && longitude.isFinite
            && CLLocationCoordinate2DIsValid(.init(latitude: latitude, longitude: longitude))
    }

    static func makeResult(route: PlannedRoute, elements: [RoadMetadataElement], coverageEnd: Double,
                           probability: Double, includeTrafficLights: Bool,
                           source: RoadDetailSource = .online,
                           previousLights: [TrafficLightDecision]? = nil) -> TrafficLightPlanResult {
        let geometry = RouteGeometry(route.coordinates)
        guard let origin = geometry.points.first else { return .init(route: route, notice: "No route.", signalCount: 0) }
        let plane = Plane(reference: origin)
        let routeXY = geometry.points.map(plane.point)
        let end = coverageEnd.isFinite ? max(0, min(geometry.length, coverageEnd)) : 0
        var coveredPoints = zip(routeXY, geometry.distances).prefix { $0.1 <= end }.map(\.0)
        if let endpoint = geometry.coordinate(at: end) { coveredPoints.append(plane.point(endpoint)) }
        let minimum = XY(x: (coveredPoints.map(\.x).min() ?? 0) - 50,
                         y: (coveredPoints.map(\.y).min() ?? 0) - 50)
        let maximum = XY(x: (coveredPoints.map(\.x).max() ?? 0) + 50,
                         y: (coveredPoints.map(\.y).max() ?? 0) + 50)
        let cellSize = 120.0
        func cell(_ point: XY) -> Cell { Cell(x: Int(floor(point.x / cellSize)), y: Int(floor(point.y / cellSize))) }
        var roadPieces: [RoadPiece] = []
        var roadGrid: [Cell: [Int]] = [:]
        let signals = includeTrafficLights ? elements.filter {
            $0.type == "node" && $0.tags?["highway"] == "traffic_signals"
        } : []
        let signalIDs = Set(signals.map(\.id))
        var nodeWays: [Int64: Set<Int64>] = [:]
        for element in elements where element.type == "way" {
            guard !Task.isCancelled else { break }
            guard let points = element.geometry, let tags = element.tags, tags["highway"] != nil,
                  points.allSatisfy({ validCoordinate(latitude: $0.lat, longitude: $0.lon) }) else { continue }
            for node in element.nodes ?? [] where signalIDs.contains(node) {
                nodeWays[node, default: []].insert(element.id)
            }
            for (a, b) in zip(points, points.dropFirst()) {
                let (rawStart, rawEnd) = plane.edge(from: a, to: b)
                guard let (start, end) = clip(rawStart, rawEnd, minimum: minimum, maximum: maximum) else { continue }
                let count = max(1, min(2_000, Int(ceil(hypot(end.x-start.x,end.y-start.y) / 100))))
                // Split long ways into small pieces to keep spatial matching local.
                for part in 0..<count {
                    let f = Double(part)/Double(count), g = Double(part+1)/Double(count)
                    let aa = XY(x:start.x+(end.x-start.x)*f,y:start.y+(end.y-start.y)*f)
                    let bb = XY(x:start.x+(end.x-start.x)*g,y:start.y+(end.y-start.y)*g)
                    let index=roadPieces.count
                    roadPieces.append(.init(a:aa,b:bb,tags:tags,wayID:element.id))
                    let ca=cell(aa), cb=cell(bb)
                    for x in min(ca.x,cb.x)...max(ca.x,cb.x) { for y in min(ca.y,cb.y)...max(ca.y,cb.y) { roadGrid[Cell(x:x,y:y),default:[]].append(index) } }
                }
            }
        }
        var profile: [RouteSpeedSegment] = []
        // A shorter stride keeps turns and short turn lanes from being assigned
        // the speed of the neighboring through lane. Reuse one visited array
        // rather than creating a fresh Set for every sample.
        let stride = 15.0
        var matchedRoads: [Int: (id: Int64, forward: Bool)] = [:]
        var visited = [Int](repeating: -1, count: roadPieces.count)
        var speedCache: [Int64: (forward: Double?, backward: Double?)] = [:]
        var distance = 0.0
        while !roadGrid.isEmpty, distance < end, !Task.isCancelled {
            let next = min(end, distance + stride)
            let step = Int(distance / stride)
            guard let midPoint = geometry.coordinate(at: (distance + next) / 2),
                  let from = geometry.coordinate(at: distance), let to = geometry.coordinate(at: next) else { break }
            let p = plane.point(midPoint), a = plane.point(from), b = plane.point(to)
            let center = cell(p)
            let dx = b.x - a.x, dy = b.y - a.y
            let length = max(0.001, hypot(dx, dy))
            var best: (score: Double, road: RoadPiece, forward: Bool)?
            for x in (center.x - 1)...(center.x + 1) {
                for y in (center.y - 1)...(center.y + 1) {
                    for index in roadGrid[Cell(x: x, y: y)] ?? [] where visited[index] != step {
                        visited[index] = step
                        let road = roadPieces[index]
                        let projection = project(p, onto: road.a, road.b)
                        guard projection.offset < 28 else { continue }
                        let rx = road.b.x - road.a.x, ry = road.b.y - road.a.y
                        let dot = (dx * rx + dy * ry) / (length * max(0.001, hypot(rx, ry)))
                        guard abs(dot) > 0.72 else { continue }
                        let oneway = road.tags["oneway"]
                        if dot < 0 {
                            if oneway == "yes" || oneway == "1" || oneway == "true" { continue }
                            if oneway == nil && (road.tags["highway"] == "motorway" || road.tags["junction"] == "roundabout") {
                                continue
                            }
                        } else if oneway == "-1" { continue }
                        let score = projection.offset + (1 - abs(dot)) * 20
                        if let current = best, score > current.score ||
                            (score == current.score && road.wayID >= current.road.wayID) { continue }
                        best = (score, road, dot >= 0)
                    }
                }
            }
            if let match = best {
                let id = match.road.wayID, tags = match.road.tags
                matchedRoads[step] = (id, match.forward)
                if speedCache[id] == nil {
                    let forward = parseSpeed(tags["maxspeed:forward"] ?? tags["maxspeed"])
                    let backward = parseSpeed(tags["maxspeed:backward"] ?? tags["maxspeed"])
                    speedCache[id] = (forward, backward)
                }
                let known = match.forward ? speedCache[id]?.forward : speedCache[id]?.backward
                let speed = known ?? estimatedSpeed(for: tags["highway"] ?? "")
                let segment = RouteSpeedSegment(startDistance: distance, endDistance: next,
                                                metersPerSecond: speed, isEstimated: known == nil)
                if let previous = profile.last, abs(previous.endDistance - distance) < 0.01,
                   abs(previous.metersPerSecond - speed) < 0.001, previous.isEstimated == segment.isEstimated {
                    profile[profile.count - 1].endDistance = next
                } else {
                    profile.append(segment)
                }
            }
            distance = next
        }
        var candidates: [(distance:Double,id:Int64)] = []
        if !signals.isEmpty {
            for element in signals {
                guard !Task.isCancelled else { break }
                guard let ways = nodeWays[element.id], let lat=element.lat, let lon=element.lon,
                      validCoordinate(latitude: lat, longitude: lon) else { continue }
                let point=plane.point(.init(latitude:lat,longitude:lon))
                var visits: [(Double,Double)] = []
                for index in 1..<routeXY.count where geometry.distances[index-1] < end {
                    let hit=project(point,onto:routeXY[index-1],routeXY[index])
                    guard hit.offset <= 24 else { continue }
                    let along=geometry.distances[index-1]+hit.fraction*(geometry.distances[index]-geometry.distances[index-1])
                    guard along>8,along<end-8 else { continue }
                    // A turn often puts the projected signal just *after* a
                    // way split. Inspect the incoming road as well. Opposite
                    // approaches, footpaths and overpasses must not stop us.
                    let step = Int(along / stride)
                    let direction = element.tags?["traffic_signals:direction"]
                    guard [step - 1, step, step + 1].contains(where: { sample in
                        guard let road = matchedRoads[sample], ways.contains(road.id) else { return false }
                        if direction == "forward" { return road.forward }
                        if direction == "backward" { return !road.forward }
                        return true
                    }) else { continue }
                    if let previous=visits.last, abs(previous.0-along)<50 {
                        if hit.offset<previous.1 { visits[visits.count-1]=(along,hit.offset) }
                    } else { visits.append((along,hit.offset)) }
                }
                candidates.append(contentsOf:visits.map { ($0.0,element.id) })
            }
        }
        candidates.sort { $0.distance == $1.distance ? $0.id<$1.id : $0.distance<$1.distance }
        var grouped: [(distance:Double,id:Int64)] = []
        for candidate in candidates {
            if let previous=grouped.last, candidate.distance-previous.distance<40 { continue }
            grouped.append(candidate)
        }
        var updated=route
        // Retrying a partially loaded route starts with the small cached prefix.
        // Keep already fetched later sections until their own replacement arrives.
        // Otherwise a successful retry can temporarily erase known highway speeds.
        updated.speedSegments=profile + route.speedSegments.compactMap { old in
            guard old.endDistance > end else { return nil }
            var retained = old
            retained.startDistance = max(end, old.startDistance)
            return retained
        }
        let seed = route.roadSampleSeed ?? route.id
        let previous = Dictionary(grouping: previousLights ?? route.trafficLights, by: \.sourceNode)
        var visitCounts: [Int64: Int] = [:]
        updated.trafficLights = grouped.map { signal in
            // After trimming completed stops the first remaining visit might
            // have been the second (or later) pass through this intersection.
            let prior = previous[signal.id]?.first { abs($0.distance - signal.distance) < 2 }
            let visit = max(visitCounts[signal.id, default: 0], prior?.sourceVisit ?? 0)
            visitCounts[signal.id] = visit + 1
            let identifier = signalID(routeID: seed, node: signal.id, visit: visit)
            let wait = delay(routeID: seed, signalID: signal.id, visit: visit, probability: probability)
            return .init(id: identifier, distance: signal.distance, delaySeconds: wait,
                         sourceNode: signal.id, sourceVisit: visit)
        }
        if includeTrafficLights {
            updated.trafficLights += route.trafficLights.filter { $0.distance >= end - 8 }
            updated.trafficLights.sort { $0.distance < $1.distance }
        }
        let known = profile.filter { !$0.isEstimated }.reduce(0) { $0 + ($1.endDistance - $1.startDistance) }
        let fraction = end > 0 ? min(1, known / end) : 0
        let progress = geometry.length > 0 ? min(1, end / geometry.length) : 1
        let detailSource: RoadDetailSource = profile.isEmpty && grouped.isEmpty ? .estimate : source
        let status: String
        if end + 1 < geometry.length {
            status = "Partial road details (\(Int((progress * 100).rounded()))% loaded)"
        } else {
            switch detailSource {
            case .estimate: status = route.speedHints.isEmpty ? "Fallback speed" : "Estimated road speeds"
            case .offline: status = "On-device road data"
            case .online, .combined: status = "Road details ready"
            }
        }
        let lights = updated.trafficLights.count
        let notice = "\(status) · \(Int((fraction * 100).rounded()))% mapped limits"
            + (includeTrafficLights ? " · \(lights) mapped \(lights == 1 ? "light" : "lights")" : "")
        var result = TrafficLightPlanResult(route: updated, notice: notice, signalCount: lights, source: detailSource,
                                            mappedLimitFraction: fraction, progress: progress)
        result.locateSignals(on: geometry)
        return result
    }
}
