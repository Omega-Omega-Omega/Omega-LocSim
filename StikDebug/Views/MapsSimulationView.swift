import SwiftUI
import MapKit
import UniformTypeIdentifiers

struct LocationSimulationView: View {
    @ObservedObject private var session = LocationSimulationSession.shared
    @State private var camera: MapCameraPosition = .userLocation(fallback: .automatic)
    @State private var sheetVisible = true
    @State private var detent: PresentationDetent = .height(386)
    @State private var presentedHeight: CGFloat = 386
    @State private var mapLayer = OmegaMapLayer.standard
    @State private var selectedSubtitle: String?
    @State private var mapPick = false
    @State private var cameraBeforeEditing: MapCameraPosition?
    @State private var followedBeforeEditing = false
    @State private var pendingLibraryAction: (() -> Void)?
    @State private var showEndActions = false
    @State private var isSettingLocation = false
    @StateObject private var currentLocation = OmegaCurrentLocation()
    @Namespace private var searchGlass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var query = ""
    @StateObject private var placeSearch = OmegaPlaceSearch()
    @StateObject private var library = OmegaPlaceLibrary()
    @State private var searchRegion: MKCoordinateRegion?
    @State private var selected: SimulationStop?
    @State private var stops: [SimulationStop] = []
    @State private var preview: PlannedRoute?
    @State private var editing = false
    @State private var loading = false
    @State private var hasPresentedRoutePreview = false
    @State private var error: String?
    @State private var simulationErrorMessage = ""
    @State private var showsSimulationError = false
    @State private var setup = false
    @State private var filePicker = false
    @State private var pinTarget: OmegaPinKind?
    @State private var replacingPinID: UUID?
    @State private var renamingPin: OmegaPinnedPlace?
    @State private var renamingBookmark: LocationBookmark?
    @State private var customPinPlace: SimulationStop?
    @State private var editedName = ""
    @State private var showsNameEditor = false
    @State private var leaveLater = false
    @State private var arriveBy = false
    @State private var arrivalDate = Date.now.addingTimeInterval(3600)
    @State private var editingRouteID: UUID?
    @State private var sheetScrollRequest = 0
    @State private var sheetScrollTask: Task<Void, Never>?
    @State private var sheetScrollTarget = SheetScrollTarget.top
    @State private var librarySection: LibrarySection?
    @State private var namingRoute = false
    @State private var renamingRouteID: UUID?
    @State private var routeToSave: [SimulationStop] = []
    @State private var savedFeedback: String?
    @State private var removedStop: (stop: SimulationStop, index: Int)?
    @State private var departureDate = Date.now.addingTimeInterval(3600)
    @State private var dwellStopID: UUID?
    @State private var dwellMinutes = 0.0
    @State private var routeTask: Task<Void, Never>?
    @State private var roadMetadataRequests: [UUID: RoadMetadataRequest] = [:]
    @State private var planner = RoutePlanner()
    @State private var trafficPlanner = TrafficLightPlanner()
    @State private var requestID = UUID()
    @State private var searchTarget: RouteSearchTarget?
    @State private var needsStart = false
    @State private var applyingRoute = false
    @State private var concludingActionID: UUID?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var followsSimulation = false
    @State private var focusFlight: MapCamera?
    @State private var focusGeneration = 0
    @State private var isFocusing = false
    @State private var previousAcceptedCoordinate: CLLocationCoordinate2D?
    @State private var simulatedHeading = 0.0
    @State private var visibleMapHeading = 0.0
    @State private var lastFollowUpdate: Date?
    @State private var mapSize = CGSize(width: 430, height: 932)
    @FocusState private var searchFocused: Bool
    @State private var searchEngaged = false
    @AppStorage("routeSpeedUsesMPH") private var usesMPH = true
    @AppStorage("omegaRedLightProbability") private var redLightProbability = 0.5
    @AppStorage("omegaMappedTrafficLights") private var mappedTrafficLights = true
    @AppStorage("omegaRoadMetadataAllowed") private var roadMetadataAllowed = false

    // The moving route and an edit draft may load independently. Keeping each
    // request with its route prevents an edit or late response from stealing
    // the active route's work or showing another route's loading status.
    private struct RoadMetadataRequest {
        let id = UUID()
        let probability: Double
        let includesLights: Bool
        let online: Bool
        var source: RoadDetailSource?
        var signalCoordinates: [UUID: CLLocationCoordinate2D] = [:]
        var progress = 0.0
        var mappedLimitFraction = 0.0
        var task: Task<Void, Never>?
        var isLoading = true
        var failed = false
        var providerUnavailable = false
        var notice: String?
        var retryAt: Date?
    }

    private enum SheetScrollTarget: String {
        case top = "sheet-top"
        case options = "route-options"
        case speed = "speed-options"
        case roads = "road-options"
    }

    private enum LibrarySection: String, CaseIterable, Identifiable {
        case places = "Places", recents = "Recents", routes = "Saved Routes"
        var id: String { rawValue }
    }

    private enum RouteSearchTarget: Equatable {
        case startingLocation
        case replace(UUID)
        case addStop
    }

    private enum SheetContentIdentity: Hashable {
        case browse, place(UUID), editor, stopSearch, trip
    }

    // Animate only user-visible state boundaries. Playback coordinates and road
    // metadata continue to update independently of the sheet's presentation.
    private var sheetContentIdentity: SheetContentIdentity {
        if tripIsVisible { return .trip }
        if searchTarget != nil { return .stopSearch }
        if !stops.isEmpty || editing || needsStart { return .editor }
        if let selected { return .place(selected.id) }
        return .browse
    }
    private var panelMotion: Animation { OmegaMotion.panel(reduceMotion: reduceMotion) }
    private var detailMotion: Animation { OmegaMotion.detail(reduceMotion: reduceMotion) }
    private var fadeMotion: Animation { OmegaMotion.fade(reduceMotion: reduceMotion) }
    private var panelTransition: AnyTransition { OmegaMotion.content(reduceMotion: reduceMotion) }
    private var rowTransition: AnyTransition {
        reduceMotion ? .opacity : .opacity.combined(with: .offset(x: 12))
    }

    private var route: PlannedRoute? { editing ? (preview ?? session.plannedRoute) : (session.plannedRoute ?? preview) }
    private var visibleStops: [SimulationStop] { stops.isEmpty ? (route?.stops ?? []) : stops }
    private var units: OmegaUnits { OmegaUnits(usesMPH: usesMPH) }
    private var searchPrompt: String {
        if let pinTarget { return "Find \(pinTarget == .custom ? "a pinned place" : pinTarget.title)" }
        switch searchTarget {
        case .startingLocation: return "Search starting location"
        case .replace: return "Search replacement stop"
        case .addStop: return stops.count == 1 ? "Search for a destination" : "Search for a stop"
        case nil: return "Search Omega"
        }
    }
    private var routeEditorTitle: String {
        switch searchTarget {
        case .startingLocation: return "Starting Location"
        case .replace: return "Replace Stop"
        case .addStop: return stops.count == 1 ? "Destination" : "Add Stop"
        case nil: return editing ? "Edit Route" : "Build Route"
        }
    }
    private var speed: Binding<Double> {
        Binding(get: { session.speedMetersPerSecond * units.speedMultiplier },
                set: { session.speedMetersPerSecond = $0 / units.speedMultiplier })
    }
    private var speedRange: ClosedRange<Double> {
        // Unit conversion must preserve speed, including values near either slider endpoint.
        min(1, speed.wrappedValue)...max(units.maximumSpeed, speed.wrappedValue)
    }
    private var tripIsVisible: Bool { session.plannedRoute != nil && !editing }
    private var playbackTitle: String {
        if session.playbackState == .paused { return "Paused" }
        if let wait = session.currentWait {
            switch wait.kind {
            case .departure: return "Leaving later"
            case .stop: return "Staying at stop"
            case .trafficLight: return "Red light"
            }
        }
        return session.playbackState == .playing ? "Simulating" : session.playbackState == .arrived ? "Arrived" : "Paused"
    }
    private var speedLabel: String {
        let value = tripIsVisible && session.useRoadSpeeds ? session.effectiveSpeedMetersPerSecond * units.speedMultiplier : speed.wrappedValue
        return "\(Int(value.rounded())) \(units.speedSymbol)"
    }
    private var currentSpeedLabel: String {
        let moving = session.playbackState == .playing && session.currentWait == nil
        let value = moving ? session.effectiveSpeedMetersPerSecond * units.speedMultiplier : 0
        return "\(Int(max(0, value).rounded()))"
    }
    private var timingLabel: String {
        if arriveBy { return "Arrive by \(arrivalDate.formatted(date: .omitted, time: .shortened))" }
        if leaveLater && !editing { return "Leave at \(departureDate.formatted(date: .omitted, time: .shortened))" }
        return "Leave Now"
    }
    private var contentFill: Color { Color(uiColor: .secondarySystemGroupedBackground).opacity(reduceTransparency ? 1 : 0.68) }
    // Three distinct stops. A single intermediate height moves with the task.
    private var browseDetent: PresentationDetent { .height(dynamicTypeSize.isAccessibilitySize ? 464 : 386) }
    private var placeDetent: PresentationDetent { .height(dynamicTypeSize.isAccessibilitySize ? 520 : (session.isActive ? 316 : 250)) }
    private var compactDetent: PresentationDetent {
        let wait = session.currentWait != nil
        if dynamicTypeSize.isAccessibilitySize {
            return .height(session.playbackState == .arrived ? 345 : wait ? 345 : 278)
        }
        return .height(wait ? 260 : 204)
    }
    private var previewDetent: PresentationDetent {
        .height(dynamicTypeSize.isAccessibilitySize ? 640 : 466)
    }
    private var peekDetent: PresentationDetent { .height(showsDraftActionBar ? 162 : 84) }
    private var restingDetent: PresentationDetent {
        switch sheetContentIdentity {
        case .trip: return compactDetent
        case .editor, .stopSearch: return previewDetent
        case .place: return placeDetent
        case .browse: return browseDetent
        }
    }
    private var availableDetents: Set<PresentationDetent> {
        [peekDetent, restingDetent, .large]
    }
    private var isSearching: Bool { searchEngaged || !query.isEmpty || pinTarget != nil || searchTarget != nil }
    private var holding: Bool { session.isActive && session.plannedRoute == nil && !applyingRoute }
    private var mapAccessoryOffset: CGFloat {
        verticalSizeClass == .compact ? 12 : min(max(0, mapSize.height - 145), presentedHeight + 10)
    }

    /// Draw a miniature signal only on the red approaches that are still in
    /// the preview plan. Avoid hundreds of annotations on long journeys.
    private var previewSignals: [OmegaSignalMarker] {
        guard !tripIsVisible, let preview, mappedTrafficLights,
              let lookup = roadMetadataRequests[preview.id]?.signalCoordinates,
              !lookup.isEmpty else { return [] }
        return plannedReds(preview).prefix(32).compactMap { light in
            guard let point = lookup[light.id] else { return nil }
            return OmegaSignalMarker(id: light.id, point: point, seconds: light.delaySeconds)
        }
    }
    private func plannedReds(_ value: PlannedRoute) -> [TrafficLightDecision] {
        if tripIsVisible { return session.plannedRedLights }
        let skips = arriveBy ? previewTiming(value).skipped : []
        return value.trafficLights.filter { $0.delaySeconds > 0 && !skips.contains($0.id) }
    }

    var body: some View {
        mapCanvas
            .onGeometryChange(for: CGSize.self) { $0.size } action: { mapSize = $0 }
            .sheet(isPresented: $sheetVisible) { mapSheet }
            .tint(OmegaMapPalette.blue)
            .onAppear {
                if FileManager.default.fileExists(atPath: PairingFileStore.prepareURL().path) { startTunnelInBackground() }
                if let route = session.plannedRoute ?? preview { loadRoadMetadata(for: route) }
            }
        .onChange(of: roadMetadataAllowed) { _, _ in refreshTrafficPlanIfNeeded() }
        .onChange(of: mappedTrafficLights) { _, _ in refreshTrafficPlanIfNeeded() }
        .task(id: redLightProbability) {
            let saved = redLightProbability
            do { try await Task.sleep(for: .milliseconds(220)) } catch { return }
            if mappedTrafficLights, saved == redLightProbability,
               roadMetadataRequests.values.contains(where: { $0.probability != saved }) {
                refreshTrafficPlanIfNeeded()
            }
        }
        .onChange(of: session.plannedRoute?.id) { _, _ in
            pruneRoadMetadataRequests()
            if let activeRoute = session.plannedRoute { loadRoadMetadata(for: activeRoute) }
        }
        .onChange(of: session.playbackState == .arrived) { _, arrived in
            if arrived, let routeID = session.plannedRoute?.id { cancelRoadMetadata(for: routeID) }
        }
        .onChange(of: query) { _, value in
            if !value.isEmpty { currentLocation.cancel() }
            placeSearch.update(inlineCoordinate == nil ? value : "", region: searchRegion)
            if !value.isEmpty { setDetent(.large) }
        }
        .onChange(of: tripIsVisible) { _, visible in
            if visible {
                syncActiveTiming()
                // Go, Apply Changes, and closing an edit all reveal the live trip.
                // Reset only on that transition, never for waits or metadata updates.
                requestSheetScroll(.top)
            }
        }
        .onChange(of: session.currentWait != nil) { _, _ in
            if tripIsVisible, detent != .large && detent != peekDetent { setDetent(compactDetent) }
        }
        .onReceive(session.$coordinate) { point in
            if let point, let previous = previousAcceptedCoordinate, session.plannedRoute != nil,
               CLLocation(latitude: previous.latitude, longitude: previous.longitude)
                .distance(from: CLLocation(latitude: point.latitude, longitude: point.longitude)) > 0.5 {
                updateHeading(from: previous, to: point)
            }
            let moved = previousAcceptedCoordinate?.latitude != point?.latitude ||
                previousAcceptedCoordinate?.longitude != point?.longitude
            previousAcceptedCoordinate = point
            if followsSimulation, !isFocusing, moved, !editing, let point { center(on: point, following: true) }
        }
        .onChange(of: currentLocation.result?.id) { _, _ in
            if let result = currentLocation.result, searchTarget != nil { choose(result) }
        }
        .onChange(of: session.isActive) { _, active in
            if !active, editing { cancelDraft() }
        }
        .onChange(of: setup) { _, presented in if presented { cancelSheetScroll() } }
        .onChange(of: librarySection) { _, section in if section != nil { cancelSheetScroll() } }
    }

    // MARK: - Map and camera

    private var mapCanvas: some View {
        MapReader { proxy in
            Map(position: $camera) {
                if session.coordinate == nil { UserAnnotation() }
                if let route {
                    MapPolyline(coordinates: route.coordinates)
                        .stroke(tripIsVisible ? Color.secondary.opacity(0.48) : OmegaMapPalette.routeBorder,
                                style: StrokeStyle(lineWidth: tripIsVisible ? 6 : 10, lineCap: .round, lineJoin: .round))
                    if !tripIsVisible || !session.remainingRouteCoordinates.isEmpty {
                        MapPolyline(coordinates: tripIsVisible ? session.remainingRouteCoordinates : route.coordinates)
                            .stroke(OmegaMapPalette.blue, style: StrokeStyle(lineWidth: 7, lineCap: .round, lineJoin: .round))
                    }
                }
                ForEach(previewSignals) { light in
                    Annotation("Red light", coordinate: light.point) {
                        OmegaRedLightMarker()
                            .accessibilityLabel("Red light, \(waitLabel(light.seconds))")
                    }.annotationTitles(.hidden)
                }
                ForEach(Array(visibleStops.enumerated()), id: \.element.id) { index, stop in
                    if index != 0 || needsStart || session.plannedRoute == nil {
                        Marker(stop.title, systemImage: !needsStart && index == 0 ? "location.fill" : index == visibleStops.count - 1 ? "mappin" : "\(index).circle.fill", coordinate: stop.coordinate)
                            .tint(!needsStart && index == 0 ? OmegaMapPalette.blue : index == visibleStops.count - 1 ? .red : .orange)
                    }
                }
                if let selected { Marker(selected.title, coordinate: selected.coordinate).tint(.red) }
                if let point = session.coordinate {
                    Annotation("Simulated location", coordinate: point) {
                        OmegaHeadingDot(heading: simulatedHeading - visibleMapHeading)
                            .accessibilityLabel("Simulated location")
                            .accessibilityValue("Heading \(Int((simulatedHeading.truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360))) degrees")
                    }.annotationTitles(.hidden)
                }
            }
            .mapStyle(mapLayer.style)
            .mapCameraKeyframeAnimator(trigger: focusGeneration) { current in
                let target = focusFlight ?? current
                KeyframeTrack(\MapCamera.centerCoordinate) {
                    CubicKeyframe(target.centerCoordinate, duration: 0.64)
                }
                KeyframeTrack(\MapCamera.distance) {
                    CubicKeyframe(target.distance, duration: 0.68)
                }
                KeyframeTrack(\MapCamera.heading) {
                    CubicKeyframe(continuousHeading(target.heading, from: current.heading), duration: 0.68)
                }
                KeyframeTrack(\MapCamera.pitch) {
                    CubicKeyframe(target.pitch, duration: 0.68)
                }
            }
            .task(id: focusGeneration) {
                guard isFocusing else { return }
                do { try await Task.sleep(for: .milliseconds(700)) } catch { return }
                isFocusing = false
                if tripIsVisible, followsSimulation, let point = session.coordinate {
                    center(on: point, following: true)
                }
            }
            // Avoid overriding the initial focus or a gesture with the dot's
            // interpolation. The camera owns motion while following a trip.
            .animation(reduceMotion || !tripIsVisible || followsSimulation ? nil : .linear(duration: 0.48), value: followsSimulation ? 0 : session.traveled)
            .mapControls {
                if !tripIsVisible { MapCompass(); MapScaleView() }
            }
            .onMapCameraChange(frequency: .continuous) { context in
                visibleMapHeading = continuousHeading(context.camera.heading, from: visibleMapHeading)
                if camera.positionedByUser { followsSimulation = false }
            }
            .onMapCameraChange(frequency: .onEnd) { context in
                searchRegion = context.region
                // A very early stop can interrupt the flight from route overview.
                // Settle on the last accepted point, unless the user panned away.
                guard tripIsVisible, followsSimulation, !isFocusing, !camera.positionedByUser,
                      let point = session.coordinate, session.currentWait != nil else { return }
                let offset = MKMapPoint(point).distance(to: MKMapPoint(context.camera.centerCoordinate))
                if offset > max(80, context.camera.distance * 0.12) { center(on: point) }
            }
            .onTapGesture { location in
                guard session.plannedRoute == nil || editing else { return }
                if let point = proxy.convert(location, from: .local) {
                    if isSearching && !mapPick && (pinTarget != nil || searchTarget != nil) {
                        searchFocused = false
                    }
                    choose(SimulationStop(title: "Dropped Pin", coordinate: point))
                }
            }
            .overlay(alignment: .bottom) {
                mapTools
                    .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                    .padding(.horizontal, 16)
                    .padding(.bottom, mapAccessoryOffset)
                    .opacity(verticalSizeClass != .compact && presentedHeight > mapSize.height - (tripIsVisible ? 244 : 160) ? 0 : 1)
                    .animation(fadeMotion, value: detent == .large)
            }
        }
        .overlay(alignment: .top) {
            ZStack {
                if tripIsVisible {
                    playbackBanner.dynamicTypeSize(...DynamicTypeSize.accessibility2)
                        .padding(.horizontal, 12).padding(.top, 8)
                        .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
                }
            }.animation(panelMotion, value: tripIsVisible)
        }
    }

    // MARK: - Sheet presentation

    private var mapSheet: some View {
        ScrollViewReader { scrollProxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ZStack(alignment: .topLeading) {
                        sheetPrimaryContent
                            .id(sheetContentIdentity)
                            .transition(panelTransition)
                    }
                    .animation(panelMotion, value: sheetContentIdentity)
                    if !query.isEmpty { searchResults.transition(.opacity) }
                    if let savedFeedback {
                        Label(savedFeedback, systemImage: "checkmark.circle.fill")
                            .font(.footnote).foregroundStyle(.secondary)
                            .accessibilityElement(children: .combine)
                            .transition(rowTransition)
                    }

                    if let message = error, stops.isEmpty && !editing {
                        Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red).font(.callout)
                            .transition(.opacity)
                    }
                }.padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 16)
                    .id(SheetScrollTarget.top.rawValue)
                    .animation(detailMotion, value: query.isEmpty)
                    .animation(detailMotion, value: savedFeedback)
                    .animation(fadeMotion, value: error ?? session.playbackError)
            }
            .scrollDismissesKeyboard(.interactively)
            .modifier(OmegaScrollInteraction { cancelSheetScroll() })
            .onChange(of: sheetScrollRequest) { _, request in
                let target = sheetScrollTarget
                sheetScrollTask?.cancel()
                sheetScrollTask = Task { @MainActor in
                    // The new content is mounted on the next update. Do not wait for
                    // the spring or override an intervening drag.
                    await Task.yield()
                    guard !Task.isCancelled, sheetScrollRequest == request else { return }
                    withAnimation(target == .top ? nil : OmegaMotion.scroll(reduceMotion: reduceMotion)) {
                        scrollProxy.scrollTo(target.rawValue, anchor: .top)
                    }
                    sheetScrollTask = nil
                }
            }
            .onDisappear { cancelSheetScroll() }
        }
            .modifier(OmegaScrollEdge(hasBar: showsDraftActionBar))
            .safeAreaInset(edge: .bottom, spacing: 0) {
                draftActionBar
                    .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                    .animation(detailMotion, value: showsDraftActionBar)
            }
            .scrollIndicators(.hidden)
            .onChange(of: session.playbackError, initial: true) { _, message in
                guard let message else { return }
                simulationErrorMessage = message
                showsSimulationError = true
            }
            .alert("Simulation Unavailable", isPresented: $showsSimulationError) {
                Button("Settings") { setup = true }
                Button("OK", role: .cancel) { }
            } message: {
                Text(simulationErrorMessage)
            }
            .presentationDetents(availableDetents, selection: $detent)
            .presentationDragIndicator(.visible)
            .presentationContentInteraction(.resizes)
            .presentationCompactAdaptation(.none)
            .modifier(OmegaSheetMaterial())
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.height.rounded()
            } action: { height in
                if height > 0 { presentedHeight = height }
            }
            .onChange(of: availableDetents, initial: true) { _, options in
                if !options.contains(detent) { setDetent(restingDetent) }
            }
            .onChange(of: detent) { _, value in
                if value != .large {
                    searchFocused = false
                    if query.isEmpty { searchEngaged = false }
                }
                if value == peekDetent { requestSheetScroll(.top) }
            }
            .onChange(of: sheetContentIdentity) { _, _ in
                if sheetScrollTask == nil || sheetScrollTarget == .top { requestSheetScroll(.top) }
            }
            .onChange(of: searchFocused) { _, focused in
                if focused { searchEngaged = true; setDetent(.large); mapPick = false }
            }
            .task(id: savedFeedback) {
                guard let feedback = savedFeedback else { return }
                do { try await Task.sleep(for: .seconds(2.4)) } catch { return }
                if savedFeedback == feedback { savedFeedback = nil }
            }
            .presentationBackgroundInteraction(.enabled)
            .interactiveDismissDisabled()
            .sheet(isPresented: $setup) {
                SettingsView(onClose: { setup = false })
            }
            .onReceive(NotificationCenter.default.publisher(for: Notification.Name("ShowPairingFilePicker"))) { _ in
                if !setup { setup = true }
            }
            .sheet(item: $librarySection, onDismiss: finishLibraryAction) { section in librarySheet(section) }
            .sheet(isPresented: Binding(get: { dwellStopID != nil }, set: { if !$0 { dwellStopID = nil } })) { dwellSheet }
            .alert(namingRoute ? "Save Route" : customPinPlace != nil ? "Name Pinned Place" : "Rename Place", isPresented: $showsNameEditor) {
                TextField("Name", text: $editedName)
                Button("Cancel", role: .cancel) { clearNameEditor() }
                Button("Save") { saveNameEdit() }.disabled(editedName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .fileImporter(isPresented: $filePicker, allowedContentTypes: CoordinateImportParser.supportedContentTypes) { result in
                do {
                    let url = try result.get()
                    let points = try CoordinateImportParser.parse(url: url)
                    if points.count == 1, let first = points.first {
                        choose(SimulationStop(title: url.deletingPathExtension().lastPathComponent, coordinate: first))
                    } else {
                        // An imported path owns the draft immediately. A previous
                        // MapKit or road-details task must not replace its geometry.
                        routeTask?.cancel(); planner.cancel(); requestID = UUID(); loading = false
                        error = nil
                        let geometry = RouteGeometry(points)
                        preview = PlannedRoute(coordinates: points, stopDistances: [geometry.length], stops: [
                            SimulationStop(title: "Imported Start", coordinate: points[0]),
                            SimulationStop(title: "Imported End", coordinate: points[points.count - 1])
                        ])
                        stops = preview!.stops; selected = nil; needsStart = false; searchTarget = nil; setDetent(previewDetent)
                        hasPresentedRoutePreview = true
                        if let preview { fitRouteAboveCard(preview); loadRoadMetadata(for: preview) }
                    }
                } catch { self.error = error.localizedDescription }
            }

    }

    // MARK: - Map controls and search

    private var mapTools: some View {
        OmegaControlGroup(spacing: 12) {
            HStack(alignment: .bottom, spacing: 12) {
                if sheetContentIdentity == .browse && !isSearching {
                    Button { beginNewRoute() } label: {
                        Label("Build Route", systemImage: "arrow.triangle.turn.up.right.diamond.fill")
                            .font(.headline).padding(.horizontal, 4).frame(minHeight: 36)
                    }.omegaGlassButton().foregroundStyle(.primary)
                        .transition(panelTransition)
                } else if mapPick {
                    Label("Tap the map", systemImage: "mappin.and.ellipse")
                        .font(.headline).padding(.horizontal, 18).frame(minHeight: 50)
                        .omegaGlass(in: Capsule()).allowsHitTesting(false)
                        .transition(panelTransition)
                }
                Spacer(minLength: 0)
                VStack(spacing: 0) {
                    if let route, searchTarget == nil {
                        Button {
                            followsSimulation = false
                            fitRouteAboveCard(route)
                        } label: {
                            Image(systemName: "point.topleft.down.to.point.bottomright.curvepath")
                                .frame(width: 50, height: 50)
                        }.accessibilityLabel("Show entire route")
                    } else {
                        Menu {
                            Picker("Map", selection: $mapLayer) {
                                ForEach(OmegaMapLayer.allCases) { layer in
                                    Label(layer.rawValue, systemImage: layer.symbol).tag(layer)
                                }
                            }
                        } label: {
                            OmegaStatusSymbol(name: mapLayer.symbol).frame(width: 50, height: 50)
                        }.accessibilityLabel("Map style").accessibilityValue(mapLayer.rawValue)
                    }
                    Divider().frame(width: 32)
                    Button {
                        if let point = session.coordinate { followsSimulation = true; center(on: point) }
                        else { moveCamera(to: .userLocation(fallback: .automatic)) }
                    } label: {
                        OmegaStatusSymbol(name: followsSimulation ? "location.fill" : "location")
                            .frame(width: 50, height: 50)
                    }.accessibilityLabel(session.coordinate == nil ? "Show my location" : "Follow simulated location")
                }.font(.title3.weight(.medium)).foregroundStyle(.primary)
                    .omegaGlass(in: Capsule(), interactive: true)
            }
            .animation(detailMotion, value: route != nil)
            .animation(panelMotion, value: sheetContentIdentity)
            .animation(detailMotion, value: isSearching)
        }
    }

    @ViewBuilder private var sheetPrimaryContent: some View {
        if tripIsVisible { tripCard }
        else if !stops.isEmpty || editing || needsStart { routeEditor }
        else if let selected { placeCard(selected) }
        else {
            VStack(alignment: .leading, spacing: 14) {
                OmegaControlGroup(spacing: 8) {
                    HStack(spacing: 12) {
                        searchField
                        if isSearching {
                            Button {
                                cancelPinSearch()
                                setDetent(browseDetent)
                            } label: {
                                Image(systemName: "xmark").font(.title3.weight(.semibold)).frame(width: 46, height: 46)
                            }.foregroundStyle(.primary).omegaGlass(in: Circle(), interactive: true)
                                .omegaGlassIdentity("utility", in: searchGlass, reduceMotion: reduceMotion)
                                .accessibilityLabel("Cancel search")
                        } else {
                            Button { setup = true } label: {
                                Image(systemName: "gearshape.fill").font(.title3).frame(width: 46, height: 46)
                            }.foregroundStyle(.primary).omegaGlass(in: Circle(), interactive: true)
                                .omegaGlassIdentity("utility", in: searchGlass, reduceMotion: reduceMotion)
                                .accessibilityLabel("Omega LocSim settings")
                        }
                    }.animation(detailMotion, value: isSearching)
                }
                if query.isEmpty {
                    if let pinTarget {
                        Text("Choose a location for \(pinTarget.title).").font(.callout).foregroundStyle(.secondary)
                        quickPlaces.transition(panelTransition)
                    } else {
                        if holding { holdingControls.transition(panelTransition) }
                        pinnedPlaces.transition(panelTransition)
                    }
                }
            }
            .animation(detailMotion, value: pinTarget)
            .animation(detailMotion, value: holding)
        }
    }

    private var holdingControls: some View {
        HStack(spacing: 10) {
            Image(systemName: "location.fill").foregroundStyle(OmegaMapPalette.accent)
            Text("Holding location").font(.subheadline.weight(.semibold)).lineLimit(2)
            Spacer(minLength: 4)
            Button { concludeRoute(restoring: true) } label: {
                Text("Restore").font(.subheadline.bold()).frame(minHeight: 32)
            }.omegaGlassButton().accessibilityLabel("Restore Real Location")
                .disabled(concludingActionID != nil)
        }.padding(.leading, 14).padding(.trailing, 6).padding(.vertical, 6)
            .background(contentFill, in: RoundedRectangle(cornerRadius: 24))
    }

    @ViewBuilder private var quickPlaces: some View {
        VStack(spacing: 0) {
            if searchTarget != nil {
                Button {
                    if let point = session.coordinate {
                        choose(.init(title: "Simulated Location", coordinate: point))
                    } else { currentLocation.request() }
                } label: {
                    HStack {
                        searchRow(title: session.coordinate == nil ? "My Location" : "Simulated Location",
                                  subtitle: "", symbol: "location.fill")
                        if currentLocation.locating { ProgressView() }
                    }
                }.disabled(currentLocation.locating)
                if let message = currentLocation.message { Text(message).font(.footnote).foregroundStyle(.secondary) }
                Divider().padding(.leading, 48)
            }
            Button {
                searchFocused = false
                mapPick = true
                setDetent(peekDetent)
            } label: { searchRow(title: "Choose on Map", subtitle: "", symbol: "mappin.and.ellipse") }
            ForEach(library.pins) { pin in
                Divider().padding(.leading, 48)
                Button { choose(pin.simulationStop, subtitle: pinSubtitle(pin)) } label: {
                    searchRow(title: pin.name, subtitle: pinSubtitle(pin), symbol: pin.kind.symbol)
                }
            }
            ForEach(library.bookmarks) { place in
                Divider().padding(.leading, 48)
                Button { choose(.init(title: place.name, coordinate: place.coordinate)) } label: {
                    searchRow(title: place.name, subtitle: "Saved Place", symbol: "bookmark.fill")
                }
            }
            ForEach(library.recents.filter { $0.kind == .place }.prefix(5)) { recent in
                if let place = recent.place {
                    Divider().padding(.leading, 48)
                    Button { choose(place) } label: { searchRow(title: recent.title, subtitle: "Recent", symbol: "clock") }
                }
            }
        }.padding(.horizontal, 14).background(contentFill, in: RoundedRectangle(cornerRadius: 24))
            .buttonStyle(OmegaQuietButtonStyle())
    }

    private var pinnedPlaces: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 12) {
                sectionHeading("Places") { openLibrary(.places) }
                ScrollView(.horizontal) {
                    HStack(alignment: .top, spacing: 12) {
                        ForEach([OmegaPinKind.home, .work, .school]) { kind in
                            pinButton(kind: kind, pin: library.pin(kind))
                        }
                        ForEach(library.pins.filter { $0.kind == .custom }) { pin in
                            pinButton(kind: .custom, pin: pin)
                        }
                        Button { beginPinSearch(.custom) } label: {
                            VStack(spacing: 8) {
                                OmegaPlaceGlyph(symbol: "plus", color: OmegaMapPalette.accent, size: 78, filled: false)
                                Text("Add").font(.body.weight(.semibold)).foregroundStyle(.primary)
                            }.frame(width: dynamicTypeSize.isAccessibilitySize ? 124 : 86)
                        }.buttonStyle(OmegaQuietButtonStyle()).accessibilityLabel("Add pinned place")
                    }.padding(.vertical, 2)
                }.scrollIndicators(.hidden)
            }
            VStack(alignment: .leading, spacing: 12) {
                sectionHeading("Recents") { openLibrary(.recents) }
                if library.recents.isEmpty {
                    emptyCollection("Your recent locations and routes", detail: "Places you simulate and routes you start appear here.", symbol: "clock")
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(library.recents.prefix(3).enumerated()), id: \.element.id) { index, recent in
                            recentRow(recent)
                            if index < min(3, library.recents.count) - 1 { Divider().padding(.leading, 60) }
                        }
                    }.padding(.horizontal, 14).background(contentFill, in: RoundedRectangle(cornerRadius: 24))
                }
            }
            VStack(alignment: .leading, spacing: 12) {
                sectionHeading("Saved Routes") { openLibrary(.routes) }
                if library.savedRoutes.isEmpty {
                    Button { beginNewRoute() } label: {
                        HStack(spacing: 16) {
                            Image(systemName: "point.topleft.down.to.point.bottomright.curvepath")
                                .font(.title).frame(width: 52, height: 60)
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Build Route").font(.headline).foregroundStyle(.primary)
                                Text("Keep your regular trips in one place.").font(.subheadline).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                            Image(systemName: "plus.circle.fill").font(.title2)
                        }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
                            .background(contentFill, in: RoundedRectangle(cornerRadius: 24))
                    }.buttonStyle(OmegaQuietButtonStyle())
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: dynamicTypeSize.isAccessibilitySize ? 280 : 160), spacing: 12)], spacing: 12) {
                        ForEach(library.savedRoutes.prefix(4)) { saved in savedRouteCard(saved) }
                    }
                }
            }
        }
            .animation(detailMotion, value: library.pins.map(\.id))
            .animation(detailMotion, value: library.recents.map(\.id))
            .animation(detailMotion, value: library.savedRoutes.map(\.id))
    }

    // MARK: - Places, Recents and Saved Routes

    private func sectionHeading(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Text(title).font(.title2.bold()).foregroundStyle(.primary)
                Image(systemName: "chevron.right").font(.headline).foregroundStyle(.tertiary)
                Spacer()
            }.frame(minHeight: 44).contentShape(Rectangle())
        }.buttonStyle(OmegaQuietButtonStyle()).accessibilityLabel("Show all \(title.lowercased())")
    }

    private func emptyCollection(_ title: String, detail: String, symbol: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: symbol).font(.title2).foregroundStyle(.secondary).frame(width: 30)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                Text(detail).font(.subheadline).foregroundStyle(.secondary)
            }
        }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
            .background(contentFill, in: RoundedRectangle(cornerRadius: 24))
    }

    private func pinButton(kind: OmegaPinKind, pin: OmegaPinnedPlace?) -> some View {
        let tint = kind.color
        return Button {
            if let pin { choose(pin.simulationStop, subtitle: pinSubtitle(pin)) }
            else { beginPinSearch(kind) }
        } label: {
            VStack(spacing: 8) {
                OmegaPlaceGlyph(symbol: kind.symbol, color: tint, size: 78, filled: pin != nil)
                    .animation(detailMotion, value: pin != nil)
                Text(pin?.name ?? kind.title).font(.body.weight(.semibold)).foregroundStyle(.primary)
                    .lineLimit(2).multilineTextAlignment(.center)
                Group {
                    if let pin {
                        if session.coordinate != nil {
                            Text(proximity(to: pin.coordinate))
                        } else if pin.name != pin.placeName {
                            ViewThatFits(in: .horizontal) {
                                Text(pin.placeName).fixedSize(horizontal: true, vertical: false)
                                Text(pin.placeName).font(.caption).fixedSize(horizontal: true, vertical: false)
                                Text("Pinned")
                            }
                        } else { Text("Pinned") }
                    } else { Text("Set Up") }
                }.font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
            }.frame(width: dynamicTypeSize.isAccessibilitySize ? 124 : 86).contentShape(Rectangle())
        }.buttonStyle(OmegaQuietButtonStyle())
            .accessibilityLabel(pin.map { "\($0.name), \(pinSubtitle($0))" } ?? "Add \(kind.title)")
            .contextMenu {
                if let pin {
                    Button { beginPinSearch(kind, replacing: pin.id) } label: { Label("Change Location", systemImage: "magnifyingglass") }
                    Button { beginRename(pin: pin) } label: { Label("Rename", systemImage: "pencil") }
                    Button(role: .destructive) { library.removePin(pin.id) } label: { Label("Remove Pin", systemImage: "pin.slash") }
                }
            }
    }

    private func pinSubtitle(_ pin: OmegaPinnedPlace) -> String {
        guard pin.placeName.isEmpty || pin.placeName == pin.name else { return pin.placeName }
        return String(format: "%.5f, %.5f", pin.latitude, pin.longitude)
    }

    private func proximity(to point: CLLocationCoordinate2D) -> String {
        guard let current = session.coordinate else { return "Pinned" }
        let distance = CLLocation(latitude: current.latitude, longitude: current.longitude)
            .distance(from: CLLocation(latitude: point.latitude, longitude: point.longitude))
        return distance < 100 ? "Close By" : distanceLabel(distance)
    }

    private func recentRow(_ recent: OmegaRecentActivity) -> some View {
        HStack(spacing: 8) {
            Button { openRecent(recent) } label: {
                HStack(spacing: 12) {
                    Image(systemName: recent.symbol).font(.headline).foregroundStyle(.white)
                        .frame(width: 36, height: 36)
                        .background(recent.kind == .route ? OmegaMapPalette.blue : Color.pink, in: Circle())
                    VStack(alignment: .leading, spacing: 3) {
                        Text(recent.title).font(.headline).foregroundStyle(.primary).lineLimit(2)
                        Text(recent.subtitle).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.frame(minHeight: 64).padding(.vertical, 6).contentShape(Rectangle())
            }.buttonStyle(OmegaQuietButtonStyle())
            Menu {
                Button { openRecent(recent) } label: { Label(recent.kind == .route ? "Build Route" : "View Place", systemImage: recent.symbol) }
                if recent.kind == .route {
                    Button { nameRoute(recent.simulationStops, name: recent.title) } label: { Label("Save Route", systemImage: "bookmark") }
                } else if let place = recent.place {
                    if let saved = bookmark(for: place) {
                        Button(role: .destructive) { library.removeBookmark(saved.id); savedFeedback = "Removed from Saved Places" } label: {
                            Label("Remove from Saved Places", systemImage: "bookmark.slash")
                        }
                    } else {
                        Button { library.saveBookmark(place); savedFeedback = "Place saved" } label: { Label("Save Place", systemImage: "bookmark") }
                    }
                }
                Button(role: .destructive) { library.removeRecent(recent.id) } label: { Label("Remove from Recents", systemImage: "trash") }
            } label: { Image(systemName: "ellipsis").font(.headline).frame(width: 44, height: 44) }
                .accessibilityLabel("Options for \(recent.title)")
        }
    }

    private func savedRouteCard(_ saved: OmegaSavedRoute) -> some View {
        Button { loadRoute(saved.simulationStops) } label: {
            VStack(alignment: .leading, spacing: 0) {
                OmegaRouteDrawing(stops: saved.stops).frame(height: 92)
                VStack(alignment: .leading, spacing: 4) {
                    Text(saved.name).font(.headline).foregroundStyle(.primary).lineLimit(2)
                    Text(saved.subtitle).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                }.frame(maxWidth: .infinity, alignment: .leading).padding(14)
            }.multilineTextAlignment(.leading).background(contentFill)
                .clipShape(RoundedRectangle(cornerRadius: 23)).contentShape(Rectangle())
        }.buttonStyle(OmegaQuietButtonStyle()).accessibilityLabel("Build route, \(saved.name), \(saved.subtitle)")
            .overlay(alignment: .topTrailing) {
                Menu {
                    Button { loadRoute(saved.simulationStops) } label: { Label("Build Route", systemImage: "car.fill") }
                    Button { nameRoute(saved.simulationStops, name: saved.name, replacing: saved.id) } label: { Label("Rename", systemImage: "pencil") }
                    Button(role: .destructive) { library.removeSavedRoute(saved.id) } label: { Label("Delete Route", systemImage: "trash") }
                } label: {
                    Image(systemName: "ellipsis").font(.headline).foregroundStyle(.white).frame(width: 32, height: 32)
                        .background(.black.opacity(0.48), in: Circle()).frame(width: 44, height: 44)
                }.accessibilityLabel("Options for \(saved.name)").padding(3)
            }
    }

    private func afterLibraryDismissal(_ action: @escaping () -> Void) {
        if librarySection == nil { action() }
        else { pendingLibraryAction = action; librarySection = nil }
    }
    private func finishLibraryAction() {
        let action = pendingLibraryAction
        pendingLibraryAction = nil
        action?()
    }
    private func openLibrary(_ section: LibrarySection) { librarySection = section }
    private func openRecent(_ recent: OmegaRecentActivity) {
        librarySection = nil
        if recent.kind == .route { loadRoute(recent.simulationStops) }
        else if let place = recent.place { choose(place) }
    }
    private func loadRoute(_ values: [SimulationStop]) {
        guard session.plannedRoute == nil, values.count >= 2 else { return }
        cancelDraft(); librarySection = nil; selected = nil; stops = values
        followsSimulation = false; needsStart = false; setDetent(.large); calculate()
    }
    private func beginNewRoute() {
        guard session.plannedRoute == nil else { return }
        cancelDraft()
        selected = nil
        needsStart = true
        afterLibraryDismissal { beginStopSearch(.startingLocation) }
    }
    private func nameRoute(_ values: [SimulationStop], name: String? = nil, replacing id: UUID? = nil) {
        routeToSave = values; renamingRouteID = id; editedName = name ?? values.last?.title ?? "Route"
        namingRoute = true
        afterLibraryDismissal { showsNameEditor = true }
    }

    private func librarySheet(_ section: LibrarySection) -> some View {
        NavigationStack {
            List {
                if section == .places {
                    Section("Pinned Places") {
                        ForEach(library.pins) { pin in
                            HStack(spacing: 12) {
                                Button { choose(.init(title: pin.name, coordinate: pin.coordinate)); librarySection = nil } label: {
                                    Label {
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(pin.name).font(.headline)
                                            Text(pinSubtitle(pin)).font(.subheadline).foregroundStyle(.secondary)
                                        }
                                    } icon: { Image(systemName: pin.kind.symbol).foregroundStyle(OmegaMapPalette.blue) }
                                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                }.foregroundStyle(.primary)
                                Menu {
                                    Button { afterLibraryDismissal { beginPinSearch(pin.kind, replacing: pin.id) } } label: { Label("Change Location", systemImage: "magnifyingglass") }
                                    Button { beginRename(pin: pin) } label: { Label("Rename", systemImage: "pencil") }
                                    Button(role: .destructive) { library.removePin(pin.id) } label: { Label("Remove Pin", systemImage: "pin.slash") }
                                } label: { Image(systemName: "ellipsis").frame(width: 44, height: 44) }
                                    .accessibilityLabel("Options for \(pin.name)")
                            }
                        }
                        Button { afterLibraryDismissal { beginPinSearch(.custom) } } label: { Label("Add Place", systemImage: "plus") }
                    }
                    Section("Saved Places") {
                        if library.bookmarks.isEmpty { Text("Save a place from its place card.").foregroundStyle(.secondary) }
                        ForEach(library.bookmarks) { bookmark in
                            HStack {
                                Button { choose(.init(title: bookmark.name, coordinate: bookmark.coordinate)); librarySection = nil } label: {
                                    Label(bookmark.name, systemImage: "bookmark.fill").frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                }.foregroundStyle(.primary)
                                Button { beginRename(bookmark: bookmark) } label: { Image(systemName: "pencil").frame(width: 44, height: 44) }
                                    .accessibilityLabel("Rename \(bookmark.name)")
                            }
                        }.onDelete(perform: library.removeBookmarks)
                    }
                    Section { Button { afterLibraryDismissal { filePicker = true } } label: { Label("Import Coordinates", systemImage: "square.and.arrow.down") } }
                } else if section == .recents {
                    if library.recents.isEmpty { Text("Recent routes and simulated places will appear here.").foregroundStyle(.secondary) }
                    ForEach(library.recents) { recent in recentRow(recent) }
                } else {
                    Button { beginNewRoute() } label: { Label("Build Route", systemImage: "plus") }
                    if library.savedRoutes.isEmpty { Text("Save a route from its preview or from Recents.").foregroundStyle(.secondary) }
                    ForEach(library.savedRoutes) { saved in savedRouteCard(saved).listRowBackground(Color.clear).listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0)) }
                }
            }.buttonStyle(.borderless).navigationTitle(section.rawValue)
                .animation(detailMotion, value: library.pins.map(\.id))
                .animation(detailMotion, value: library.bookmarks.map(\.id))
                .animation(detailMotion, value: library.recents.map(\.id))
                .animation(detailMotion, value: library.savedRoutes.map(\.id))
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { librarySection = nil } } }
        }
    }

    // MARK: - Route options

    private func routeOptions(active: Bool) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Divider().padding(.bottom, -12)
            HStack {
                Text("Route Options").font(.title2.bold())
                Spacer()
                Image(systemName: "slider.horizontal.3").foregroundStyle(.secondary)
            }.padding(.top, 16).id(SheetScrollTarget.options.rawValue).accessibilityAddTraits(.isHeader)
                .opacity(active && detent != .large && verticalSizeClass != .compact ? 0 : 1)
                .animation(fadeMotion, value: detent == .large)
            VStack(alignment: .leading, spacing: 14) {
                Text(active || editing ? "Arrival Time" : "Schedule").font(.headline)
                Picker("Schedule", selection: Binding(get: {
                    arriveBy ? 2 : leaveLater ? 1 : 0
                }, set: { value in
                    arriveBy = value == 2; leaveLater = value == 1
                    if departureDate < .now { departureDate = .now.addingTimeInterval(3600) }
                    if arrivalDate < .now { arrivalDate = .now.addingTimeInterval(max(3600, session.remainingDuration)) }
                })) {
                    Text(active || editing ? "No Arrival Target" : "Leave Now").tag(0)
                    if !editing && !active { Text("Leave Later").tag(1) }
                    Text("Arrive By").tag(2)
                }.modifier(OmegaSchedulePicker())
                if leaveLater && !editing && !active {
                    scheduleDatePicker("Departure", selection: $departureDate)
                    Text("Schedule holds the starting point until departure. Tap Leave Now to start early.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if arriveBy {
                    scheduleDatePicker("Arrival", selection: $arrivalDate)
                    Text("Omega can shorten the drive by turning red lights green and adjusting speed. Scheduled stops stay in the plan.")
                        .font(.footnote).foregroundStyle(.secondary)
                    if session.playbackState == .paused && (editing || active) {
                        Text("Your route stays paused until you resume. Pauses or a lost connection can prevent an on-time arrival.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                if active && !arrivalDraftHasChanges, let adjustment = session.arrivalAdjustment {
                    if let warning = adjustment.warning {
                        Label(warning, systemImage: "exclamationmark.triangle")
                            .font(.footnote).fixedSize(horizontal: false, vertical: true)
                    } else if adjustment.skippedTrafficLightCount > 0 || adjustment.speedMultiplier > 1.01 {
                        let count = adjustment.skippedTrafficLightCount
                        Text(count > 0 ? "Pace adjusted · \(count) \(count == 1 ? "light" : "lights") made green" : "Pace adjusted")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                if active && arrivalDraftHasChanges {
                    if dynamicTypeSize.isAccessibilitySize {
                        VStack(spacing: 12) { arrivalActionButtons }
                    } else {
                        HStack(spacing: 12) { arrivalActionButtons }
                    }
                }
            }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
                .background(contentFill, in: RoundedRectangle(cornerRadius: 24))
            speedControl.id(SheetScrollTarget.speed.rawValue)
            VStack(alignment: .leading, spacing: 14) {
                Toggle("Traffic Lights", isOn: $mappedTrafficLights)
                    .font(.headline).tint(OmegaMapPalette.blue)
                if mappedTrafficLights {
                    routeOptionValue("Chance of red", value: "\(Int((redLightProbability * 100).rounded()))%")
                    Slider(value: $redLightProbability, in: 0...1, step: 0.01)
                        .accessibilityLabel("Red-light probability")
                        .accessibilityValue("\(Int((redLightProbability * 100).rounded())) percent")
                    Text("Each red adds 5–90 seconds to your ETA. You can skip the wait during playback.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Divider()
                Toggle("Online Road Details", isOn: $roadMetadataAllowed)
                    .tint(OmegaMapPalette.blue)
                Text(roadMetadataAllowed
                     ? "Omega sends coordinates for sections with limited coverage to Overpass. Arizona roads are included on this device."
                     : "Arizona speed limits and lights work offline. Online lookup sends coordinates for sections with limited coverage to Overpass.")
                    .font(.footnote).foregroundStyle(.secondary)
                metadataStatus
                Link("© OpenStreetMap contributors", destination: URL(string: "https://www.openstreetmap.org/copyright")!)
                    .font(.footnote).frame(minHeight: 44)
            }.padding(16).background(contentFill, in: RoundedRectangle(cornerRadius: 24))
                .id(SheetScrollTarget.roads.rawValue)
            if active {
                HStack {
                    Button { if let route = session.plannedRoute { nameRoute(route.stops) } } label: {
                        Label("Save Route", systemImage: "bookmark").frame(minHeight: 34)
                    }.omegaGlassButton()
                    Spacer()
                    Button { setup = true } label: {
                        Image(systemName: "gearshape.fill").frame(width: 44, height: 44)
                    }.foregroundStyle(.primary).omegaGlass(in: Circle(), interactive: true).accessibilityLabel("Settings")
                }
                restoreButton
            }
        }.padding(.top, 8)
            .animation(detailMotion, value: leaveLater)
            .animation(detailMotion, value: arriveBy)
            .animation(detailMotion, value: arrivalDraftHasChanges)
            .animation(detailMotion, value: roadMetadataAllowed)
            .animation(detailMotion, value: mappedTrafficLights)
    }
    @ViewBuilder private func scheduleDatePicker(_ title: String, selection: Binding<Date>) -> some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 10) {
                Text(title).font(.body).fixedSize(horizontal: false, vertical: true)
                DatePicker(title, selection: selection, in: Date.now..., displayedComponents: [.date, .hourAndMinute])
                    .datePickerStyle(.compact).labelsHidden()
                    .frame(maxWidth: .infinity, alignment: .leading)
            }.frame(maxWidth: .infinity, alignment: .leading)
        } else {
            DatePicker(title, selection: selection, in: Date.now..., displayedComponents: [.date, .hourAndMinute])
                .datePickerStyle(.compact)
        }
    }
    @ViewBuilder private func routeOptionValue(_ label: String, value: String) -> some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 6) {
                Text(label).fixedSize(horizontal: false, vertical: true)
                Text(value).monospacedDigit().foregroundStyle(.secondary)
            }.frame(maxWidth: .infinity, alignment: .leading)
        } else {
            HStack {
                Text(label)
                Spacer()
                Text(value).monospacedDigit().foregroundStyle(.secondary)
            }
        }
    }
    @ViewBuilder private var arrivalActionButtons: some View {
        Button("Cancel") { syncActiveTiming() }.frame(maxWidth: .infinity, minHeight: 44).buttonStyle(.bordered)
        Button("Apply Arrival Time") { session.updateArrivalDate(arriveBy ? arrivalDate : nil) }
            .frame(maxWidth: .infinity, minHeight: 44).buttonStyle(.borderedProminent)
    }
    private var arrivalDraftHasChanges: Bool {
        (arriveBy ? arrivalDate : nil) != session.plannedRoute?.arrivalDate
    }

    private var dwellSheet: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Stay", selection: $dwellMinutes) {
                        Text("No delay").tag(0.0)
                        ForEach(Array(Set([1, 2, 5, 10, 15, 20, 30, 45, 60, 90, 120, 180, 240, 480, Int(dwellMinutes)])).filter { $0 > 0 }.sorted(), id: \.self) { minutes in
                            Text(waitLabel(Double(minutes * 60))).tag(Double(minutes))
                        }
                    }.pickerStyle(.wheel)
                    Stepper(value: $dwellMinutes, in: 0...1440, step: 1) {
                        LabeledContent("Minutes", value: "\(Int(dwellMinutes))")
                    }
                } footer: { Text("The route stays at this place before continuing. Leave Now skips the remaining delay.") }
            }.navigationTitle("Stay Duration").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dwellStopID = nil } }
                    ToolbarItem(placement: .confirmationAction) { Button("Save") { saveDwell() } }
                }
        }
    }

    private func beginPinSearch(_ kind: OmegaPinKind, replacing id: UUID? = nil) {
        cancelStopSearch()
        pinTarget = kind; replacingPinID = id; selected = nil
        setDetent(.large); searchFocused = true
    }
    private func cancelPinSearch() {
        pinTarget = nil; replacingPinID = nil; cancelStopSearch()
    }
    private func beginRename(pin: OmegaPinnedPlace? = nil, bookmark: LocationBookmark? = nil) {
        renamingPin = pin; renamingBookmark = bookmark; editedName = pin?.name ?? bookmark?.name ?? ""
        afterLibraryDismissal { showsNameEditor = true }
    }
    private func clearNameEditor() {
        renamingPin = nil; renamingBookmark = nil; customPinPlace = nil; editedName = ""
        namingRoute = false; renamingRouteID = nil; routeToSave = []
    }
    private func saveNameEdit() {
        if namingRoute, library.saveRoute(stops: routeToSave, name: editedName, replacing: renamingRouteID) != nil {
            savedFeedback = "Route saved"
        }
        if let place = customPinPlace { library.savePin(kind: .custom, name: editedName, place: place) }
        if let pin = renamingPin { library.renamePin(pin.id, name: editedName) }
        if let bookmark = renamingBookmark { library.renameBookmark(bookmark.id, name: editedName) }
        clearNameEditor()
    }
    private func saveDwell() {
        guard let id = dwellStopID, let index = stops.firstIndex(where: { $0.id == id }) else { dwellStopID = nil; return }
        stops[index].dwellSeconds = dwellMinutes * 60
        if var route = preview { route.stops = stops; preview = route }
        dwellStopID = nil
    }

    private var inlineCoordinate: CLLocationCoordinate2D? {
        // Accept a single, explicit pair. Never mistake an address for coordinates.
        let parts = query.split(separator: ",", omittingEmptySubsequences: false)
        guard parts.count == 2,
              let lat = Double(parts[0].trimmingCharacters(in: .whitespaces)),
              let lon = Double(parts[1].trimmingCharacters(in: .whitespaces)) else { return nil }
        let point = CLLocationCoordinate2D(latitude: lat, longitude: lon)
        return CLLocationCoordinate2DIsValid(point) ? point : nil
    }

    private var searchField: some View {
        HStack {
            Image(systemName: "magnifyingglass").font(.title3.weight(.semibold)).foregroundStyle(.secondary)
            TextField(searchPrompt, text: $query)
                .font(.title3.weight(.semibold)).submitLabel(.search).autocorrectionDisabled().focused($searchFocused)
                .accessibilityLabel(searchPrompt)
                .onSubmit {
                    if let inlineCoordinate { choose(.init(title: "Dropped Pin", coordinate: inlineCoordinate)) }
                    else { Task { await placeSearch.submit() } }
                }
            if !query.isEmpty {
                Button { query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary).frame(minWidth: 44, minHeight: 44) }
                    .accessibilityLabel("Clear search")
                    .transition(.opacity)
            }
        }.frame(minHeight: 48).padding(.horizontal, 16).padding(.vertical, 2)
            .omegaGlass(in: Capsule(), interactive: true)
            .contentShape(Capsule())
            .simultaneousGesture(TapGesture().onEnded { searchEngaged = true; searchFocused = true; setDetent(.large) })
            .animation(fadeMotion, value: query.isEmpty)
    }
    private var searchResults: some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            if let inlineCoordinate {
                Button { choose(.init(title: "Dropped Pin", coordinate: inlineCoordinate)) } label: {
                    searchRow(title: "Dropped Pin", subtitle: query, symbol: "mappin.and.ellipse")
                }
            }
            ForEach(library.bookmarks.filter { $0.name.localizedCaseInsensitiveContains(query) }) { place in
                Button { choose(.init(title: place.name, coordinate: place.coordinate)) } label: {
                    searchRow(title: place.name, subtitle: "Saved Place", symbol: "bookmark.fill")
                }
                Divider().padding(.leading, 48)
            }
            ForEach(library.pins.filter { $0.name.localizedCaseInsensitiveContains(query) || $0.placeName.localizedCaseInsensitiveContains(query) }) { pin in
                Button { choose(.init(title: pin.name, coordinate: pin.coordinate)) } label: {
                    searchRow(title: pin.name, subtitle: pinSubtitle(pin), symbol: pin.kind.symbol)
                }
                Divider().padding(.leading, 48)
            }
            ForEach(identifiedSearchSuggestions) { entry in
                let suggestion = entry.suggestion
                Button {
                    Task {
                        if let item = await placeSearch.resolve(suggestion) {
                            choose(.init(title: item.name ?? suggestion.title, coordinate: item.placemark.coordinate), subtitle: suggestion.subtitle)
                        }
                    }
                } label: { searchRow(title: suggestion.title, subtitle: suggestion.subtitle, symbol: "magnifyingglass") }
                .disabled(placeSearch.isSearching)
                .transition(.opacity)
                Divider().padding(.leading, 48)
            }
            ForEach(identifiedSearchResults) { entry in
                let item = entry.item
                Button { choose(.init(title: item.name ?? "Place", coordinate: item.placemark.coordinate), subtitle: item.placemark.locality) } label: {
                    searchRow(title: item.name ?? "Place", subtitle: item.placemark.title ?? "", symbol: "mappin")
                }
                .transition(.opacity)
                Divider().padding(.leading, 48)
            }
            if placeSearch.isSearching {
                HStack(spacing: 10) { ProgressView(); Text("Finding places…").foregroundStyle(.secondary) }.padding(.vertical, 16)
            }
            if let message = placeSearch.error { Text(message).font(.callout).foregroundStyle(.secondary).padding(.vertical, 12) }
        }.buttonStyle(OmegaQuietButtonStyle())
            .animation(fadeMotion, value: identifiedSearchSuggestions.map(\.id))
            .animation(fadeMotion, value: identifiedSearchResults.map(\.id))
            .animation(fadeMotion, value: placeSearch.isSearching)
            .animation(fadeMotion, value: placeSearch.error)
    }

    private struct SearchSuggestionEntry: Identifiable {
        let id: String
        let suggestion: MKLocalSearchCompletion
    }
    private struct SearchResultEntry: Identifiable {
        let id: String
        let item: MKMapItem
    }
    // Offset identity made existing rows abruptly become different places as
    // completions arrived. Semantic keys preserve the rows that actually remain.
    private var identifiedSearchSuggestions: [SearchSuggestionEntry] {
        var occurrences: [String: Int] = [:]
        return placeSearch.suggestions.map { suggestion in
            let key = suggestion.title + "\u{1F}" + suggestion.subtitle
            let occurrence = occurrences[key, default: 0]
            occurrences[key] = occurrence + 1
            return SearchSuggestionEntry(id: key + "\u{1F}\(occurrence)", suggestion: suggestion)
        }
    }
    private var identifiedSearchResults: [SearchResultEntry] {
        var occurrences: [String: Int] = [:]
        return placeSearch.results.map { item in
            let coordinate = item.placemark.coordinate
            let key = "\(item.name ?? "")\u{1F}\(coordinate.latitude)\u{1F}\(coordinate.longitude)"
            let occurrence = occurrences[key, default: 0]
            occurrences[key] = occurrence + 1
            return SearchResultEntry(id: key + "\u{1F}\(occurrence)", item: item)
        }
    }

    private func searchRow(title: String, subtitle: String, symbol: String) -> some View {
        HStack(spacing: 14) {
            Image(systemName: symbol).font(.title3).foregroundStyle(.secondary).frame(width: 30)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.body.weight(.medium)).foregroundStyle(.primary)
                if !subtitle.isEmpty { Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
            }
            Spacer(minLength: 0)
        }.frame(minHeight: 48).padding(.vertical, 6).contentShape(Rectangle()).multilineTextAlignment(.leading)
    }
    private func cardHeader(_ title: String, subtitle: String? = nil, close: @escaping () -> Void) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Menu {
                Button { setup = true } label: { Label("Settings", systemImage: "gearshape") }
                Button { openLibrary(.places) } label: { Label("Saved Places & Import", systemImage: "bookmark") }
                    .disabled(session.plannedRoute != nil || !stops.isEmpty)
                if session.isActive || applyingRoute { restoreButton }
            } label: {
                Image(systemName: "ellipsis").font(.system(size: 20, weight: .semibold)).frame(width: 44, height: 44)
            }.foregroundStyle(.primary).omegaGlass(in: Circle(), interactive: true).accessibilityLabel("Location options")
            VStack(spacing: 3) {
                Text(title).font(.title2.bold()).multilineTextAlignment(.center).accessibilityAddTraits(.isHeader)
                    .contentTransition(.opacity)
                    .animation(fadeMotion, value: title)
                if let subtitle { Text(subtitle).font(.subheadline.weight(.medium)).foregroundStyle(.secondary).multilineTextAlignment(.center).lineLimit(2) }
            }.frame(maxWidth: .infinity)
            Button(action: close) {
                Image(systemName: "xmark").font(.system(size: 20, weight: .semibold)).frame(width: 44, height: 44)
            }.foregroundStyle(.primary).omegaGlass(in: Circle(), interactive: true)
                .accessibilityLabel("Close \(title)").disabled(applyingRoute)
        }
    }
    private var restoreButton: some View {
        Button { concludeRoute(restoring: true) } label: {
            Label("Restore Real Location", systemImage: "location.slash")
        }.frame(minHeight: 44)
    }
    private func placeCard(_ place: SimulationStop) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            cardHeader(place.title, subtitle: selectedSubtitle?.isEmpty == false ? selectedSubtitle : proximityCaption(place)) {
                selected = nil; selectedSubtitle = nil; savedFeedback = nil; setDetent(browseDetent)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { placeActions(place) }
                VStack(spacing: 10) { placeActions(place) }
            }
            HStack(spacing: 14) {
                OmegaPlaceGlyph(symbol: "mappin", color: .pink)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Coordinates").font(.caption).foregroundStyle(.secondary)
                    Text(String(format: "%.5f, %.5f", place.coordinate.latitude, place.coordinate.longitude))
                        .font(.subheadline).monospacedDigit().textSelection(.enabled)
                }
                Spacer()
                Menu {
                    if let saved = bookmark(for: place) {
                        Button(role: .destructive) { library.removeBookmark(saved.id); savedFeedback = "Removed from Saved Places" } label: {
                            Label("Remove from Saved Places", systemImage: "bookmark.slash")
                        }
                    } else {
                        Button { library.saveBookmark(place); savedFeedback = "Place saved" } label: { Label("Save Place", systemImage: "bookmark") }
                    }
                    ForEach(OmegaPinKind.allCases.filter { $0 != .custom }) { kind in
                        Button { library.savePin(kind: kind, place: place) } label: { Label("Pin as \(kind.title)", systemImage: kind.symbol) }
                    }
                    Button {
                        customPinPlace = place; editedName = place.title; showsNameEditor = true
                    } label: { Label("Add Custom Pin", systemImage: "mappin.and.ellipse") }
                } label: {
                    OmegaStatusSymbol(name: bookmark(for: place) != nil ? "bookmark.fill" : "bookmark")
                        .font(.title3).frame(width: 44, height: 44)
                }.accessibilityLabel("Save or pin place")
            }.padding(.horizontal, 14).padding(.vertical, 9).background(contentFill, in: RoundedRectangle(cornerRadius: 22))
            if holding { holdingControls.transition(panelTransition) }
        }
    }
    private func bookmark(for place: SimulationStop) -> LocationBookmark? {
        library.bookmarks.first { abs($0.latitude - place.coordinate.latitude) < 0.000001 && abs($0.longitude - place.coordinate.longitude) < 0.000001 }
    }
    private func proximityCaption(_ place: SimulationStop) -> String? {
        if session.coordinate != nil { return proximity(to: place.coordinate) }
        return place.title == "Dropped Pin" ? "Marked Location" : nil
    }

    @ViewBuilder private func placeActions(_ place: SimulationStop) -> some View {
        Button { directions(to: place) } label: {
            VStack(spacing: 4) { Image(systemName: "car.fill"); Text("Build Route").fontWeight(.semibold) }
                .frame(maxWidth: .infinity, minHeight: 56)
        }.omegaGlassButton(prominent: true).disabled(isSettingLocation)
        Button {
            guard !isSettingLocation else { return }
            isSettingLocation = true
            Task {
                defer { isSettingLocation = false }
                if await session.setStationary(place.coordinate) {
                    library.recordSpot(place)
                    savedFeedback = nil; followsSimulation = true; center(on: place.coordinate)
                }
            }
        } label: {
            VStack(spacing: 4) {
                if isSettingLocation { ProgressView().controlSize(.small) }
                else { Image(systemName: "location.fill") }
                Text(isSettingLocation ? "Setting…" : "Set Location").fontWeight(.semibold)
            }.foregroundStyle(Color.primary)
                .frame(maxWidth: .infinity, minHeight: 56)
        }.omegaGlassButton().disabled(session.isSendingLocation || isSettingLocation || concludingActionID != nil)
            .accessibilityLabel("Set Spoofed Location")
    }

    // MARK: - Route editor and departure controls

    private var routeEditor: some View {
        VStack(alignment: .leading, spacing: 14) {
            cardHeader(routeEditorTitle) {
                if searchTarget != nil {
                    cancelStopSearch()
                    if stops.isEmpty && !editing { cancelDraft(); setDetent(browseDetent) }
                    else { setDetent(previewDetent) }
                }
                else {
                    let wasEditing = editing
                    cancelDraft(); setDetent(session.plannedRoute == nil ? browseDetent : compactDetent)
                    if wasEditing {
                        followsSimulation = followedBeforeEditing
                        if followsSimulation, let point = session.coordinate { center(on: point) }
                        else if let cameraBeforeEditing { moveCamera(to: cameraBeforeEditing) }
                    }
                    if wasEditing, let activeRoute = session.plannedRoute { loadRoadMetadata(for: activeRoute) }
                }
            }
            if editing {
                HStack(spacing: 8) {
                    Image(systemName: session.playbackState == .arrived ? "checkmark.circle.fill" : session.playbackState == .playing ? "play.circle.fill" : "pause.circle.fill")
                    Text(session.playbackState == .arrived ? "Your route has finished." : session.playbackState == .playing ? "Your route keeps moving while you edit." : "Your route is paused.")
                        .font(.footnote)
                    Spacer(minLength: 0)
                    if session.playbackState != .arrived {
                        Button(session.playbackState == .playing ? "Pause" : "Resume") {
                            if session.playbackState == .playing { session.pausePlayback() } else { session.resumePlayback() }
                        }.font(.footnote.weight(.semibold)).frame(minHeight: 44)
                            .disabled(applyingRoute)
                    }
                }.foregroundStyle(.secondary)
            }
            if searchTarget != nil {
                searchField.disabled(applyingRoute)
                if query.isEmpty { quickPlaces }
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { scheduleShortcut; Spacer(minLength: 0); routeSpeedButton }
                    VStack(alignment: .leading, spacing: 4) { scheduleShortcut; routeSpeedButton }
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(OmegaMapPalette.accent)
                VStack(spacing: 0) {
                    if needsStart {
                        Button { beginStopSearch(.startingLocation) } label: {
                            Label("Choose Starting Location", systemImage: "location.circle.fill")
                                .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                        }
                        Divider().padding(.leading, 32)
                    }
                    ForEach(Array(stops.enumerated()), id: \.element.id) { index, stop in
                        stopRow(stop, at: index)
                            .transition(rowTransition)
                        Divider().padding(.leading, 32)
                    }
                    Button { beginStopSearch(.addStop) } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "plus.circle.fill").font(.title2)
                            Text(stops.count == 1 && !needsStart ? "Add Destination" : "Add Stop").fontWeight(.semibold)
                            Spacer()
                        }.frame(minHeight: 48)
                    }
                }.padding(.horizontal, 14).padding(.vertical, 3)
                    .background(contentFill, in: RoundedRectangle(cornerRadius: 24))
                    .disabled(applyingRoute)
                    .animation(detailMotion, value: stops.map(\.id))
                if let removedStop {
                    HStack {
                        Text("Removed \(removedStop.stop.title)").font(.footnote).foregroundStyle(.secondary).lineLimit(2)
                        Spacer()
                        Button("Undo") { undoRemoveStop() }.font(.footnote.weight(.semibold)).frame(minHeight: 44)
                    }.transition(.opacity)
                }
                if let preview {
                    compactMetadataStatus(for: preview).transition(.opacity)
                } else if loading {
                    HStack { ProgressView(); Text("Finding route…") }.frame(maxWidth: .infinity, minHeight: 64)
                        .transition(.opacity)
                } else if needsStart {
                    Text("Choose a starting location to see your route.").font(.callout).foregroundStyle(.secondary)
                } else if stops.count < 2 {
                    Text("Add a destination to see your route.").font(.callout).foregroundStyle(.secondary)
                } else if error != nil {
                    if let error { Label(error, systemImage: "exclamationmark.triangle").font(.callout) }
                    Button("Try Again") { calculate() }.omegaGlassButton().controlSize(.large)
                }
                routeOptions(active: false).disabled(applyingRoute)
            }
        }
        .animation(detailMotion, value: searchTarget)
        .animation(detailMotion, value: removedStop?.stop.id)
        .animation(fadeMotion, value: preview != nil)
        .animation(fadeMotion, value: loading)
    }
    private var scheduleShortcut: some View {
        Button { openTiming(forActiveRoute: false) } label: {
            HStack(spacing: 6) {
                Image(systemName: "clock")
                Text(editing && !arriveBy ? "Arrival Time" : timingLabel)
                Image(systemName: "chevron.down").font(.caption.bold())
            }.frame(minHeight: 44).fixedSize(horizontal: true, vertical: false)
        }.accessibilityHint("Opens scheduling options")
    }
    private var routeSpeedButton: some View {
        Button { toggleSpeed() } label: {
            HStack(spacing: 6) {
                Image(systemName: "speedometer")
                Text(session.useRoadSpeeds ? "Auto Speed" : speedLabel)
                Image(systemName: "chevron.down").font(.caption.bold())
            }.frame(minHeight: 44).fixedSize(horizontal: true, vertical: false)
        }.accessibilityLabel(session.useRoadSpeeds ? "Automatic speed" : "Simulation speed, \(speedLabel)")
    }

    private var showsDraftActionBar: Bool {
        preview != nil && !tripIsVisible && searchTarget == nil && (!stops.isEmpty || editing)
    }

    @ViewBuilder private var draftActionBar: some View {
        if let preview, showsDraftActionBar {
            VStack(spacing: 8) {
                if editing {
                    Text("Applies from your current simulated position.")
                        .font(.footnote).foregroundStyle(.secondary)
                } else if arriveBy && !previewTiming(preview).feasible {
                    Label("Choose a later arrival or shorten your stays.", systemImage: "exclamationmark.triangle")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                TimelineView(.periodic(from: .now, by: 15)) { context in
                    let plan = previewTiming(preview, at: context.date)
                    let layout = dynamicTypeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 12)) : AnyLayout(HStackLayout(spacing: 8))
                    layout {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("\(durationMinutes(plan.duration)) min")
                                .font(.title2.bold()).monospacedDigit()
                                .contentTransition(reduceMotion ? .opacity : .numericText())
                                .animation(detailMotion, value: durationMinutes(plan.duration))
                            Text("\(previewArrival(duration: plan.duration, at: context.date)) ETA · \(distanceLabel(preview.distance))")
                                .font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                        HStack(spacing: 8) {
                            Button { nameRoute(stops) } label: {
                                Image(systemName: "bookmark").font(.system(size: 21, weight: .medium)).frame(width: 44, height: 44)
                            }.foregroundStyle(.primary).omegaGlass(in: Circle(), interactive: true)
                                .accessibilityLabel("Save this route")
                            Button { applyPreview(preview) } label: {
                                HStack(spacing: 5) {
                                    if applyingRoute { ProgressView().tint(.white) }
                                    Text(applyingRoute ? "Starting…" : editing ? "Apply" : leaveLater ? "Schedule" : "Go")
                                        .font(.title3.bold()).fixedSize(horizontal: true, vertical: false)
                                }.frame(minWidth: 46, minHeight: 46)
                            }.buttonBorderShape(.roundedRectangle(radius: 20))
                                .omegaGlassButton(prominent: true).tint(editing ? OmegaMapPalette.blue : OmegaMapPalette.start)
                                .disabled(applyingRoute || concludingActionID != nil || (!editing && arriveBy && !plan.feasible))
                                .accessibilityLabel(editing ? "Apply route changes and keep playback state" : leaveLater ? "Start scheduled route" : "Go, start simulation")
                        }
                    }
                }
            }.dynamicTypeSize(...DynamicTypeSize.accessibility2)
                .padding(.horizontal, 17).padding(.vertical, 10)
                .omegaGlass(in: RoundedRectangle(cornerRadius: 30))
                .padding(.horizontal, 10).padding(.bottom, 5)
                .background {
                    Rectangle().fill(.regularMaterial)
                        .mask(LinearGradient(colors: [.clear, .black, .black], startPoint: .top, endPoint: .bottom))
                        .padding(.top, -20).ignoresSafeArea(edges: .bottom)
                }
        }
    }

    private func applyPreview(_ preview: PlannedRoute) {
        guard !applyingRoute, concludingActionID == nil else { return }
        guard editing || !arriveBy || previewTiming(preview).feasible else {
            error = "Choose a later arrival time or shorten your stays before starting."
            return
        }
        applyingRoute = true; searchFocused = false
        let wasEditing = editing
        let originalID = editingRouteID
        Task {
            var scheduledRoute = preview
            scheduledRoute.departureDate = !wasEditing && leaveLater ? max(Date.now, departureDate) : nil
            scheduledRoute.arrivalDate = arriveBy ? arrivalDate : nil
            let didStart: Bool
            if wasEditing, let originalID {
                didStart = await session.applyEditedRoute(scheduledRoute, replacingRouteID: originalID)
            } else { didStart = await session.play(scheduledRoute) }
            applyingRoute = false
            if didStart {
                library.recordRoute(session.plannedRoute?.stops ?? scheduledRoute.stops)
                if !wasEditing, let enriched = self.preview, enriched.id == scheduledRoute.id { _ = session.applyRoadMetadata(enriched) }
                cancelDraft(); followsSimulation = true
                // Start facing the first road instead of spinning from north on
                // the first tick. The dot then follows actual accepted movement.
                if let point = session.coordinate,
                   let next = session.remainingRouteCoordinates.first(where: {
                       MKMapPoint($0).distance(to: MKMapPoint(point)) > 4
                   }) {
                    updateHeading(from: point, to: next)
                }
                // A matching preview request continues after Go. Imported or
                // rebased routes also get a request if none exists yet.
                if let currentRoute = session.plannedRoute { loadRoadMetadata(for: currentRoute) }
                if let point = session.coordinate {
                    if reduceMotion { center(on: point) }
                    else {
                        focusFlight = MapCamera(centerCoordinate: point, distance: 1100, heading: simulatedHeading, pitch: 48)
                        isFocusing = true
                        focusGeneration &+= 1
                    }
                }
                setDetent(compactDetent)
            }
        }
    }

    private func stopRow(_ stop: SimulationStop, at index: Int) -> some View {
        let isStart = !needsStart && index == 0
        let firstMovableIndex = needsStart ? 0 : 1
        return Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .top, spacing: 12) {
                        stopSymbol(isStart: isStart, index: index).padding(.top, 7)
                        stopTitle(stop, isStart: isStart, index: index)
                    }
                    if !isStart {
                        HStack(spacing: 16) {
                            stopControls(stop, index: index, firstMovableIndex: firstMovableIndex)
                            Spacer(minLength: 0)
                        }.padding(.leading, 42)
                    }
                }.padding(.vertical, 12)
            } else {
                HStack(spacing: 8) {
                    stopSymbol(isStart: isStart, index: index)
                    stopTitle(stop, isStart: isStart, index: index)
                    if !isStart { stopControls(stop, index: index, firstMovableIndex: firstMovableIndex) }
                }
            }
        }
        .modifier(OmegaDraggableStop(id: stop.id, enabled: !isStart))
        .dropDestination(for: String.self) { items, _ in
            guard !applyingRoute, index >= firstMovableIndex, let value = items.first,
                  let source = stops.firstIndex(where: { $0.id.uuidString == value }), source >= firstMovableIndex,
                  source != index else { return false }
            let moved = stops.remove(at: source)
            stops.insert(moved, at: min(index, stops.count))
            removedStop = nil; invalidatePreview(preservingSheet: true)
            return true
        }
    }
    private func stopSymbol(isStart: Bool, index: Int) -> some View {
        VStack(spacing: 3) {
            Image(systemName: isStart ? "location.circle.fill" : index == stops.count - 1 ? "mappin.circle.fill" : "circle.fill")
                .font(.system(size: isStart || index == stops.count - 1 ? 24 : 12))
                .foregroundStyle(isStart ? OmegaMapPalette.blue : Color.secondary)
            if index < stops.count - 1 { Rectangle().fill(.tertiary).frame(width: 2, height: 16) }
        }.frame(width: 30).accessibilityHidden(true)
    }
    private func stopTitle(_ stop: SimulationStop, isStart: Bool, index: Int) -> some View {
        Button { beginStopSearch(.replace(stop.id)) } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text(stop.title).font(.body.weight(.medium))
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                    .fixedSize(horizontal: false, vertical: true)
                if isStart {
                    Text(editing ? "Current simulated location" : "Starting location").font(.footnote).foregroundStyle(.secondary)
                } else if index < stops.count - 1 {
                    Text(stop.dwellSeconds > 0 ? "Stay \(waitLabel(stop.dwellSeconds))" : "No stop delay")
                        .font(.footnote).foregroundStyle(.secondary)
                } else { Text("Destination").font(.footnote).foregroundStyle(.secondary) }
            }.frame(maxWidth: .infinity, minHeight: 60, alignment: .leading)
                .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
        }.foregroundStyle(.primary).disabled(editing && isStart)
            .accessibilityLabel(isStart ? "Starting location: \(stop.title)" : "Replace stop: \(stop.title)")
    }
    @ViewBuilder private func stopControls(_ stop: SimulationStop, index: Int, firstMovableIndex: Int) -> some View {
        Menu {
            if index < stops.count - 1 {
                Button { dwellStopID = stop.id; dwellMinutes = stop.dwellSeconds / 60 } label: { Label("Stay Duration", systemImage: "clock") }
            }
            Button { beginStopSearch(.replace(stop.id)) } label: { Label("Replace Stop", systemImage: "magnifyingglass") }
            if index > firstMovableIndex {
                Button { moveStop(stop.id, by: -1) } label: { Label("Move Up", systemImage: "arrow.up") }
            }
            if index < stops.count - 1 {
                Button { moveStop(stop.id, by: 1) } label: { Label("Move Down", systemImage: "arrow.down") }
            }
        } label: {
            Image(systemName: "ellipsis.circle").font(.system(size: 21, weight: .medium))
                .foregroundStyle(.secondary).frame(width: 44, height: 44)
        }.accessibilityLabel("Reorder and options for \(stop.title)")
        Button(role: .destructive) { removeStop(stop.id) } label: {
            Image(systemName: "minus.circle.fill").font(.system(size: 20)).frame(width: 44, height: 44)
        }.buttonStyle(OmegaQuietButtonStyle()).foregroundStyle(.red).accessibilityLabel("Remove \(stop.title)")
    }

    private func removeStop(_ id: UUID) {
        guard !applyingRoute, let index = stops.firstIndex(where: { $0.id == id }), needsStart || index > 0 else { return }
        if searchTarget == .replace(id) { cancelStopSearch() }
        removedStop = (stops.remove(at: index), index)
        invalidatePreview(preservingSheet: true)
    }
    private func undoRemoveStop() {
        guard let removedStop, !applyingRoute else { return }
        stops.insert(removedStop.stop, at: min(removedStop.index, stops.count))
        self.removedStop = nil; invalidatePreview(preservingSheet: true)
    }
    private func moveStop(_ id: UUID, by offset: Int) {
        guard !applyingRoute, let index = stops.firstIndex(where: { $0.id == id }) else { return }
        let destination = index + offset
        guard destination >= (needsStart ? 0 : 1), stops.indices.contains(destination) else { return }
        stops.swapAt(index, destination); removedStop = nil; invalidatePreview(preservingSheet: true)
    }

    private func toggleSpeed() { setDetent(.large); requestSheetScroll(.speed) }
    private var speedControl: some View {
        VStack(spacing: 10) {
            Text("Speed").font(.headline).frame(maxWidth: .infinity, alignment: .leading)
            Picker("Speed mode", selection: $session.useRoadSpeeds) {
                Text("Automatic").tag(true)
                Text("Constant").tag(false)
            }.modifier(OmegaSchedulePicker())
            routeOptionValue(session.useRoadSpeeds ? "Fallback speed" : "Simulation speed", value: "\(Int(speed.wrappedValue.rounded())) \(units.speedSymbol)")
                .font(.subheadline.weight(.semibold))
            Slider(value: speed, in: speedRange, step: 1).accessibilityLabel("Simulation speed in \(units.speedSymbol)")
            HStack { Text("1 \(units.speedSymbol)"); Spacer(); Text("\(Int(speedRange.upperBound)) \(units.speedSymbol)") }
                .font(.caption).foregroundStyle(.secondary)
            if session.useRoadSpeeds {
                Text("Uses mapped speed limits first, then estimates. The fallback applies when neither is available.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }.padding(16)
            .background(contentFill, in: RoundedRectangle(cornerRadius: 24))
            .animation(detailMotion, value: session.useRoadSpeeds)
    }
    private var playbackBanner: some View {
        HStack(spacing: 12) {
            OmegaStatusSymbol(name: playbackSymbol)
                .font(.system(size: 34, weight: .medium))
                .foregroundStyle(session.currentWait?.kind == .trafficLight ? .red : OmegaMapPalette.blue)
                .frame(width: 44, height: 44).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(playbackTitle).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                    .contentTransition(.opacity)
                Text(playbackDestination)
                    .font(.title3.bold()).lineLimit(2)
                    .contentTransition(.opacity)
                    .animation(fadeMotion, value: session.remainingStops.first?.id)
                if let next = session.nextRedLightDistance, next > 0, next < 320,
                   session.currentWait == nil && session.playbackState == .playing {
                    Label("Red light in \(distanceLabel(next))", systemImage: "light.beacon.max")
                        .font(.footnote.weight(.semibold)).monospacedDigit().foregroundStyle(.secondary)
                        .transition(rowTransition)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            if session.playbackState != .arrived {
                Button { toggleSpeed() } label: {
                    VStack(spacing: 0) {
                        Text(currentSpeedLabel).monospacedDigit().font(.title2.bold())
                            .contentTransition(reduceMotion ? .opacity : .numericText())
                            .animation(detailMotion, value: currentSpeedLabel)
                        Text(units.speedSymbol).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                    }.padding(.horizontal, 6).padding(.vertical, 5)
                        .frame(minWidth: 56, minHeight: 56)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 19))
                }.buttonStyle(OmegaQuietButtonStyle())
                    .accessibilityLabel("Current speed, \(currentSpeedLabel) \(units.speedSymbol)")
                    .accessibilityHint("Opens speed options")
            }
        }.padding(16).frame(minHeight: 86)
            .omegaGlass(in: RoundedRectangle(cornerRadius: 32))
            .animation(detailMotion, value: playbackTitle)
            .animation(detailMotion, value: (session.nextRedLightDistance ?? 500) < 320)
    }

    // MARK: - Trip and arrival

    private var playbackSymbol: String {
        if session.playbackState == .paused { return "pause.circle.fill" }
        if session.currentWait?.kind == .trafficLight { return "light.beacon.max.fill" }
        if session.currentWait != nil { return "clock.fill" }
        if session.playbackState == .arrived { return "checkmark.circle.fill" }
        return "location.north.circle.fill"
    }

    private var tripCard: some View {
        VStack(spacing: 12) {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(spacing: 2) {
                    let arrival = session.playbackState == .paused ? "—" : arrivalTime(duration: session.remainingDuration, at: session.arrivedAt ?? .now)
                    tripMetric(arrival, label: session.playbackState == .arrived ? "arrived" : "arrival")
                    Text("\(durationMinutes(session.remainingDuration)) min · \(distanceLabel(session.remainingDistance))")
                        .font(.headline).monospacedDigit()
                        .contentTransition(reduceMotion ? .opacity : .numericText())
                        .animation(fadeMotion, value: durationMinutes(session.remainingDuration))
                }.dynamicTypeSize(...DynamicTypeSize.accessibility2)
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 8) { tripMetrics }
                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 14) { tripMetrics }
                }
            }
            if let wait = session.currentWait {
                HStack {
                    Label(waitLabel(wait.remainingSeconds), systemImage: "clock").font(.subheadline.weight(.semibold)).monospacedDigit()
                        .contentTransition(reduceMotion ? .opacity : .numericText(countsDown: true))
                        .animation(fadeMotion, value: Int(ceil(wait.remainingSeconds)))
                    Spacer()
                    Button(waitButtonTitle) { session.skipCurrentWait() }
                        .font(.subheadline.weight(.semibold)).frame(minHeight: 44)
                        .disabled(!session.canSkipWait || concludingActionID != nil)
                }.dynamicTypeSize(...DynamicTypeSize.accessibility1)
                    .padding(.horizontal, 12).background(contentFill, in: RoundedRectangle(cornerRadius: 18))
                    .transition(.opacity)
            }
            if dynamicTypeSize.isAccessibilitySize && session.playbackState == .arrived {
                VStack(spacing: 12) { tripActions }.dynamicTypeSize(...DynamicTypeSize.accessibility1)
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { tripActions }
                    VStack(spacing: 8) { tripActions }
                }.dynamicTypeSize(...DynamicTypeSize.accessibility1)
            }
            if session.playbackState != .arrived {
                liveRoadStatus.dynamicTypeSize(...DynamicTypeSize.accessibility1)
                routeOptions(active: true)
            } else {
                Text("Your simulated location stays here until you restore it.")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .animation(detailMotion, value: session.currentWait != nil)
        .animation(detailMotion, value: session.plannedRoute?.arrivalDate != nil)
        .animation(fadeMotion, value: session.playbackState)
    }
    @ViewBuilder private var tripMetrics: some View {
        let label = session.playbackState == .arrived ? "arrived" : "arrival"
        tripMetric(session.playbackState == .paused ? "—" : arrivalTime(duration: session.remainingDuration, at: session.arrivedAt ?? .now), label: label)
        tripMetric("\(durationMinutes(session.remainingDuration))", label: "min")
        tripMetric(units.distance(session.remainingDistance).value, label: units.distance(session.remainingDistance).unit)
    }
    private var liveRoadStatus: some View {
        Button { openTiming(forActiveRoute: true) } label: {
            HStack(spacing: 8) {
                if !dynamicTypeSize.isAccessibilitySize { Image(systemName: "road.lanes").font(.headline) }
                Text(liveSpeedSource).font(.subheadline.weight(.medium)).monospacedDigit()
                    .contentTransition(.opacity).animation(fadeMotion, value: liveSpeedSource)
                Spacer(minLength: 0)
                if session.arrivalAdjustment?.warning != nil {
                    Label("Check ETA", systemImage: "exclamationmark.triangle.fill").font(.subheadline.weight(.semibold))
                } else {
                    if let target = session.plannedRoute?.arrivalDate {
                        ViewThatFits(in: .horizontal) {
                            Text("By \(target.formatted(date: .omitted, time: .shortened))").fixedSize()
                            Image(systemName: "clock.badge.checkmark")
                        }.font(.subheadline.weight(.semibold))
                            .accessibilityLabel("Options, arrive by \(target.formatted(date: .omitted, time: .shortened))")
                    } else {
                        if !dynamicTypeSize.isAccessibilitySize {
                            Text("Options").font(.subheadline.weight(.semibold))
                        }
                    }
                }
                Image(systemName: "chevron.up").font(.caption.bold())
            }.frame(minHeight: 44).contentShape(Rectangle())
        }.buttonStyle(OmegaQuietButtonStyle()).foregroundStyle(.primary)
            .accessibilityHint("Shows arrival time, speed, traffic lights and road details")
    }

    private var liveSpeedSource: String {
        if !session.useRoadSpeeds { return "Constant · \(speedLabel)" }
        if let segment = session.currentRoadSegment {
            let limit = Int((segment.metersPerSecond * units.speedMultiplier).rounded())
            return "\(segment.isEstimated ? "Estimate" : "Limit") · \(limit) \(units.speedSymbol)"
        }
        return "Fallback · \(Int(speed.wrappedValue.rounded())) \(units.speedSymbol)"
    }

    @ViewBuilder private var tripActions: some View {
        if session.playbackState == .arrived {
            Button { concludeRoute(restoring: true) } label: {
                Text("Restore Real Location").font(.headline).frame(maxWidth: .infinity, minHeight: 40)
            }.omegaGlassButton(prominent: true).disabled(concludingActionID != nil)
            Button { concludeRoute(restoring: false) } label: {
                Text("Keep Location").font(.headline).frame(maxWidth: .infinity, minHeight: 40)
            }.omegaGlassButton().foregroundStyle(.primary).disabled(concludingActionID != nil)
        } else {
            Button {
                if session.playbackState == .playing { session.pausePlayback() } else { session.resumePlayback() }
            } label: {
                HStack(spacing: 6) {
                    if !dynamicTypeSize.isAccessibilitySize {
                        OmegaStatusSymbol(name: session.playbackState == .playing ? "pause.fill" : "play.fill")
                    }
                    Text(session.playbackState == .playing ? "Pause" : "Resume")
                        .contentTransition(.opacity)
                }.font(.subheadline.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 40)
                    .animation(fadeMotion, value: session.playbackState)
            }.omegaGlassButton(prominent: true).disabled(concludingActionID != nil)
            Button { editRoute() } label: {
                Group {
                    if dynamicTypeSize.isAccessibilitySize { Text("Edit") }
                    else { Label("Edit", systemImage: "pencil") }
                }.font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 40)
            }.omegaGlassButton().foregroundStyle(.primary).disabled(concludingActionID != nil)
                .accessibilityLabel("Edit Route")
            Button { showEndActions = true } label: {
                Text("End").font(.subheadline.bold()).frame(minWidth: 40, minHeight: 40)
            }.omegaGlassButton(prominent: true).tint(.red).disabled(concludingActionID != nil)
                .accessibilityLabel("End Route")
                .confirmationDialog("End Route", isPresented: $showEndActions, titleVisibility: .visible) {
                    Button("Restore Real Location") { concludeRoute(restoring: true) }
                    Button("End & Hold Location") { concludeRoute(restoring: false) }
                    Button("Cancel", role: .cancel) {}
                } message: { Text("Restore your real location or stay at the current simulated point.") }
        }
    }
    private func openTiming(forActiveRoute: Bool) {
        if forActiveRoute && !arrivalDraftHasChanges { syncActiveTiming() }
        setDetent(.large); requestSheetScroll(.options)
    }
    private func requestSheetScroll(_ target: SheetScrollTarget) {
        sheetScrollTarget = target
        sheetScrollRequest += 1
    }
    private func cancelSheetScroll() {
        sheetScrollTask?.cancel()
        sheetScrollTask = nil
    }
    private func syncActiveTiming() {
        arriveBy = session.plannedRoute?.arrivalDate != nil
        arrivalDate = session.plannedRoute?.arrivalDate ?? .now.addingTimeInterval(max(60, session.remainingDuration))
        leaveLater = false
    }
    private func concludeRoute(restoring: Bool) {
        guard concludingActionID == nil, !isSettingLocation, !applyingRoute else { return }
        let id = UUID(); concludingActionID = id
        if !restoring { cancelDraft() }
        Task {
            if restoring { await session.restoreRealLocation() }
            else { await session.endPlayback() }
            guard concludingActionID == id else { return }
            concludingActionID = nil
            if !session.isActive {
                cancelDraft(); followsSimulation = false
                if restoring { moveCamera(to: .userLocation(fallback: .automatic)) }
            }
            setDetent(restingDetent)
        }
    }
    private func editRoute() {
        guard concludingActionID == nil, let point = session.coordinate, let activeRoute = session.plannedRoute else { return }
        cameraBeforeEditing = camera; followedBeforeEditing = followsSimulation
        followsSimulation = false; editingRouteID = activeRoute.id
        stops = [SimulationStop(title: "Simulated Location", coordinate: point)] + session.remainingStops
        arriveBy = activeRoute.arrivalDate != nil
        arrivalDate = activeRoute.arrivalDate ?? .now.addingTimeInterval(max(60, session.remainingDuration))
        editing = true; preview = nil; needsStart = false; setDetent(.large)
        removedStop = nil; cancelStopSearch(); invalidatePreview()
        requestSheetScroll(.top)
    }
    private func tripMetric(_ value: String, label: String, accessibility: String? = nil) -> some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 12))
            : AnyLayout(VStackLayout(spacing: 2))
        return layout {
            Text(value).font(.title.bold()).monospacedDigit()
                .fixedSize(horizontal: !dynamicTypeSize.isAccessibilitySize, vertical: true)
                .contentTransition(reduceMotion ? .opacity : .numericText())
                .animation(fadeMotion, value: value)
            Text(label).font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
        }.dynamicTypeSize(...DynamicTypeSize.accessibility2)
            .frame(maxWidth: .infinity).accessibilityElement(children: .combine)
            .accessibilityLabel(accessibility ?? "\(value) \(label)")
    }
    private var playbackDestination: String {
        if let wait = session.currentWait {
            switch wait.kind {
            case .stop(let title): return title
            case .departure: return "Route starts in \(waitLabel(wait.remainingSeconds))"
            case .trafficLight: return "Continue in \(waitLabel(wait.remainingSeconds))"
            }
        }
        return session.remainingStops.first?.title ?? session.plannedRoute?.stops.last?.title ?? "Route"
    }
    private var waitButtonTitle: String {
        if case .trafficLight = session.currentWait?.kind { return "Skip Light" }
        return "Leave Now"
    }
    private func durationMinutes(_ duration: Double) -> Int { Int(ceil(max(0, duration) / 60)) }
    private func distanceLabel(_ distance: Double) -> String { units.distanceLabel(distance) }
    private func arrivalTime(duration: Double, at now: Date = .now) -> String {
        now.addingTimeInterval(max(0, duration)).formatted(date: .omitted, time: .shortened)
    }
    private func previewDuration(_ route: PlannedRoute) -> TimeInterval { previewTiming(route).duration }
    private func previewTiming(_ route: PlannedRoute, at now: Date = .now) -> (duration: TimeInterval, feasible: Bool, skipped: Set<UUID>) {
        let retained = editing ? session.currentWait : nil
        let retainedWait = retained?.remainingSeconds ?? 0
        guard arriveBy else {
            return (route.duration(atSpeed: session.speedMetersPerSecond, useRoadSpeeds: session.useRoadSpeeds) + retainedWait, true, [])
        }
        let profile = RouteSpeedProfile(segments: session.useRoadSpeeds ? route.speedSegments : [], length: route.distance)
        let travel: (Double) -> TimeInterval = { multiplier in
            profile.duration(from: 0, to: route.distance, fallbackSpeed: session.speedMetersPerSecond,
                             multiplier: multiplier, maximumSpeed: ArrivalAdjustment.maximumSpeedMetersPerSecond)
        }
        let events = route.timingEvents
        let lightEvents = events.filter { $0.trafficLightID != nil }
        var lights = lightEvents.map(\.seconds)
        let retainedRed = retained?.kind == .trafficLight
        if retainedRed { lights.append(retainedWait) }
        let fixedWait = events.filter { $0.trafficLightID == nil }.reduce(retainedRed ? 0 : retainedWait) { $0 + $1.seconds }
        // Initial estimate reserves a playback tick and a modest bridge response.
        // The engine replaces this estimate with measured latency when starting.
        let initialReserve: TimeInterval = !editing && route.distance > 0 ? 1.5 : 0
        let plan = ArrivalTimingPlan(availableSeconds: arrivalDate.timeIntervalSince(now) - initialReserve, fixedWaitSeconds: fixedWait,
                                    redLightSeconds: lights, travelDuration: travel)
        let lightWait = lights.enumerated().filter { !plan.skippedLightIndices.contains($0.offset) }.reduce(0) { $0 + $1.element }
        let skipped = Set(plan.skippedLightIndices.compactMap { index in
            lightEvents.indices.contains(index) ? lightEvents[index].trafficLightID : nil
        })
        return (travel(plan.speedMultiplier) + fixedWait + lightWait + initialReserve, plan.isFeasible, skipped)
    }
    private func previewArrival(duration: TimeInterval, at now: Date) -> String {
        // The schedule shortcut displays the target. The ETA here is the
        // predicted arrival, which can be much earlier than a loose deadline.
        let departure = !editing && leaveLater ? max(now, departureDate) : now
        let expected = departure.addingTimeInterval(max(0, duration))
        return expected.formatted(date: Calendar.current.isDate(expected, inSameDayAs: now) ? .omitted : .abbreviated, time: .shortened)
    }
    private func waitLabel(_ seconds: Double) -> String {
        let total = max(0, Int(ceil(seconds)))
        if total < 60 { return "\(total) sec" }
        if total < 3600 { return "\(total / 60) min" + (total % 60 > 0 ? " \(total % 60) sec" : "") }
        return "\(total / 3600) hr" + ((total % 3600) / 60 > 0 ? " \((total % 3600) / 60) min" : "")
    }
    private func choose(_ stop: SimulationStop, subtitle: String? = nil) {
        guard !applyingRoute, !isSettingLocation else { return }
        if let pinTarget {
            library.savePin(kind: pinTarget, name: library.pins.first(where: { $0.id == replacingPinID })?.name, place: stop, replacing: replacingPinID)
            cancelPinSearch(); selected = stop; selectedSubtitle = subtitle; setDetent(placeDetent)
        } else if !stops.isEmpty || editing || needsStart {
            guard let searchTarget else { return }
            switch searchTarget {
            case .startingLocation:
                stops.insert(stop, at: 0); needsStart = false
            case .replace(let id):
                guard let index = stops.firstIndex(where: { $0.id == id }) else { return }
                stops[index].title = stop.title
                stops[index].coordinate = stop.coordinate
            case .addStop:
                stops.append(stop)
            }
            cancelStopSearch()
            invalidatePreview(preservingSheet: true)
        } else {
            cancelStopSearch()
            selected = stop; selectedSubtitle = subtitle; setDetent(placeDetent)
        }
        if selected == nil && (needsStart || !stops.isEmpty) {
            if !needsStart && stops.count == 1 && searchTarget == nil {
                beginStopSearch(.addStop)
            } else { setDetent(previewDetent) }
        }
        savedFeedback = nil; followsSimulation = false
        moveCamera(to: .region(MKCoordinateRegion(center: stop.coordinate, latitudinalMeters: 2500, longitudinalMeters: 2500)))
    }
    private func directions(to stop: SimulationStop) {
        selected = nil; preview = nil; followsSimulation = false
        if let point = session.coordinate {
            stops = [SimulationStop(title: "Simulated Location", coordinate: point), stop]
            needsStart = false; cancelStopSearch()
        } else {
            // A start is explicit: never assume a map camera center is the device location.
            stops = [stop]; needsStart = true; beginStopSearch(.startingLocation)
        }
        setDetent(.large)
        invalidatePreview()
    }
    private func beginStopSearch(_ target: RouteSearchTarget) {
        currentLocation.cancel(); mapPick = false; placeSearch.cancel()
        query = ""; searchTarget = target
        setDetent(.large); searchFocused = true
    }
    private func cancelStopSearch() {
        placeSearch.cancel()
        currentLocation.cancel(); mapPick = false
        query = ""; searchTarget = nil; searchFocused = false; searchEngaged = false
        // Releasing FocusState during an interactive detent change can leave
        // the native text field as first responder after the control morphs.
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }
    private func cancelDraft() {
        routeTask?.cancel(); planner.cancel(); requestID = UUID(); loading = false
        editing = false; editingRouteID = nil; stops = []; preview = nil; needsStart = false; error = nil
        hasPresentedRoutePreview = false
        leaveLater = false; arriveBy = false; removedStop = nil
        cancelStopSearch()
        pruneRoadMetadataRequests()
    }
    private func setDetent(_ value: PresentationDetent) {
        guard detent != value else { return }
        withAnimation(reduceMotion ? nil : panelMotion) { detent = value }
    }
    private func moveCamera(to position: MapCameraPosition, following: Bool = false) {
        let now = Date.now
        // Following uses a bounded, camera-only interpolation. Nothing waits for
        // it to finish, and a map gesture immediately relinquishes following.
        let duration = following ? min(0.50, max(0.12, now.timeIntervalSince(lastFollowUpdate ?? now.addingTimeInterval(-0.5)))) : (tripIsVisible ? 0.42 : 0.5)
        lastFollowUpdate = following ? now : nil
        withAnimation(OmegaMotion.camera(duration: duration, following: following, reduceMotion: reduceMotion)) {
            camera = position
        }
    }
    private func updateHeading(from previous: CLLocationCoordinate2D, to point: CLLocationCoordinate2D) {
        let radians = Double.pi / 180
        let a = previous.latitude * radians, b = point.latitude * radians
        let longitude = (point.longitude - previous.longitude) * radians
        let heading = atan2(sin(longitude) * cos(b), cos(a) * sin(b) - sin(a) * cos(b) * cos(longitude)) / radians
        simulatedHeading = continuousHeading(heading, from: simulatedHeading)
    }
    private func continuousHeading(_ target: Double, from current: Double) -> Double {
        var delta = (target - current).truncatingRemainder(dividingBy: 360)
        if delta > 180 { delta -= 360 }
        if delta < -180 { delta += 360 }
        return current + delta
    }
    private func center(on point: CLLocationCoordinate2D, following: Bool = false) {
        if tripIsVisible {
            moveCamera(to: .camera(MapCamera(centerCoordinate: point, distance: 1100, heading: reduceMotion ? 0 : simulatedHeading, pitch: reduceMotion ? 0 : 48)), following: following)
        } else {
            moveCamera(to: .region(MKCoordinateRegion(center: point, latitudinalMeters: 1600, longitudinalMeters: 1600)), following: following)
        }
    }
    private func invalidatePreview(preservingSheet: Bool = false) {
        // A preview can already be visible after importing/restoring a draft.
        // Treat explicit stop mutations as edits even if its first request is pending.
        if preservingSheet || preview != nil { hasPresentedRoutePreview = true }
        routeTask?.cancel(); planner.cancel(); requestID = UUID(); preview = nil; loading = false
        pruneRoadMetadataRequests()
        error = nil
        if stops.count >= 2, !needsStart { calculate() }
    }

    // MARK: - Directions and road data

    private func calculate() {
        guard stops.count >= 2, !needsStart else { return }
        routeTask?.cancel(); planner.cancel()
        let id = UUID(); requestID = id; loading = true; error = nil
        let requestedStops = stops
        let initialReveal = !hasPresentedRoutePreview
        let requestedDetent = detent
        routeTask = Task { @MainActor in
            do {
                var result = try await planner.calculate(stops: requestedStops)
                guard !Task.isCancelled, requestID == id else { return }
                result.stops = stops
                // Draft IDs isolate stale callbacks. A draft of a live drive
                // still uses that drive's random draw at each intersection.
                if editing, let active = session.plannedRoute, active.id == editingRouteID {
                    result.roadSampleSeed = active.roadSampleSeed ?? active.id
                }
                preview = result; loading = false
                loadRoadMetadata(for: result)
                error = nil
                fitRouteAboveCard(result)
                // Recalculating stops must not collapse or reposition an expanded editor.
                // Only the first reveal may choose a compact preview, and only if
                // the user has not changed the sheet size while the route loaded.
                if !editing, initialReveal, detent == requestedDetent { setDetent(previewDetent) }
                hasPresentedRoutePreview = true
            } catch {
                guard requestID == id else { return }; loading = false
                if !Task.isCancelled {
                    self.error = editing
                        ? "Could not calculate route. Your original route is unchanged. Try again or change the stops. \(error.localizedDescription)"
                        : "Could not calculate route. Try again or change the stops. \(error.localizedDescription)"
                }
            }
        }
    }
    @ViewBuilder private func compactMetadataStatus(for route: PlannedRoute) -> some View {
        if let request = roadMetadataRequests[route.id] {
            let status = roadStatus(route, request)
            Button { setDetent(.large); requestSheetScroll(.roads) } label: {
                HStack(spacing: 8) {
                    if request.isLoading { ProgressView().controlSize(.small) }
                    else { Image(systemName: request.failed ? "clock.arrow.circlepath" : "checkmark.circle") }
                    Text(status).font(.footnote.weight(.medium)).fixedSize(horizontal: false, vertical: true)
                        .contentTransition(.opacity)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.down").font(.caption)
                }.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            }.buttonStyle(OmegaQuietButtonStyle()).foregroundStyle(Color.primary)
                .accessibilityLabel("Road detail status, \(status)")
                .accessibilityHint("Opens route options.")
                .animation(fadeMotion, value: status)
        }
    }
    private func roadStatus(_ route: PlannedRoute, _ request: RoadMetadataRequest) -> String {
        if request.isLoading && request.source == nil { return "Checking road details…" }
        let speedSource: String
        if !session.useRoadSpeeds { speedSource = "Constant \(speedLabel)" }
        else if request.mappedLimitFraction > 0 { speedSource = "Mapped limits" }
        else if !route.speedSegments.isEmpty { speedSource = "Estimated speeds" }
        else { speedSource = "Fallback \(speedLabel)" }
        var parts = [speedSource]
        if mappedTrafficLights {
            let red = plannedReds(route).count
            let count = route.trafficLights.count
            if count > 0 { parts.append("\(red) red of \(count) \(count == 1 ? "light" : "lights")") }
            else { parts.append(request.isLoading ? "Checking lights" : "No mapped lights") }
        }
        if request.failed { parts.append("Offline") }
        return parts.joined(separator: " · ")
    }

    private func metadataRetryStatus(_ retryAt: Date) -> some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let seconds = max(0, Int(ceil(retryAt.timeIntervalSince(context.date))))
            Text(seconds > 0 ? "Retrying in \(seconds) seconds." : "Retrying shortly…")
                .font(.caption).monospacedDigit().foregroundStyle(.secondary)
        }
    }
    @ViewBuilder private var metadataStatus: some View {
        if let route, let request = roadMetadataRequests[route.id] {
            VStack(alignment: .leading, spacing: 6) {
                if mappedTrafficLights, !route.trafficLights.isEmpty {
                    let red = plannedReds(route)
                    let delays = red.reduce(0.0) { $0 + $1.delaySeconds }
                    LabeledContent("Mapped lights", value: "\(route.trafficLights.count)").font(.subheadline)
                    LabeledContent(tripIsVisible ? "Remaining reds" : "Planned red lights", value: "\(red.count) · \(waitLabel(delays))").font(.subheadline)
                }
                if let source = request.source {
                    let caption = switch source {
                    case .offline: "On-device road map"
                    case .online: "Online road map"
                    case .combined: "On-device and online maps"
                    case .estimate: "Route estimates"
                    }
                    Label(caption, systemImage: source == .offline ? "internaldrive" : "map")
                        .font(.subheadline.weight(.semibold))
                    if request.mappedLimitFraction > 0 {
                        Text("Mapped limits cover \(request.mappedLimitFraction.formatted(.percent.precision(.fractionLength(0)))) of the checked distance.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                if let notice = request.notice, request.failed || request.progress < 1 {
                    Text(notice).font(.caption).foregroundStyle(.secondary)
                }
                if request.isLoading {
                    if request.progress > 0 { ProgressView(value: min(1, request.progress)) }
                    HStack(alignment: .top, spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(request.notice == nil
                             ? (session.plannedRoute?.id == route.id
                                ? "Loading road details. Continuing with fallback speed where needed."
                                : "Loading road details. You can start now using fallback speed.")
                             : "Updating remaining road details. New limits and lights apply as they arrive.")
                            .fixedSize(horizontal: false, vertical: true)
                    }.font(.caption).foregroundStyle(.secondary)
                } else if request.failed {
                    if let retryAt = request.retryAt {
                        metadataRetryStatus(retryAt)
                    }
                    Button("Retry Road Details") { loadRoadMetadata(for: route, force: true) }
                        .font(.caption.weight(.semibold)).frame(minHeight: 44)
                }
            }
            .animation(fadeMotion, value: request.isLoading)
            .animation(fadeMotion, value: request.failed)
            .animation(fadeMotion, value: request.notice)
        }
    }
    private func refreshTrafficPlanIfNeeded() {
        // These preferences are shared by the live route and its edit draft.
        // Turning a feature off must take effect on the moving route too.
        var routes = [UUID: PlannedRoute]()
        if let activeRoute = session.plannedRoute { routes[activeRoute.id] = activeRoute }
        if let preview { routes[preview.id] = preview }
        for var route in routes.values {
            if !mappedTrafficLights || redLightProbability == 0 {
                route.clearRedWaits(keepSignals: mappedTrafficLights)
                if preview?.id == route.id { preview = route }
                if session.plannedRoute?.id == route.id {
                    _ = session.applyRoadMetadata(route, clearCurrentTrafficLight: true)
                }
            }
            loadRoadMetadata(for: route)
        }
        pruneRoadMetadataRequests()
    }
    private func cancelRoadMetadata(for routeID: UUID) {
        let request = roadMetadataRequests.removeValue(forKey: routeID)
        request?.task?.cancel()
    }
    private func canLoadRoadMetadata(for routeID: UUID) -> Bool {
        if session.plannedRoute?.id == routeID { return session.playbackState != .arrived }
        return preview?.id == routeID
    }
    private func pruneRoadMetadataRequests() {
        for routeID in Array(roadMetadataRequests.keys) where !canLoadRoadMetadata(for: routeID) {
            cancelRoadMetadata(for: routeID)
        }
    }
    private func loadRoadMetadata(for route: PlannedRoute, force: Bool = false, automaticRetryCount: Int = 0) {
        pruneRoadMetadataRequests()
        guard canLoadRoadMetadata(for: route.id) else { return }
        let probability = redLightProbability
        let includesLights = mappedTrafficLights
        if !force, let existing = roadMetadataRequests[route.id],
           existing.probability == probability, existing.includesLights == includesLights, existing.online == roadMetadataAllowed {
            // Preserve in-flight work on Go and editor dismissal. An exhausted
            // preview gets a fresh attempt once it becomes the moving route.
            if !existing.failed || !existing.providerUnavailable || existing.task != nil || session.plannedRoute?.id != route.id { return }
        }
        let hasRetainedDetails = !route.speedSegments.isEmpty || !route.trafficLights.isEmpty
        let previousNotice = hasRetainedDetails ? roadMetadataRequests[route.id]?.notice : nil
        cancelRoadMetadata(for: route.id)
        let request = RoadMetadataRequest(probability: probability, includesLights: includesLights,
                                          online: roadMetadataAllowed, notice: previousNotice)
        let id = request.id
        roadMetadataRequests[route.id] = request
        roadMetadataRequests[route.id]?.task = Task { @MainActor in
            do {
                _ = try await trafficPlanner.enrich(route, probability: probability, includeTrafficLights: includesLights, allowOnline: request.online, onUpdate: { partial in
                    guard !Task.isCancelled, roadMetadataRequests[route.id]?.id == id else { return }
                    applyRoadDetails(partial, to: route.id)
                })
                guard !Task.isCancelled, roadMetadataRequests[route.id]?.id == id else { return }
                roadMetadataRequests[route.id]?.isLoading = false
                roadMetadataRequests[route.id]?.task = nil
            } catch {
                guard !Task.isCancelled, roadMetadataRequests[route.id]?.id == id else { return }
                guard canLoadRoadMetadata(for: route.id) else { cancelRoadMetadata(for: route.id); return }
                roadMetadataRequests[route.id]?.isLoading = false
                roadMetadataRequests[route.id]?.failed = true
                let current = preview?.id == route.id ? preview : session.plannedRoute?.id == route.id ? session.plannedRoute : nil
                let providerUnavailable = (error as? RoadMetadataError)?.retryAfter != nil
                roadMetadataRequests[route.id]?.providerUnavailable = providerUnavailable
                let failure = providerUnavailable ? "Road-data servers are busy or not responding. " : "Road details are unavailable. "
                if let current, !current.speedSegments.isEmpty || !current.trafficLights.isEmpty {
                    roadMetadataRequests[route.id]?.notice = failure + "Available limits and estimates stay active. Some lights may be missing."
                } else {
                    roadMetadataRequests[route.id]?.notice = failure + "Using fallback speed without mapped lights."
                }
                // Preview retries are bounded. Once Go succeeds, keep recovering
                // in the background until arrival, End, or road details are off.
                guard providerUnavailable, session.plannedRoute?.id == route.id || automaticRetryCount < 2 else {
                    roadMetadataRequests[route.id]?.task = nil
                    return
                }
                let backoffs = [30.0, 60.0, 120.0, 300.0]
                let serverDelay = (error as? RoadMetadataError)?.retryAfter ?? 0
                let delay = max(backoffs[min(automaticRetryCount, backoffs.count - 1)],
                                serverDelay.isFinite ? max(0, serverDelay) : 0)
                roadMetadataRequests[route.id]?.retryAt = .now.addingTimeInterval(delay)
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                guard !Task.isCancelled, roadMetadataRequests[route.id]?.id == id,
                      let current = preview?.id == route.id ? preview : session.plannedRoute?.id == route.id ? session.plannedRoute : nil else { return }
                loadRoadMetadata(for: current, force: true, automaticRetryCount: automaticRetryCount + 1)
            }
        }
    }
    private func applyRoadDetails(_ result: TrafficLightPlanResult, to routeID: UUID) {
        guard canLoadRoadMetadata(for: routeID) else { cancelRoadMetadata(for: routeID); return }
        var updated = result.route
        if let current = preview, current.id == routeID {
            updated.stops = current.stops; updated.departureDate = current.departureDate; updated.arrivalDate = current.arrivalDate
            preview = updated
        }
        if session.plannedRoute?.id == routeID { _ = session.applyRoadMetadata(updated) }
        guard preview?.id == routeID || session.plannedRoute?.id == routeID else { return }
        roadMetadataRequests[routeID]?.signalCoordinates = result.signalCoordinates
        roadMetadataRequests[routeID]?.source = result.source
        roadMetadataRequests[routeID]?.progress = result.progress
        roadMetadataRequests[routeID]?.mappedLimitFraction = result.mappedLimitFraction
        roadMetadataRequests[routeID]?.notice = result.notice
    }
    private func fitRouteAboveCard(_ route: PlannedRoute) {
        let rect = MKPolyline(coordinates: route.coordinates, count: route.coordinates.count).boundingMapRect
        let aspect = max(0.1, mapSize.width / max(1, mapSize.height))
        // Reserve space for the status area, marker labels, and the trip card.
        let topMargin = tripIsVisible ? 0.22 : 0.10
        let targetHeight = tripIsVisible ? min(300, presentedHeight) : 466
        let availableFraction = min(0.62, max(0.19, 1 - topMargin - (targetHeight + 58) / max(1, mapSize.height)))
        let height = max(1024, max(rect.height * 1.2 / availableFraction, rect.width * 1.34 / aspect))
        let width = height * aspect
        moveCamera(to: .rect(MKMapRect(x: rect.midX - width / 2,
            y: rect.midY - (topMargin + availableFraction / 2) * height,
            width: width, height: height)))
    }

}
