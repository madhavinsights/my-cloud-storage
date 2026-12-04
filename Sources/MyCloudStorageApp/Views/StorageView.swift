import SwiftUI
#if canImport(CloudCore)
import CloudCore
#endif

struct StorageView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        ScrollView {
            if let r = model.report {
                VStack(alignment: .leading, spacing: 20) {
                    HStack(spacing: 16) {
                        Stat(title: "Usable today", value: ByteFormat.string(r.usableToday),
                             note: "Free space in accounts that accept automatic uploads, after reserves and pending uploads")
                        Stat(title: "Largest single file that fits", value: ByteFormat.string(r.largestSingleFile),
                             note: "Files are never split across accounts")
                        Stat(title: "In Trash", value: ByteFormat.string(r.trashTotal),
                             note: "Still counts against Google storage until you empty Trash in Google Drive")
                    }
                    GroupBox("Accounts") {
                        Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 8) {
                            GridRow {
                                ForEach(["Account", "Limit", "Used", "Other Google storage", "Free", "Reserved", "Available"], id: \.self) {
                                    Text($0).font(.caption.bold()).foregroundStyle(.secondary)
                                }
                            }
                            ForEach(r.rows) { row in
                                GridRow {
                                    VStack(alignment: .leading) {
                                        Text(row.account.displayName)
                                        Text(row.account.email).font(.caption).foregroundStyle(.secondary)
                                        if let reason = row.ineligibleReason {
                                            Text(reason).font(.caption2).foregroundStyle(.orange)
                                        }
                                    }
                                    Text(row.limit.map { ByteFormat.string($0) } ?? "Unlimited")
                                    VStack(alignment: .leading) {
                                        Text(ByteFormat.string(row.used))
                                        ProgressView(value: row.fractionUsed).tint(row.isNearlyFull ? .orange : .accentColor).frame(width: 90)
                                    }
                                    Text(ByteFormat.string(row.otherGoogle)).help("Gmail and Google Photos use this space; this app can't see or change it.")
                                    Text(ByteFormat.string(row.free))
                                    Text(ByteFormat.string(row.reserved + row.promised))
                                        .help("Your reserve (\(ByteFormat.string(row.reserved))) plus space promised to pending uploads (\(ByteFormat.string(row.promised)))")
                                    Text(ByteFormat.string(row.available)).bold()
                                }
                            }
                        }
                        .padding(6)
                    }
                    HStack(alignment: .top, spacing: 16) {
                        GroupBox("Largest files") {
                            VStack(alignment: .leading, spacing: 4) {
                                ForEach(Array(r.largestFiles.prefix(15).enumerated()), id: \.offset) { _, f in
                                    HStack {
                                        Text(f.item.name).lineLimit(1)
                                        Spacer()
                                        Text(f.account.displayName).font(.caption).foregroundStyle(.secondary)
                                        Text(ByteFormat.string(f.item.size)).monospacedDigit()
                                        Button {
                                            model.moveRequest = MoveRequest(accountId: f.item.accountId, fileId: f.item.fileId, entryId: nil, name: f.item.name)
                                        } label: { Image(systemName: "arrow.left.arrow.right") }
                                            .buttonStyle(.borderless).help("Move to another account")
                                    }
                                }
                            }.frame(maxWidth: .infinity, alignment: .leading).padding(4)
                        }
                        GroupBox("Largest folders") {
                            VStack(alignment: .leading, spacing: 4) {
                                ForEach(r.largestFolders.prefix(15)) { f in
                                    HStack {
                                        Text(f.path).lineLimit(1).help(f.path)
                                        Spacer()
                                        Text(ByteFormat.string(f.size)).monospacedDigit()
                                    }
                                }
                            }.frame(maxWidth: .infinity, alignment: .leading).padding(4)
                        }
                    }
                    GroupBox("Usage by type (files you own)") {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(r.byCategory, id: \.category) { c in
                                HStack { Text(c.category.label); Spacer(); Text(ByteFormat.string(c.bytes)).monospacedDigit() }
                            }
                        }.padding(4)
                    }
                    GroupBox("Space on this Mac") {
                        HStack {
                            Text("Downloaded copies kept on this Mac are separate from Google storage. Use “Remove Download” in Finder to free Mac space without deleting anything from Google Drive.")
                            Spacer()
                            if let b = model.macBytes { Text(ByteFormat.string(b)).bold() }
                            Button("Calculate") { model.calculateMacUsage() }
                        }.padding(4)
                    }
                }
                .padding(20)
            } else {
                ProgressView()
            }
        }
    }
}

private struct Stat: View {
    let title: String, value: String, note: String
    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.caption).foregroundStyle(.secondary)
                Text(value).font(.title.bold()).monospacedDigit()
                Text(note).font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
