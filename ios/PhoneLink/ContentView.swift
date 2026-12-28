import SwiftUI
import MapKit

struct ContentView: View {
    @EnvironmentObject var coordinator: LinkCoordinator

    var body: some View {
        NavigationStack {
            List {
                DestinationPicker()
                Section("Link") {
                    LabeledContent("Server", value: "ws://172.20.10.1:8777")
                    LabeledContent("Head units connected", value: "\(coordinator.clientCount)")
                    LabeledContent("BLE connections", value: "\(coordinator.bleSubscriberCount)")
                }

                Section("Now Playing (from head unit)") {
                    Text(coordinator.lastTrack)
                    if let image = coordinator.lastArtwork {
                        HStack {
                            Spacer()
                            Image(uiImage: image)
                                .resizable()
                                .scaledToFit()
                                .frame(maxWidth: 240, maxHeight: 240)
                                .clipShape(RoundedRectangle(cornerRadius: 12))
                            Spacer()
                        }
                        LabeledContent("Artwork source", value: coordinator.lastArtworkSource)
                    }
                }

                Section("GPS stream") {
                    LabeledContent("Permission", value: coordinator.gpsStatus)
                    Text(coordinator.lastGps)
                        .font(.system(.body, design: .monospaced))
                }

                Section {
                    Text("For BLE, keep the head-unit app running and grant Bluetooth access. "
                         + "iOS can maintain BLE activity while locked, but force-quitting PhoneLink stops it.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("PhoneLink")
        }
    }
}

private struct DestinationPicker: View {
    @EnvironmentObject var link: LinkCoordinator
    @State private var query = ""
    @State private var results: [MKMapItem] = []
    @State private var message = ""
    @State private var busy = false

    var body: some View {
        Section("Journey destination ? RoadGuide 1.2.1") {
            if let name = link.destination["name"] as? String {
                Label(name, systemImage: "mappin.circle.fill")
                Text(link.guidance).font(.subheadline)
                Button("Clear destination", role: .destructive) { link.destination = [:] }
            }
            TextField("Address or place", text: $query)
                .submitLabel(.search)
                .onSubmit { search() }
                .onChange(of: query) { _ in results = []; message = "" }
            Button(busy ? "Searching…" : "Search Apple Maps") { search() }
                .disabled(busy || query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            if !message.isEmpty { Text(message).foregroundColor(.secondary) }
            ForEach(results.indices, id: \.self) { index in
                let item = results[index]
                Button {
                    let point = item.placemark.coordinate
                    link.destination = ["name": String((item.name ?? query).prefix(48)),
                                        "lat": point.latitude, "lon": point.longitude]
                    results = []
                    query = ""
                } label: {
                    VStack(alignment: .leading) {
                        Text(item.name ?? query)
                        Text(item.placemark.title ?? "").font(.caption).foregroundColor(.secondary)
                    }
                }
            }
            Text("Tap a result to share it with Journey on the next GPS update. It stays selected until cleared.")
                .font(.caption).foregroundColor(.secondary)
        }
    }

    private func search() {
        let input = query
        guard !busy, !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        busy = true
        message = ""
        results = []
        Task { @MainActor in
            defer { busy = false }
            let request = MKLocalSearch.Request()
            request.naturalLanguageQuery = input
            do {
                let response = try await MKLocalSearch(request: request).start()
                guard query == input else { return }
                results = Array(response.mapItems.prefix(6))
                message = results.isEmpty ? "No matches. Try adding the city." : "Select a destination"
            } catch {
                if query == input { message = "Search unavailable. Check your connection and retry." }
            }
        }
    }
}
