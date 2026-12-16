import AppKit
import SwiftUI

struct ModelStorageView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.colorScheme) private var colorScheme
    @State private var pendingDelete: StoredModelInfo?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if model.storedModels.isEmpty { ProgressView("Checking downloaded models…") }
            ForEach(model.storedModels) { item in
                row(item)
            }
            Divider()
            if let error = model.modelDownloadError {
                ErrorPanel(message: error)
            }
            Button("Show models folder") {
                NSWorkspace.shared.activateFileViewerSelecting([LocalTranscriber.defaultDownloadBase])
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task { await model.refreshStoredModels() }
    }

    private func row(_ item: StoredModelInfo) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                Text(size(item))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            actions(item)
        }
    }

    @ViewBuilder
    private func actions(_ item: StoredModelInfo) -> some View {
        if pendingDelete?.id == item.id {
            Button("Cancel") { pendingDelete = nil }
                .accessibilityLabel("Keep \(item.title)")
            Button("Delete", role: .destructive) {
                pendingDelete = nil
                Task { await model.deleteStoredModel(item) }
            }
            .accessibilityLabel("Confirm delete \(item.title)")
            .disabled(model.modelWorkInProgress)
            // System red fails AA on white in light mode; darken there, keep it in dark mode.
            .foregroundStyle(colorScheme == .dark ? Color.red : Color(red: 0.70, green: 0.13, blue: 0.12))
        } else if let download = model.modelDownload, download.id == item.id {
            ProgressView(value: download.fraction)
                .progressViewStyle(.linear)
                .frame(width: 64)
                .accessibilityLabel("Downloading \(item.title)")
            Text(download.fraction.formatted(.percent.precision(.fractionLength(0))))
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Button { model.cancelModelDownload() } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .hoverHighlight(cornerRadius: 4)
            .accessibilityLabel("Cancel \(item.title) download")
            .help("Cancel download")
        } else {
            if item.existsOnDisk {
                Button("Delete…") { pendingDelete = item }
                    .disabled(model.modelWorkInProgress)
                    .accessibilityLabel("Delete \(item.title)")
                    .help("Deletes the downloaded files and frees their disk space. They download again when next needed.")
            }
            if !item.installed {
                Button("Download") { model.downloadStoredModel(item) }
                    .disabled(model.modelWorkInProgress)
                    .accessibilityLabel("Download \(item.title)")
                    .help("Downloads now so transcription does not wait later")
            }
        }
    }

    private func size(_ item: StoredModelInfo) -> String {
        if item.installed, item.sizeBytes <= 0 { return "Downloaded" }
        let bytes = item.installed || item.existsOnDisk ? item.sizeBytes : item.downloadBytes
        let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        if item.installed { return size }
        return (item.existsOnDisk ? "Partial download · " : "Not downloaded · about ") + size
    }
}
