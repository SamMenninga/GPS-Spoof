import MapKit
import SwiftUI

struct PlacesView: View {
    let onPick: (Place) -> Void

    @Environment(Spoofer.self) private var spoofer
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var results: [Place] = []
    @State private var isSearching = false
    @FocusState private var isFocused: Bool

    private var trimmed: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Icon(.search, size: 15).foregroundStyle(.secondary)
                TextField("City, address or 59.33, 18.07", text: $query)
                    .focused($isFocused)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                IconButton(glyph: .close, label: trimmed.isEmpty ? "Close" : "Clear") {
                    if query.isEmpty { dismiss() } else { query = "" }
                }
            }
            .padding(.leading, 20)
            .padding(.trailing, 6)
            .padding(.top, 12)
            Theme.line.frame(height: 1)

            List {
                if trimmed.isEmpty {
                    if !spoofer.saved.isEmpty {
                        section("Saved", spoofer.saved)
                    }
                    section("Sweden", Place.sweden)
                    section("Elsewhere", Place.world)
                } else if results.isEmpty {
                    Text(isSearching ? "Searching" : "Nothing found")
                        .foregroundStyle(.secondary)
                        .listRowSeparator(.hidden)
                } else {
                    section("Results", results)
                }
            }
            .listStyle(.plain)
            .scrollDismissesKeyboard(.immediately)
        }
        .background(Theme.paper)
        .task(id: trimmed) { await search() }
    }

    private func section(_ title: String, _ places: [Place]) -> some View {
        Section {
            ForEach(places) { place in
                Button {
                    onPick(place)
                    dismiss()
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(place.name)
                            Text(place.detail.isEmpty ? place.coordinateText : place.detail)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if spoofer.current?.id == place.id {
                            Icon(.check, size: 14).accessibilityLabel("Active")
                        }
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
            }
        } header: {
            Text(title).font(.footnote.weight(.semibold))
        }
    }

    private func search() async {
        results = []
        guard !trimmed.isEmpty else { return }
        if let place = Place(coordinateText: trimmed) {
            results = [place]
            return
        }
        isSearching = true
        defer { isSearching = false }
        // Typing restarts this task, so only a pause reaches the search.
        do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = trimmed
        guard let response = try? await MKLocalSearch(request: request).start(), !Task.isCancelled else {
            return
        }
        var seen: Set<String> = []
        results = response.mapItems.compactMap { item in
            let mark = item.placemark
            let name = item.name ?? mark.title ?? "Unnamed"
            let detail = [mark.locality, mark.country]
                .compactMap { $0 }
                .filter { $0 != name }
                .joined(separator: ", ")
            let place = Place(name, detail, mark.coordinate.latitude, mark.coordinate.longitude)
            return seen.insert(place.id).inserted ? place : nil
        }
    }
}
