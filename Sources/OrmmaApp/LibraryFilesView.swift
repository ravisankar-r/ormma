import OrmmaCore
import SwiftUI

struct LibraryFilesView: View {
    @Bindable var state: OrmmaAppState
    @Environment(\.dismiss) private var dismiss
    @State private var filterStatus: FileFilter = .all
    @State private var searchQuery = ""

    enum FileFilter: String, CaseIterable, Identifiable {
        case all = "All"
        case indexed = "Indexed"
        case skipped = "Skipped / Failed"
        var id: String { rawValue }
    }

    private var filteredEntries: [IndexedFileEntry] {
        state.fileStatuses.filter { entry in
            switch filterStatus {
            case .all: break
            case .indexed: if entry.status != .indexed { return false }
            case .skipped: if entry.status == .indexed { return false }
            }
            if !searchQuery.isEmpty {
                let q = searchQuery.lowercased()
                return entry.fileName.lowercased().contains(q)
                    || entry.path.lowercased().contains(q)
                    || (entry.detail?.lowercased().contains(q) ?? false)
            }
            return true
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Indexed Library Files")
                        .font(.headline)
                    Text("\(state.stats.documentCount) indexed · \(state.skippedOrFailedCount) skipped or failed")
                        .font(.caption)
                        .foregroundStyle(OrmmaTheme.inkSecondary)
                }
                Spacer()
                Picker("Status", selection: $filterStatus) {
                    ForEach(FileFilter.allCases) { f in
                        Text(f.rawValue).tag(f)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 240)
            }
            .padding()

            TextField("Filter files by name or reason…", text: $searchQuery)
                .textFieldStyle(.roundedBorder)
                .padding(.horizontal)
                .padding(.bottom, 10)

            Divider()

            if filteredEntries.isEmpty {
                ContentUnavailableView(
                    "No matching files",
                    systemImage: "doc.text.magnifyingglass",
                    description: Text(state.fileStatuses.isEmpty ? "Add a folder to see indexed and skipped files." : "Try clearing the filter.")
                )
            } else {
                List(filteredEntries) { entry in
                    HStack(spacing: 10) {
                        Image(
                            systemName: entry.status == .indexed
                                ? "checkmark.circle.fill"
                                : (entry.status == .skippedEncrypted ? "lock.fill" : "exclamationmark.triangle.fill")
                        )
                            .foregroundStyle(entry.status == .indexed ? OrmmaTheme.trustGreen : OrmmaTheme.accent)
                            .accessibilityLabel(entry.status.label)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.fileName)
                                .font(.callout.weight(.medium))
                                .lineLimit(1)
                            Text(entry.detail ?? entry.path)
                                .font(.caption)
                                .foregroundStyle(OrmmaTheme.inkSecondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }

                        Spacer()

                        Text(entry.status.label)
                            .font(.caption)
                            .foregroundStyle(entry.status == .indexed ? OrmmaTheme.inkTertiary : OrmmaTheme.errorInk)
                    }
                    .contextMenu {
                        Button("Open File") { state.openFile(at: entry.path) }
                        Button("Reveal in Finder") { state.revealInFinder(path: entry.path) }
                    }
                }
            }

            Divider()

            HStack {
                if state.trialLimitSkippedCount > 0 {
                    Button("Activate License…") {
                        dismiss()
                        state.openSettings(tab: .license)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(OrmmaTheme.accent)
                }
                Spacer()
                Button("Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(12)
        }
        .frame(width: 660, height: 460)
        .task {
            await state.refreshFileStatuses()
        }
    }
}
