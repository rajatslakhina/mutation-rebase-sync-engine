#if canImport(SwiftUI)
import SwiftUI
import MutationRebaseSync

/// The demo surface: two views of the same data — what this device believes
/// (confirmed state plus replayed local intent) and what the server actually
/// holds — side by side, with the mutation log that reconciles them.
@MainActor
public struct SyncDemoView: View {
    @State private var model = SyncDemoModel()

    public init() {}

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    controls
                    HStack(alignment: .top, spacing: 12) {
                        ItemColumn(
                            title: "This device",
                            subtitle: "confirmed + replayed pending",
                            tint: .blue,
                            items: model.projected,
                            onToggle: { item in Task { await model.toggle(item) } },
                            onRename: { item in Task { await model.rename(item) } },
                            onDelete: { item in Task { await model.delete(item) } }
                        )
                        ItemColumn(
                            title: "Server \(model.cursorLabel)",
                            subtitle: "canonical",
                            tint: .green,
                            items: model.canonical,
                            onToggle: nil, onRename: nil, onDelete: nil
                        )
                    }
                    MutationLogSection(entries: model.logEntries)
                    ActivitySection(lines: model.activity)
                }
                .padding(16)
            }
            .navigationTitle("Rebase Sync")
            .task { await model.refresh() }
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("Network", selection: $model.network) {
                ForEach(SyncDemoModel.NetworkQuality.allCases, id: \.self) { quality in
                    Text(quality.rawValue).tag(quality)
                }
            }
            .pickerStyle(.segmented)
            .onChange(of: model.network) { _, _ in
                Task { await model.applyNetworkQuality() }
            }

            HStack(spacing: 8) {
                Button { Task { await model.addRow() } } label: {
                    Label("Add", systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)

                Button { Task { await model.simulateRemoteEdit() } } label: {
                    Label("Other device", systemImage: "iphone.gen3")
                }
                .buttonStyle(.bordered)

                Button { Task { await model.syncNow() } } label: {
                    Label(model.isSyncing ? "Syncing…" : "Sync", systemImage: "arrow.triangle.2.circlepath")
                }
                .buttonStyle(.bordered)
                .disabled(model.isSyncing)
            }
            .font(.footnote)

            Text("Edit while “Offline”, let the other device change the same rows, then Sync: local intent is replayed on top of the new canonical state instead of overwriting it.")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }
}

private struct ItemColumn: View {
    let title: String
    let subtitle: String
    let tint: Color
    let items: [Item]
    let onToggle: ((Item) -> Void)?
    let onRename: ((Item) -> Void)?
    let onDelete: ((Item) -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(tint)
            Text(subtitle).font(.caption2).foregroundStyle(.secondary)
            if items.isEmpty {
                Text("empty")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 8)
            } else {
                // Iterating the model array directly — no index arithmetic, so
                // there is no out-of-range path to guard against.
                ForEach(items, id: \.id) { item in
                    row(for: item)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(tint.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
    }

    private func row(for item: Item) -> some View {
        HStack(spacing: 6) {
            Image(systemName: item.isDone ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(item.isDone ? tint : Color.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(item.title).font(.caption).lineLimit(1)
                Text(item.id.description).font(.system(.caption2, design: .monospaced)).foregroundStyle(.tertiary)
            }
            Spacer(minLength: 0)
            if onRename != nil || onDelete != nil {
                Menu {
                    if let onRename { Button("Rename") { onRename(item) } }
                    if let onDelete { Button("Delete", role: .destructive) { onDelete(item) } }
                } label: {
                    Image(systemName: "ellipsis.circle").foregroundStyle(.secondary)
                }
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { onToggle?(item) }
    }
}

private struct MutationLogSection: View {
    let entries: [Mutation]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Mutation log").font(.subheadline.weight(.semibold))
            if entries.isEmpty {
                Text("no mutations yet").font(.caption).foregroundStyle(.tertiary)
            } else {
                ForEach(entries.prefix(12), id: \.id) { entry in
                    HStack(spacing: 8) {
                        Text(badge(for: entry))
                            .font(.system(size: 9, weight: .bold))
                            .padding(.horizontal, 5).padding(.vertical, 2)
                            .background(color(for: entry.lifecycle).opacity(0.18), in: Capsule())
                            .foregroundStyle(color(for: entry.lifecycle))
                        VStack(alignment: .leading, spacing: 1) {
                            Text(entry.kind.label)
                                .font(.system(.caption2, design: .monospaced))
                                .lineLimit(1)
                            if case let .quarantined(reason) = entry.lifecycle {
                                Text(reason.label)
                                    .font(.system(size: 9))
                                    .foregroundStyle(.red)
                                    .lineLimit(1)
                            }
                        }
                        Spacer(minLength: 0)
                        Text(entry.rebaseCount > 0 ? "↻\(entry.rebaseCount)" : "")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Color.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
    }

    private func badge(for entry: Mutation) -> String {
        switch entry.lifecycle {
        // "SENT, UNCONFIRMED" is the state that matters and the one most
        // designs never model: retried, but the server may already hold it.
        case .queued: return entry.wasTransmitted ? "SENT, UNCONFIRMED" : "QUEUED"
        case .syncing: return "IN FLIGHT"
        case .resolved: return "RESOLVED"
        case .quarantined: return "QUARANTINED"
        }
    }

    private func color(for lifecycle: MutationLifecycle) -> Color {
        switch lifecycle {
        case .queued: return .orange
        case .syncing: return .blue
        case .resolved: return .green
        case .quarantined: return .red
        }
    }
}

private struct ActivitySection: View {
    let lines: [ActivityEntry]

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Sync activity").font(.subheadline.weight(.semibold))
            if lines.isEmpty {
                Text("nothing yet").font(.caption).foregroundStyle(.tertiary)
            } else {
                ForEach(lines.prefix(10)) { line in
                    Text(line.message)
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Color.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
    }
}
#endif
