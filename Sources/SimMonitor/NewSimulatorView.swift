import SimMonitorCore
import SwiftUI

/// Shown in place of the list to make a new simulator: pick a runtime, a device type that
/// runtime supports, and a name.
struct NewSimulatorView: View {
    let store: SimulatorStore

    @State private var runtimes: [Runtime] = []
    @State private var loadError: String?
    @State private var hasLoaded = false
    @State private var runtimeID: String?
    @State private var deviceTypeID: String?
    @State private var name = ""
    /// Once the name is typed, picking another device no longer replaces it.
    @State private var hasEditedName = false
    @FocusState private var isNameFocused: Bool

    private var runtime: Runtime? { runtimes.first { $0.identifier == runtimeID } }
    private var deviceType: DeviceType? { runtime?.deviceTypes.first { $0.identifier == deviceTypeID } }
    /// An empty name means the device type's name, which the field shows as its placeholder.
    private var resolvedName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? deviceType?.name ?? "" : trimmed
    }
    private var canCreate: Bool {
        runtime != nil && deviceType != nil && !resolvedName.isEmpty && !store.isSubmittingCreation
    }

    var body: some View {
        content
            .safeAreaBar(edge: .bottom, spacing: 0) {
                bar
                    .padding(.horizontal, 10)
                    .padding(.top, 6)
                    .padding(.bottom, 10)
            }
            .task { await load() }
    }

    @ViewBuilder private var content: some View {
        if !hasLoaded {
            ProgressView("Loading runtimes…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let loadError {
            ContentUnavailableView {
                Label("Couldn't Load Runtimes", systemImage: "exclamationmark.triangle")
            } description: {
                Text(loadError)
            } actions: {
                Button("Try Again") { Task { await load() } }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if runtimes.isEmpty {
            ContentUnavailableView {
                Label("No Runtimes Installed", systemImage: "square.and.arrow.down")
            } description: {
                Text("Install a simulator runtime in Xcode under Settings → Components.")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            form
        }
    }

    private var form: some View {
        Form {
            Section {
                Picker("OS", selection: $runtimeID) {
                    ForEach(platforms, id: \.self) { platform in
                        Section(Self.platformTitle(platform)) {
                            ForEach(runtimes.filter { $0.platform == platform }) { runtime in
                                Text(label(for: runtime)).tag(Optional(runtime.identifier))
                            }
                        }
                    }
                }
                Picker("Device", selection: $deviceTypeID) {
                    if runtime?.deviceTypes.isEmpty ?? true {
                        Text("None").tag(String?.none)
                    }
                    ForEach(families, id: \.self) { family in
                        Section(family.title) {
                            ForEach(runtime?.deviceTypes.filter { $0.family == family } ?? []) { type in
                                Text(type.name).tag(Optional(type.identifier))
                            }
                        }
                    }
                }
                .disabled(runtime?.deviceTypes.isEmpty ?? true)
                TextField("Name", text: $name, prompt: Text(deviceType?.name ?? "Name"))
                    .focused($isNameFocused)
                    .onSubmit(submit)
            } header: {
                Text("New Simulator")
            } footer: {
                if let runtime, runtime.deviceTypes.isEmpty {
                    Text("\(runtime.name) doesn't support any device types.")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .disabled(store.isSubmittingCreation)
        .onChange(of: runtimeID) {
            // Keep the chosen device if the new OS supports it, else take its first one.
            guard let runtime else { return }
            if !runtime.deviceTypes.contains(where: { $0.identifier == deviceTypeID }) {
                deviceTypeID = preferredDeviceType(in: runtime)?.identifier
            }
        }
        .onChange(of: deviceTypeID) {
            if !hasEditedName { name = deviceType?.name ?? "" }
        }
        .onChange(of: name) {
            if isNameFocused { hasEditedName = !name.isEmpty && name != deviceType?.name }
        }
    }

    private var bar: some View {
        HStack(spacing: 8) {
            if store.isSubmittingCreation {
                ProgressView().controlSize(.small)
                Text("Creating…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Cancel") {
                withAnimation(.snappy(duration: 0.2)) { store.isCreating = false }
            }
            .keyboardShortcut(.cancelAction)
            .disabled(store.isSubmittingCreation)
            Button("Create", action: submit)
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!canCreate)
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.capsule)
        .padding(8)
        .glassEffect(.regular, in: .rect(cornerRadius: 22))
    }

    private func submit() {
        guard canCreate, let runtime, let deviceType else { return }
        store.create(name: resolvedName, deviceType: deviceType, runtime: runtime)
    }

    private func load() async {
        hasLoaded = false
        loadError = nil
        do {
            let all = try await Simctl.runtimes().filter(\.isAvailable)
            runtimes = all
            if runtime == nil {
                runtimeID = (all.first { $0.platform == "iOS" && !$0.deviceTypes.isEmpty } ?? all.first)?.identifier
            }
            if deviceType == nil, let runtime {
                deviceTypeID = preferredDeviceType(in: runtime)?.identifier
            }
            if !hasEditedName { name = deviceType?.name ?? "" }
        } catch {
            loadError = error.localizedDescription
        }
        hasLoaded = true
        // Ready to type a name straight away.
        if loadError == nil, !runtimes.isEmpty {
            try? await Task.sleep(for: .milliseconds(50))
            isNameFocused = true
        }
    }

    private static func platformTitle(_ platform: String) -> String {
        platform == "xrOS" ? "visionOS" : platform
    }

    /// The newest iPhone for iOS, otherwise the first device listed. simctl lists newest first.
    private func preferredDeviceType(in runtime: Runtime) -> DeviceType? {
        runtime.deviceTypes.first { $0.family == .iPhone } ?? runtime.deviceTypes.first
    }

    private var platforms: [String] {
        var seen: [String] = []
        for runtime in runtimes where !seen.contains(runtime.platform) { seen.append(runtime.platform) }
        return seen
    }

    private var families: [Simulator.Family] {
        var seen: [Simulator.Family] = []
        for type in runtime?.deviceTypes ?? [] where !seen.contains(type.family) { seen.append(type.family) }
        return seen
    }

    /// Two runtimes can share a name (a general one and one made for a single device), so
    /// mark the single-device one, and fall back to the build for any other clash.
    private func label(for runtime: Runtime) -> String {
        let sameName = runtimes.filter { $0.name == runtime.name }
        guard sameName.count > 1 else { return runtime.name }
        if runtime.deviceTypes.count == 1, let only = runtime.deviceTypes.first {
            return "\(runtime.name) (\(only.name) only)"
        }
        if sameName.count(where: { $0.deviceTypes.count != 1 }) == 1 {
            return runtime.name
        }
        return "\(runtime.name) (\(runtime.buildVersion))"
    }
}

extension Simulator.Family {
    var title: String {
        switch self {
        case .iPhone: "iPhone"
        case .iPad: "iPad"
        case .watch: "Apple Watch"
        case .tv: "Apple TV"
        case .vision: "Apple Vision"
        case .other: "Other"
        }
    }
}
