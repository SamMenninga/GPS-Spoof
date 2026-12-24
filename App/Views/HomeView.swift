import CoreLocation
import MapKit
import SwiftUI

struct HomeView: View {
    private enum Sheet: Int, Identifiable {
        case places, settings
        var id: Int { rawValue }
    }

    @Environment(Spoofer.self) private var spoofer
    @Environment(Refresher.self) private var refresher
    @State private var selection: Place = Storage.load("selection", default: .stockholm)
    @State private var camera = MapCameraPosition.automatic
    @State private var sheet: Sheet?

    var body: some View {
        map
            .overlay(alignment: .top) { topBar }
            .safeAreaInset(edge: .bottom) { panel }
            .onAppear { show(selection) }
            .onChange(of: selection) { _, place in Storage.save(place, as: "selection") }
            .sheet(item: $sheet) { sheet in
                switch sheet {
                case .places:
                    PlacesView { place in
                        selection = place
                        show(place)
                    }
                case .settings:
                    SettingsView()
                }
            }
    }

    private var map: some View {
        MapReader { proxy in
            Map(position: $camera) {
                Annotation(selection.name, coordinate: selection.coordinate, anchor: .bottom) {
                    Icon(.pin, size: 34)
                        .foregroundStyle(.black)
                        .background(Circle().fill(.white).frame(width: 18).offset(y: -5))
                }
                .annotationTitles(.hidden)
                if let current = spoofer.current, current.id != selection.id {
                    Annotation(current.name, coordinate: current.coordinate) {
                        Circle()
                            .fill(.black)
                            .stroke(.white, lineWidth: 3)
                            .frame(width: 18, height: 18)
                    }
                    .annotationTitles(.hidden)
                }
            }
            .mapStyle(.standard(emphasis: .muted, pointsOfInterest: .excludingAll))
            .mapControlVisibility(.hidden)
            .saturation(0)
            .onTapGesture { point in
                guard let coordinate = proxy.convert(point, from: .local) else { return }
                pick(coordinate)
            }
        }
    }

    private var topBar: some View {
        HStack(spacing: 10) {
            Button { sheet = .places } label: {
                HStack(spacing: 12) {
                    Icon(.search, size: 15)
                    Text("Search places or coordinates")
                        .font(.subheadline)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 16)
                .frame(height: 48)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .card()

            IconButton(glyph: .gear, label: "Settings") { sheet = .settings }
                .overlay(alignment: .topTrailing) {
                    if needsAttention {
                        Circle().fill(Theme.ink).frame(width: 8, height: 8).padding(9)
                    }
                }
                .card()
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }

    private var needsAttention: Bool {
        !spoofer.isPaired || (refresher.daysLeft ?? 7) < 2
    }

    private var panel: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(selection.name)
                        .font(.title2.weight(.semibold))
                        .lineLimit(2)
                    Text(selection.detail.isEmpty
                         ? selection.coordinateText
                         : "\(selection.detail)  \(selection.coordinateText)")
                        .font(.footnote)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                Spacer()
                IconButton(
                    glyph: .bookmark, label: spoofer.isSaved(selection) ? "Remove from saved" : "Save place"
                ) { spoofer.toggleSaved(selection) }
                    .foregroundStyle(Theme.ink.opacity(spoofer.isSaved(selection) ? 1 : 0.3))
                    .offset(x: 12, y: -8)
            }
            status
            buttons
        }
        .padding(20)
        .background(Theme.paper)
        .overlay(alignment: .top) { Theme.line.frame(height: 1) }
        .animation(.default, value: spoofer.phase)
    }

    @ViewBuilder
    private var status: some View {
        switch spoofer.phase {
        case .idle:
            EmptyView()
        case .working(let text):
            WorkingNote(text: text)
        case .failed(let error):
            VStack(alignment: .leading, spacing: 10) {
                ErrorNote(message: error.message)
                if ["pairing", "vpn"].contains(error.code) {
                    Button("Open setup") { sheet = .settings }
                        .font(.footnote.weight(.semibold))
                        .underline()
                        .buttonStyle(.plain)
                }
            }
        case .active:
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Icon(spoofer.isConfirmed == false ? .warning : .check, size: 14)
                Text(activeText)
                    .font(.footnote)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
        }
    }

    private var activeText: String {
        let name = spoofer.current?.name ?? ""
        if spoofer.keepAlive.isDenied {
            return "Set to \(name). Allow location access for Elsewhere in Settings, "
                + "or it will stop when you leave the app."
        }
        return switch spoofer.isConfirmed {
        case true?: "This iPhone reports \(name)."
        case false?: "Set to \(name), but the iPhone still reports another place."
        case nil: "Set to \(name). Waiting for the first reading."
        }
    }

    @ViewBuilder
    private var buttons: some View {
        let isHere = spoofer.current?.id == selection.id
        HStack(spacing: 12) {
            if spoofer.current != nil {
                Button { Task { await spoofer.stop() } } label: {
                    HStack(spacing: 10) {
                        Icon(.stop, size: 14)
                        Text("Stop")
                    }
                }
                .buttonStyle(SecondaryButtonStyle())
            }
            if !isHere {
                Button {
                    Task {
                        await Notifier.requestPermission()
                        await spoofer.start(selection)
                    }
                } label: {
                    HStack(spacing: 10) {
                        Icon(.crosshairs, size: 16)
                        Text(spoofer.current == nil ? "Set location" : "Move here")
                    }
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(spoofer.isWorking)
            }
        }
    }

    private func show(_ place: Place) {
        withAnimation {
            camera = .region(MKCoordinateRegion(
                center: place.coordinate, latitudinalMeters: 30_000, longitudinalMeters: 30_000
            ))
        }
    }

    private func pick(_ coordinate: CLLocationCoordinate2D) {
        selection = Place(coordinate: coordinate)
        Task {
            var place = Place(coordinate: coordinate)
            let location = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
            guard let mark = try? await CLGeocoder().reverseGeocodeLocation(location).first,
                  selection.id == place.id else { return }
            place.name = mark.name ?? mark.locality ?? place.name
            place.detail = [mark.locality, mark.country]
                .compactMap { $0 }
                .filter { $0 != place.name }
                .joined(separator: ", ")
            selection = place
        }
    }
}
