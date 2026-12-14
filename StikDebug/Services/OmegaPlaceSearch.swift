import Combine
import MapKit

@MainActor
final class OmegaPlaceSearch: NSObject, ObservableObject, MKLocalSearchCompleterDelegate {
    @Published private(set) var suggestions: [MKLocalSearchCompletion] = []
    @Published private(set) var results: [MKMapItem] = []
    @Published private(set) var isSearching = false
    @Published private(set) var error: String?
    private var completer: MKLocalSearchCompleter?
    private var search: MKLocalSearch?
    private var debounce: Task<Void, Never>?
    private var requestID = UUID()
    private var query = ""
    private var isResolving = false
    private var region: MKCoordinateRegion?

    func update(_ text: String, region: MKCoordinateRegion?) {
        let next = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if next == query && !next.isEmpty { return }
        // Keep matching rows visible during the debounce, but disable them until
        // the matching response arrives. Avoid a blank flash with every keystroke.
        let stillRelevant = next.isEmpty ? [] : suggestions.filter {
            $0.title.localizedCaseInsensitiveContains(next) || $0.subtitle.localizedCaseInsensitiveContains(next)
        }
        cancel()
        suggestions = stillRelevant
        query = next
        self.region = region
        guard !query.isEmpty else { return }
        isSearching = true
        let id = requestID
        debounce = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(180))
            guard !Task.isCancelled, let self, self.requestID == id else { return }
            // Each debounced query owns its delegate. A delayed callback for
            // the previous query can never replace newer rows or submitted results.
            let request = MKLocalSearchCompleter()
            self.completer = request
            request.delegate = self
            request.resultTypes = [.address, .pointOfInterest]
            if let region { request.region = region }
            request.queryFragment = self.query
        }
    }

    nonisolated func completerDidUpdateResults(_ completer: MKLocalSearchCompleter) {
        Task { @MainActor [weak self] in
            guard let self, completer === self.completer, !self.isResolving, !self.query.isEmpty else { return }
            self.suggestions = Array(completer.results.prefix(12))
            self.isSearching = false
            self.error = self.suggestions.isEmpty ? "No suggestions. Tap Search for more results." : nil
        }
    }

    nonisolated func completer(_ completer: MKLocalSearchCompleter, didFailWithError error: Error) {
        Task { @MainActor [weak self] in
            guard let self, completer === self.completer, !self.isResolving, !self.query.isEmpty else { return }
            self.isSearching = false
            self.error = "Suggestions are unavailable. Tap Search to try this place."
        }
    }

    func resolve(_ completion: MKLocalSearchCompletion) async -> MKMapItem? {
        let response = await perform(MKLocalSearch.Request(completion: completion))
        return response?.first
    }

    func submit() async {
        guard !query.isEmpty else { return }
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query
        guard let items = await perform(request), !Task.isCancelled else { return }
        results = items
        suggestions = []
    }

    private func stopCompleting() {
        completer?.delegate = nil
        completer?.cancel()
        completer = nil
    }

    func cancel() {
        requestID = UUID()
        debounce?.cancel(); search?.cancel(); stopCompleting()
        suggestions = []; results = []; error = nil; isSearching = false
        query = ""; isResolving = false
    }

    private func perform(_ request: MKLocalSearch.Request) async -> [MKMapItem]? {
        search?.cancel(); stopCompleting(); debounce?.cancel()
        isResolving = true
        let id = UUID(); requestID = id
        if let region { request.region = region }
        let operation = MKLocalSearch(request: request)
        search = operation; isSearching = true; error = nil
        defer { if requestID == id { search = nil; isSearching = false; isResolving = false } }
        do {
            let response = try await operation.start()
            guard requestID == id, !Task.isCancelled else { return nil }
            if response.mapItems.isEmpty { error = "No places found. Try a nearby city or street address." }
            return response.mapItems
        } catch {
            guard requestID == id, !Task.isCancelled else { return nil }
            self.error = "Could not find this place. Check your connection and try again."
            return []
        }
    }
}
