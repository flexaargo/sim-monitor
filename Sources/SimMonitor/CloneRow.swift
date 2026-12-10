import SimMonitorCore
import SwiftUI

/// The Test Clones header: opens and closes the section, and deletes every shut-down clone.
struct CloneSectionHeader: View {
    let store: SimulatorStore
    /// The clones the open confirmation names, so it deletes exactly what it said.
    @State private var confirming: [Simulator]?

    var body: some View {
        let deletable = store.deletableClones.count
        let inUse = store.clones.count { $0.isCloneInUse(among: store.clones) }
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Button {
                    withAnimation(.snappy(duration: 0.2)) { store.showsClones.toggle() }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.bold))
                            .rotationEffect(.degrees(store.showsClones ? 90 : 0))
                        Text("\(ListSection.clones.title) · \(store.clones.count)")
                        if inUse > 0 {
                            Text("· \(inUse) in use")
                        }
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .help("Copies of simulators that xcodebuild makes for parallel testing, kept in ~/Library/Developer/XCTestDevices")
                .accessibilityLabel("Test Clones, \(store.clones.count)")
                .accessibilityHint(store.showsClones ? "Hides the clones" : "Shows the clones")
                Spacer()
                if deletable > 0 && confirming == nil {
                    Button("Delete \(deletable) Shut-Down…") { confirming = store.deletableClones }
                        .buttonStyle(.borderless)
                        .font(.caption)
                        .help("Delete the clones no test is using")
                }
            }
            if let confirming {
                confirmation(confirming)
            }
        }
        .padding(.horizontal, 8)
        .padding(.top, 10)
        .padding(.bottom, 2)
    }

    private func confirmation(_ clones: [Simulator]) -> some View {
        let count = clones.count
        return VStack(alignment: .leading, spacing: 8) {
            Text(count == 1
                 ? "Delete 1 shut-down test clone? Clones in use by a running test are kept."
                 : "Delete \(count) shut-down test clones? Clones in use by a running test are kept.")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 6) {
                Spacer(minLength: 0)
                Button("Cancel") { confirming = nil }
                    .keyboardShortcut(.cancelAction)
                Button("Delete \(count)", role: .destructive) {
                    confirming = nil
                    store.deleteClones(clones)
                }
                .buttonStyle(.glassProminent)
                .tint(.red)
            }
            .controlSize(.small)
            .buttonStyle(.glass)
            .buttonBorderShape(.capsule)
        }
        .padding(10)
        .background(.red.opacity(0.1), in: .rect(cornerRadius: 10))
    }
}

/// One parallel-testing clone. Booted clones belong to a running test, so they can only be
/// looked at; shut-down ones can be deleted.
struct CloneRow: View {
    let udid: String
    let store: SimulatorStore
    @State private var isConfirming = false

    var body: some View {
        if let clone = store.clonesByID[udid] {
            content(clone, pendingLabel: store.pending[udid])
        }
    }

    private func content(_ clone: Simulator, pendingLabel: String?) -> some View {
        let isInUse = clone.isCloneInUse(among: store.clones)
        let canDelete = !isInUse && pendingLabel == nil
        return HStack(spacing: 10) {
            DeviceIcon(family: clone.family, deviceTypeName: clone.deviceTypeName, isRunning: clone.isRunning)
            VStack(alignment: .leading, spacing: 1) {
                Text(clone.cloneOrigin?.source ?? clone.name)
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(subtitle(clone))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            if let pendingLabel {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(pendingLabel)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            } else if isInUse {
                inUse(clone)
            } else if isConfirming {
                HStack(spacing: 6) {
                    Button("Cancel") { isConfirming = false }
                    Button("Delete", role: .destructive) {
                        isConfirming = false
                        store.deleteClone(clone)
                    }
                    .buttonStyle(.glassProminent)
                    .tint(.red)
                }
                .controlSize(.small)
                .buttonStyle(.glass)
                .buttonBorderShape(.capsule)
            } else {
                Button("Delete Clone", systemImage: "trash") { isConfirming = true }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
                    .disabled(!canDelete)
                    .help("Delete this clone")
            }
        }
        .padding(.leading, 8)
        .padding(.trailing, 6)
        .padding(.vertical, 5)
        .contentShape(.rect)
        .contextMenu {
            Button("Show in Finder") { store.revealInFinder(clone) }
            Button("Copy UDID") { store.copy(clone.udid) }
            Button("Copy Path") { store.copy(clone.devicePath) }
            Divider()
            Button("Delete Clone…", role: .destructive) { isConfirming = true }
                .disabled(!canDelete)
        }
        .onChange(of: clone.state) { isConfirming = false }
    }

    @ViewBuilder
    private func inUse(_ clone: Simulator) -> some View {
        HStack(spacing: 10) {
            if let usage = store.usage[clone.udid] {
                Readout(label: "CPU", value: Format.cpu(usage.cpuPercent))
            }
            Text(clone.state == .booted || clone.state == .shutdown ? "In use by a test" : clone.state.rawValue)
                .font(.caption.weight(.medium))
                .foregroundStyle(.green)
        }
        .fixedSize()
        .help(clone.isRunning
              ? "A running test is using this clone, so it can't be deleted"
              : "Another clone of this device is booted, so a test may be about to use this one")
    }

    private func subtitle(_ clone: Simulator) -> String {
        var parts: [String] = []
        if let origin = clone.cloneOrigin { parts.append("Clone \(origin.number)") }
        parts.append(clone.deviceTypeName)
        parts.append(clone.runtimeName)
        return parts.joined(separator: " · ")
    }
}
