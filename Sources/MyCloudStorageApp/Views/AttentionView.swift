import SwiftUI
#if canImport(CloudCore)
import CloudCore
#endif

/// Saves that could not finish: not enough space, signed out, or failed. The data stays on this Mac until resolved.
struct AttentionView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !model.activeUploads.isEmpty {
                GroupBox("Uploading") {
                    ForEach(model.activeUploads) { u in
                        HStack { ProgressView().controlSize(.small); Text(u.name); Spacer(); Text(ByteFormat.string(u.size)) }
                    }
                }
                .padding()
            }
            if model.attention.isEmpty {
                ContentUnavailableView("Nothing needs attention", systemImage: "checkmark.circle",
                                       description: Text("Files that couldn't be saved to Google Drive appear here. Their data stays on this Mac until they are saved."))
            } else {
                List(model.attention) { u in AttentionRow(upload: u) }
                HStack {
                    Spacer()
                    Button("Retry All") { model.retryUploads() }
                }
                .padding()
            }
        }
    }
}

struct AttentionRow: View {
    @EnvironmentObject var model: AppModel
    let upload: PendingUpload

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text(upload.name).bold()
                Spacer()
                Text(ByteFormat.string(upload.size))
            }
            switch upload.state {
            case .needsSpace:
                Text("No connected account has room for this file. It needs \(ByteFormat.string(upload.shortfall)) more space than any single account has available. Files are never split across accounts. Your file is safe on this Mac.")
            case .needsReconnect:
                Text("The account for this file needs you to sign in again. Your file is safe on this Mac.")
            default:
                Text(upload.lastError ?? "The upload failed. Your file is safe on this Mac.")
            }
            HStack {
                Menu("Save to Account…") {
                    ForEach(model.accounts.filter { $0.status == .connected }) { a in
                        let row = model.report?.rows.first { $0.account.id == a.id }
                        Button("\(a.displayName) — \(a.email) (\(ByteFormat.string(row?.available)) available)") {
                            model.chooseAccount(upload, account: a)
                        }
                    }
                }
                .fixedSize()
                Button("Retry") { model.retryUploads() }
                Button("Save a Copy on This Mac…") { model.cancelUpload(upload, saveCopy: true) }
                Button("Discard", role: .destructive) { model.cancelUpload(upload, saveCopy: false) }
            }
            .controlSize(.small)
        }
        .padding(.vertical, 6)
    }
}
