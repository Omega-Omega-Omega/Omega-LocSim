import CoreLocation
import Foundation

/// Read-only Arizona road tiles. Offset lookup and decompression happen on
/// the matcher task. No location or query history is recorded by the index.
/// See ROAD-DATA.md for the ODbL notice and the source of the bundled data.
struct OfflineRoadIndex {
    private let bytes: Data
    private let count: Int
    private static let highways = [
        "motorway", "motorway_link", "trunk", "trunk_link", "primary", "primary_link",
        "secondary", "secondary_link", "tertiary", "tertiary_link", "residential",
        "unclassified", "service", "living_street"
    ]

    static let bundled: Self? = {
        #if SWIFT_PACKAGE
        let bundle = Bundle.module
        #else
        let bundle = Bundle.main
        #endif
        guard let url = bundle.url(forResource: "ArizonaRoads", withExtension: "omega"),
              let bytes = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        return Self(bytes: bytes)
    }()

    init?(bytes: Data) {
        guard bytes.count >= 20, bytes.prefix(8).elementsEqual("OMROAD01".utf8) else { return nil }
        let count = bytes.withUnsafeBytes { Int($0.loadUnaligned(fromByteOffset: 8, as: UInt32.self).littleEndian) }
        guard count > 0, count <= (bytes.count - 20) / 8 else { return nil }
        self.bytes = bytes
        self.count = count
    }

    private func tile(_ key: Int) -> Data? {
        let range: Range<Int>? = bytes.withUnsafeBytes { raw in
            func entry(_ n: Int, offset: Int = 0) -> Int {
                Int(UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 12 + 8 * n + offset, as: UInt32.self)))
            }
            var low = 0, high = count
            while low < high {
                let mid = (low + high) / 2
                if entry(mid) < key { low = mid + 1 } else { high = mid }
            }
            guard low < count, entry(low) == key else { return nil }
            let start = entry(low, offset: 4), end = entry(low + 1, offset: 4)
            guard start >= 20 + 8 * count, start < end, end <= raw.count else { return nil }
            return start..<end
        }
        guard let range else { return nil }
        return try? (bytes.subdata(in: range) as NSData).decompressed(using: .zlib) as Data
    }

    /// Accumulate a narrow route window within each 0.01° tile so a dense
    /// downtown block doesn't require indexing every street in the tile.
    private struct Window {
        var minX: Int, maxX: Int, minY: Int, maxY: Int
        mutating func include(_ other: Self) {
            minX = min(minX, other.minX)
            maxX = max(maxX, other.maxX)
            minY = min(minY, other.minY)
            maxY = max(maxY, other.maxY)
        }
        func intersects(_ other: Self) -> Bool {
            maxX >= other.minX && other.maxX >= minX && maxY >= other.minY && other.maxY >= minY
        }
    }

    private static func windows(_ geometry: RouteGeometry, upTo end: Double) -> [Int: Window] {
        var queries: [Int: Window] = [:]
        // At Arizona latitudes, an E5 padding of 120 is >= 105 m. Sampling
        // every 100 m leaves >= 55 m of margin around the entire route.
        var distance = 0.0
        while let point = geometry.coordinate(at: distance) {
            if (30...38).contains(point.latitude), (-116 ... -108).contains(point.longitude) {
                let x = Int((point.longitude * 100_000).rounded()), y = Int((point.latitude * 100_000).rounded())
                let box = Window(minX: x - 120, maxX: x + 120, minY: y - 120, maxY: y + 120)
                // Shift longitude/latitude to positive integers before division.
                for col in (box.minX + 18_000_000) / 1000 ... (box.maxX + 18_000_000) / 1000 {
                    for row in (box.minY + 9_000_000) / 1000 ... (box.maxY + 9_000_000) / 1000 {
                        queries[row * 36_000 + col, default: box].include(box)
                    }
                }
            }
            if distance >= end { break }
            distance = min(end, distance + 100)
        }
        return queries
    }

    func elements(for geometry: RouteGeometry, upTo end: Double) throws -> [RoadMetadataElement] {
        guard end.isFinite, end > 0 else { return [] }
        let windows = Self.windows(geometry, upTo: end)
        var result: [RoadMetadataElement] = []
        for (key, window) in windows {
            try Task.checkCancellation()
            guard let data = tile(key) else { continue }
            // An incomplete tile never invalidates usable neighbors.
            let start = result.count
            do {
                try data.withUnsafeBytes { raw in
                    var reader = TileReader(bytes: raw, x: (key % 36_000 - 18_000) * 1000,
                                            y: (key / 36_000 - 9_000) * 1000)
                    try reader.appendElements(in: window, to: &result)
                }
            } catch {
                result.removeSubrange(start...)
            }
        }
        return result
    }

    private struct TileReader {
        let bytes: UnsafeRawBufferPointer
        let x: Int
        let y: Int
        var cursor = 0

        mutating func read<T: FixedWidthInteger>(_ type: T.Type) throws -> T {
            guard bytes.count - cursor >= MemoryLayout<T>.size else { throw CocoaError(.fileReadCorruptFile) }
            defer { cursor += MemoryLayout<T>.size }
            return T(littleEndian: bytes.loadUnaligned(fromByteOffset: cursor, as: T.self))
        }

        private func speed(_ code: Int16) -> String? {
            if code == 0 { return nil }
            return code < 0 ? "\(-Int(code)) mph" : String(code)
        }

        mutating func appendElements(in window: Window, to result: inout [RoadMetadataElement]) throws {
            while cursor < bytes.count {
                let kind = Int(try read(UInt8.self)), id = try read(Int64.self), direction = try read(Int8.self)
                guard kind <= highways.count else { throw CocoaError(.fileReadCorruptFile) }
                if kind == 0 {
                    let px = x + Int(try read(Int16.self)), py = y + Int(try read(Int16.self))
                    guard window.intersects(.init(minX: px, maxX: px, minY: py, maxY: py)) else { continue }
                    var tags = ["highway": "traffic_signals"]
                    if direction != 0 { tags["traffic_signals:direction"] = direction > 0 ? "forward" : "backward" }
                    result.append(.init(type: "node", id: id, lat: Double(py) / 100_000, lon: Double(px) / 100_000, tags: tags))
                    continue
                }
                let forward = try read(Int16.self), backward = try read(Int16.self)
                let pointCount = Int(try read(UInt16.self)), signalCount = Int(try read(UInt16.self))
                guard pointCount >= 2, 4 * pointCount + 8 * signalCount <= bytes.count - cursor else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                var points: [RoadMetadataElement.Point] = []
                points.reserveCapacity(pointCount)
                var bounds = Window(minX: .max, maxX: .min, minY: .max, maxY: .min)
                for _ in 0..<pointCount {
                    let px = x + Int(try read(Int16.self)), py = y + Int(try read(Int16.self))
                    bounds.include(.init(minX: px, maxX: px, minY: py, maxY: py))
                    points.append(.init(lat: Double(py) / 100_000, lon: Double(px) / 100_000))
                }
                guard window.intersects(bounds) else {
                    cursor += 8 * signalCount
                    continue
                }
                var signals: [Int64] = []
                for _ in 0..<signalCount { signals.append(try read(Int64.self)) }
                var tags = ["highway": highways[kind - 1], "oneway": direction > 0 ? "yes" : direction < 0 ? "-1" : "no"]
                tags["maxspeed:forward"] = speed(forward)
                tags["maxspeed:backward"] = speed(backward)
                result.append(.init(type: "way", id: id, tags: tags, geometry: points, nodes: signals))
            }
        }
    }
}
