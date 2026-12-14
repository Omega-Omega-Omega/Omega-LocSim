import SwiftUI
import MapKit

enum OmegaMapPalette {
    // Deliberately keep Omega's deeper blue across iOS system tint revisions.
    static let blue = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 10.0 / 255, green: 132.0 / 255, blue: 1, alpha: 1)
            : UIColor(red: 0, green: 122.0 / 255, blue: 1, alpha: 1)
    })
}

struct OmegaHeadingDot: View {
    let heading: Double
    var body: some View {
        ZStack {
            ZStack {
                OmegaHeadingCone()
                    .fill(LinearGradient(colors: [OmegaMapPalette.blue.opacity(0.02), OmegaMapPalette.blue.opacity(0.42)], startPoint: .top, endPoint: .bottom))
                    .frame(width: 66, height: 52).offset(y: -24)
            }.frame(width: 76, height: 76).rotationEffect(.degrees(heading))
            Circle().fill(OmegaMapPalette.blue.opacity(0.12)).frame(width: 42, height: 42)
            Circle().fill(OmegaMapPalette.blue).frame(width: 24, height: 24)
                .overlay(Circle().stroke(.white, lineWidth: 4))
                .shadow(color: .black.opacity(0.2), radius: 3, y: 1)
        }.frame(width: 76, height: 76)
    }
}
private struct OmegaHeadingCone: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.midX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + 10))
        path.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.minY + 10), control: CGPoint(x: rect.midX, y: rect.minY - 9))
        path.closeSubpath()
        return path
    }
}

// Native system glass adapts to light/dark appearance and accessibility settings.
extension View {
    @ViewBuilder
    func omegaGlass<S: Shape>(in shape: S, interactive: Bool = false) -> some View {
        if #available(iOS 26.0, *) {
            glassEffect(.regular.interactive(interactive), in: shape)
        } else {
            background(.regularMaterial, in: shape)
        }
    }

    @ViewBuilder
    func omegaGlassButton(prominent: Bool = false) -> some View {
        if #available(iOS 26.0, *) {
            if prominent { buttonStyle(.glassProminent) }
            else { buttonStyle(.glass) }
        } else {
            if prominent { buttonStyle(.borderedProminent) }
            else { buttonStyle(.bordered) }
        }
    }
}

extension OmegaMapPalette {
    static let routeBorder = Color.indigo.opacity(0.65)
    static let accent = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.40, green: 0.72, blue: 1, alpha: 1)
            : UIColor(red: 0, green: 0.29, blue: 0.75, alpha: 1)
    })
    static let start = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.08, green: 0.66, blue: 0.30, alpha: 1)
            : UIColor(red: 0.01, green: 0.51, blue: 0.23, alpha: 1)
    })
}

enum OmegaMapLayer: String, CaseIterable, Identifiable {
    case standard = "Explore", driving = "Driving", satellite = "Satellite"
    var id: Self { self }
    var symbol: String {
        switch self {
        case .standard: "map"
        case .driving: "car.fill"
        case .satellite: "globe.americas.fill"
        }
    }
    var style: MapStyle {
        switch self {
        case .standard: .standard(elevation: .realistic)
        case .driving: .standard(elevation: .realistic, emphasis: .muted, showsTraffic: true)
        case .satellite: .hybrid(elevation: .realistic)
        }
    }
}

/// Keep the system's native floating sheet, edge highlights and attached
/// appearance at full height. The map must never get a second blur layer.
struct OmegaSheetMaterial: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @ViewBuilder func body(content: Content) -> some View {
        if reduceTransparency { content.presentationBackground(Color(uiColor: .systemBackground)) }
        else if #available(iOS 26, *) { content }
        else { content.presentationBackground(.regularMaterial).presentationCornerRadius(32) }
    }
}

/// Native glass for controls that move together. Editorial content stays plain.
struct OmegaControlGroup<Content: View>: View {
    var spacing: CGFloat = 10
    @ViewBuilder var content: () -> Content
    @ViewBuilder var body: some View {
        if #available(iOS 26, *) { GlassEffectContainer(spacing: spacing) { content() } }
        else { content() }
    }
}

extension View {
    @ViewBuilder func omegaGlassIdentity(_ name: String, in namespace: Namespace.ID, reduceMotion: Bool) -> some View {
        if #available(iOS 26, *), !reduceMotion {
            glassEffectID(name, in: namespace).glassEffectTransition(.matchedGeometry)
        } else { self }
    }
}

struct OmegaPlaceGlyph: View {
    let symbol: String
    let color: Color
    var size: CGFloat = 36
    var filled = true

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.46, weight: .semibold))
            .symbolRenderingMode(.monochrome)
            .foregroundStyle(filled ? .white : color)
            .frame(width: size, height: size)
            .background {
                if filled { Circle().fill(color.gradient) }
                else { Circle().fill(color.opacity(0.13)) }
            }
            .accessibilityHidden(true)
    }
}

extension OmegaPinKind {
    var color: Color {
        switch self {
        case .home: OmegaMapPalette.blue
        case .work: Color(red: 0.62, green: 0.43, blue: 0.32)
        case .school: .indigo
        case .custom: .purple
        }
    }
}

/// A local schematic of saved waypoints. Reading a saved route never starts
/// Directions or transmits the user's library to a thumbnail service.
struct OmegaRouteDrawing: View {
    let stops: [OmegaStoredStop]
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Canvas { context, size in
            let points = stops.map { MKMapPoint($0.coordinate) }
            guard points.count > 1 else { return }
            let bounds = MKPolyline(points: points, count: points.count).boundingMapRect
            let box = CGRect(origin: .zero, size: size).insetBy(dx: 19, dy: 16)
            let scale = max(0, min(box.width / max(1, bounds.width), box.height / max(1, bounds.height)))
            let marks = points.map { CGPoint(x: box.midX + ($0.x - bounds.midX) * scale, y: box.midY + ($0.y - bounds.midY) * scale) }
            var grid = Path()
            for x in stride(from: CGFloat(0), through: size.width, by: 20) {
                grid.move(to: CGPoint(x: x, y: 0)); grid.addLine(to: CGPoint(x: x, y: size.height))
            }
            for y in stride(from: CGFloat(0), through: size.height, by: 20) {
                grid.move(to: CGPoint(x: 0, y: y)); grid.addLine(to: CGPoint(x: size.width, y: y))
            }
            context.stroke(grid, with: .color(.white.opacity(0.19)), lineWidth: 0.75)
            var path = Path()
            path.addLines(marks)
            context.stroke(path, with: .color(.white.opacity(0.94)), style: StrokeStyle(lineWidth: 3.5, lineCap: .round, lineJoin: .round))
            for (i, point) in marks.enumerated() {
                let dot = CGRect(x: point.x - 6, y: point.y - 6, width: 12, height: 12)
                context.fill(Path(ellipseIn: dot), with: .color(.white))
                context.fill(Path(ellipseIn: dot.insetBy(dx: 2.5, dy: 2.5)),
                             with: .color(i == marks.count - 1 ? .pink : .blue))
            }
        }
        .background(LinearGradient(colors: [OmegaMapPalette.blue, .indigo], startPoint: .topLeading, endPoint: .bottomTrailing))
        .opacity(colorScheme == .dark ? 0.86 : 1)
        .accessibilityHidden(true)
    }
}

/// Request a single location only after the user explicitly chooses it.
/// A moving simulated coordinate takes precedence over a sensor reading.
@MainActor
final class OmegaCurrentLocation: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published private(set) var result: SimulationStop?
    @Published private(set) var locating = false
    @Published private(set) var message: String?
    private lazy var manager: CLLocationManager = {
        let value = CLLocationManager()
        value.desiredAccuracy = kCLLocationAccuracyNearestTenMeters
        value.delegate = self
        return value
    }()
    private var deadline: Task<Void, Never>?
    func request() {
        guard !locating else { return }
        message = nil
        locating = true
        deadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(14)) } catch { return }
            self?.fail()
        }
        if manager.authorizationStatus == .notDetermined { manager.requestWhenInUseAuthorization() }
        else { fetch() }
    }
    private func fetch() {
        guard locating else { return }
        switch manager.authorizationStatus {
        case .authorizedAlways, .authorizedWhenInUse: manager.requestLocation()
        case .denied, .restricted: fail("Location access is off. Choose a place or allow access in Settings.")
        default: break
        }
    }
    func cancel() {
        deadline?.cancel()
        if locating { manager.stopUpdatingLocation() }
        locating = false
        message = nil
    }
    private func fail(_ reason: String = "Couldn’t find your location. Try again or pick a place on the map.") {
        guard locating else { return }
        cancel()
        message = reason
    }
    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor in self.fetch() }
    }
    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        Task { @MainActor in
            guard self.locating else { return }
            guard let fix = locations.last, fix.horizontalAccuracy >= 0,
                  abs(fix.timestamp.timeIntervalSinceNow) < 120 else { self.fail(); return }
            self.cancel()
            self.result = SimulationStop(title: "My Location", coordinate: fix.coordinate)
        }
    }
    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        Task { @MainActor in self.fail() }
    }
}

struct OmegaDraggableStop: ViewModifier {
    let id: UUID
    let enabled: Bool
    @ViewBuilder func body(content: Content) -> some View {
        if enabled { content.draggable(id.uuidString) } else { content }
    }
}


struct OmegaSchedulePicker: ViewModifier {
    @Environment(\.dynamicTypeSize) private var size
    @ViewBuilder func body(content: Content) -> some View {
        if size >= .xxLarge { content.pickerStyle(.menu).frame(minHeight: 44) }
        else { content.pickerStyle(.segmented).frame(minHeight: 44) }
    }
}

struct OmegaSignalMarker: Identifiable {
    let id: UUID
    let point: CLLocationCoordinate2D
    let seconds: TimeInterval
}

struct OmegaScrollEdge: ViewModifier {
    let hasBar: Bool
    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 26, *), hasBar {
            content.scrollEdgeEffectStyle(.soft, for: .bottom)
        } else { content }
    }
}

/// A traffic light stays distinguishable from both a closed road and a map pin.
struct OmegaRedLightMarker: View {
    var body: some View {
        VStack(spacing: 1.5) {
            Circle().fill(Color(red: 1, green: 0.23, blue: 0.21)).frame(width: 7, height: 7)
            Circle().fill(.white.opacity(0.32)).frame(width: 4, height: 4)
            Circle().fill(.white.opacity(0.32)).frame(width: 4, height: 4)
        }
        .padding(2.5)
        .background(.black.opacity(0.89), in: Capsule())
        .overlay(Capsule().stroke(.white.opacity(0.9), lineWidth: 1.25))
        .shadow(color: .black.opacity(0.28), radius: 2, y: 1)
        .accessibilityElement(children: .ignore)
    }
}
