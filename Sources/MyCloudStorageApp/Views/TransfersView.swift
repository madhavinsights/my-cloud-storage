import SwiftUI
#if canImport(CloudCore)
import CloudCore
#endif

struct TransfersView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        if model.transfers.isEmpty {
            ContentUnavailableView("No transfers", systemImage: "arrow.left.arrow.right",
                                   description: Text("To move a file to another account, use “Move Storage Account” in Finder, or Search and choose “Move to Another Account”."))
        } else {
            List {
                ForEach(model.transfers) { job in
                    TransferRow(job: job, children: model.childTransfers[job.id] ?? [])
                }
            }
        }
    }
}

struct TransferRow: View {
    @EnvironmentObject var model: AppModel
    let job: TransferJob
    let children: [TransferJob]

    private func account(_ id: String) -> Account? { model.accounts.first { $0.id == id } }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: job.isFolder ? "folder" : "doc")
                Text(job.name).bold()
                Spacer()
                Text(job.method == .ownership ? "Ownership transfer" : "Copy, then Trash original")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text("From \(label(job.sourceAccountId)) to \(label(job.destAccountId))").font(.callout)
            HStack(spacing: 14) {
                Check("Transfer verified", on: [.verified, .originalTrashed, .done].contains(job.state))
                Check("Original in Trash", on: job.step == .trashed || job.state == .originalTrashed || (job.method == .ownership && job.state == .done))
                Check("Storage recovered", on: job.storageRecovered)
            }
            if let msg = job.message { Text(msg).font(.caption).foregroundStyle(job.state == .failed || job.state == .needsReview ? .orange : .secondary) }
            if job.isFolder && !children.isEmpty {
                let failed = children.filter { $0.state == .failed || $0.state == .needsReview }
                Text("\(children.filter { $0.state.isFinished && $0.state != .cancelled }.count) of \(children.count) items done")
                    .font(.caption)
                if !failed.isEmpty {
                    DisclosureGroup("\(failed.count) item(s) failed") {
                        ForEach(failed) { c in
                            Text("\(c.name): \(c.message ?? c.state.rawValue)").font(.caption)
                        }
                    }
                }
            }
            HStack {
                switch job.state {
                case .awaitingConfirmation:
                    Button("Start Transfer") { model.confirm(job) }.buttonStyle(.borderedProminent)
                    Button("Cancel") { model.cancel(job) }
                case .failed, .needsReview:
                    Button(job.isFolder ? "Retry Failed Items" : "Retry") { model.retry(job) }
                    Button("Cancel") { model.cancel(job) }
                case .queued, .running:
                    ProgressView().controlSize(.small)
                    Text(job.step.rawValue).font(.caption).foregroundStyle(.secondary)
                    Button("Cancel") { model.cancel(job) }
                case .originalTrashed, .done, .cancelled, .verified:
                    Button("Remove from List") { model.forget(job) }
                }
            }
        }
        .padding(.vertical, 6)
    }

    private func label(_ id: String) -> String {
        guard let a = account(id) else { return "a disconnected account" }
        return a.nickname.isEmpty ? a.email : "\(a.nickname) (\(a.email))"
    }
}

private struct Check: View {
    let title: String, on: Bool
    init(_ title: String, on: Bool) { self.title = title; self.on = on }
    var body: some View {
        Label(title, systemImage: on ? "checkmark.circle.fill" : "circle")
            .foregroundStyle(on ? .green : .secondary).font(.caption)
    }
}

/// Plans a move to another account, shows both email addresses and what will happen, then queues it.
struct MoveSheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let request: MoveRequest
    @State private var destination = ""

    var body: some View {
        let source = model.accounts.first { $0.id == request.accountId }
        let planResult = destination.isEmpty ? nil : model.plan(request, to: destination)
        VStack(alignment: .leading, spacing: 14) {
            Text("Move “\(request.name)” to another account").font(.title2.bold())
            Text("This changes which Google account stores the file. Its place in My Files stays the same.")
                .foregroundStyle(.secondary)
            LabeledContent("From") { Text(source.map { "\($0.displayName) — \($0.email)" } ?? "Unknown account") }
            Picker("To", selection: $destination) {
                Text("Choose an account").tag("")
                ForEach(model.accounts.filter { $0.id != request.accountId && $0.status == .connected }) { a in
                    Text("\(a.displayName) — \(a.email)").tag(a.id)
                }
            }
            if let planResult {
                switch planResult {
                case .success(let plan):
                    GroupBox {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("\(plan.fileCount) item(s), \(ByteFormat.string(plan.totalSize))")
                            Text(plan.method == .ownership
                                 ? "Google will transfer ownership. \(plan.dest.email) must accept the request; the app accepts it automatically because both accounts are connected. Links keep working."
                                 : "The file will be copied to \(plan.dest.email), checked (owner, folder, type, size and checksum), and only then the original moves to Trash in \(plan.source.email). **Shared links will change.** Trash is never emptied automatically.")
                            ForEach(plan.notes, id: \.self) { Text("• " + $0).font(.callout) }
                            Text("Available in \(plan.dest.displayName): \(ByteFormat.string(plan.destAvailable))")
                                .foregroundStyle(plan.fits ? Color.secondary : Color.orange)
                            if !plan.fits {
                                Text("Not enough space: \(ByteFormat.string(plan.totalSize - plan.destAvailable)) short.").foregroundStyle(.orange)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    HStack {
                        Spacer()
                        Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                        Button("Move to \(plan.dest.email)") { model.startMove(plan); dismiss() }
                            .buttonStyle(.borderedProminent).disabled(!plan.fits)
                    }
                case .failure(let error):
                    Text(error.localizedDescription).foregroundStyle(.orange)
                    HStack { Spacer(); Button("Close") { dismiss() } }
                }
            } else {
                HStack { Spacer(); Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction) }
            }
        }
        .padding(24)
        .frame(width: 560)
    }
}

struct ExportSheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let item: DriveItem

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Export “\(item.name)”").font(.title2.bold())
            Text("Google Docs, Sheets and Slides live in Google Drive and open in your browser. Exporting saves a separate copy on this Mac; the original stays in Drive.")
                .foregroundStyle(.secondary)
            ForEach(GoogleMime.exportFormats(for: item.mimeType), id: \.self) { f in
                Button("Export as \(f.label) (.\(f.fileExtension))…") { dismiss(); model.export(item, as: f) }
            }
            HStack { Spacer(); Button("Cancel", role: .cancel) { dismiss() } }
        }
        .padding(24)
        .frame(width: 460)
    }
}
