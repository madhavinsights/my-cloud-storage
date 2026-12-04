import SwiftUI
#if canImport(CloudCore)
import CloudCore
#endif

struct SearchView: View {
    @EnvironmentObject var model: AppModel
    @State private var text = ""
    @State private var filters = SearchFilters()
    @State private var accountFilter = ""          // "" = all
    @State private var sizeFilter = SizeFilter.any
    @State private var dateFilter = DateFilter.any
    @State private var ownerFilter = OwnerChoice.any
    @State private var results: [SearchResult] = []
    @State private var coverage: SearchCoverage?
    @State private var selection: SearchResult.ID?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search file and folder names across all accounts", text: $text)
                    .textFieldStyle(.plain).font(.title3)
                    .onSubmit(run)
            }
            .padding(12)
            filterBar.padding(.horizontal, 12).padding(.bottom, 8)
            Divider()
            if let coverage, results.isEmpty, !text.isEmpty {
                ContentUnavailableView(coverage.noMatchesMessage, systemImage: "doc.text.magnifyingglass")
            } else {
                if let note = coverage?.partialNote, !results.isEmpty {
                    Text(note).font(.caption).foregroundStyle(.orange).padding(6)
                }
                Table(results, selection: $selection) {
                    TableColumn("Name") { r in
                        HStack {
                            Image(systemName: r.item.isFolder ? "folder" : "doc")
                            Text(r.item.name)
                            if r.myFilesEntryIds.count > 0 {
                                Image(systemName: "square.stack.3d.up").help("In My Files: " + r.myFilesPaths.joined(separator: ", "))
                            }
                        }
                    }
                    TableColumn("Account") { r in
                        VStack(alignment: .leading) {
                            Text(r.accountNickname)
                            Text(r.accountEmail).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    TableColumn("Path") { r in Text(r.myFilesPaths.first ?? r.drivePath).foregroundStyle(.secondary).help(r.drivePath) }
                    TableColumn("Size") { r in Text(r.item.isFolder ? "—" : ByteFormat.string(r.item.size)) }.width(80)
                    TableColumn("Modified") { r in Text(r.item.modified?.formatted(date: .abbreviated, time: .shortened) ?? "") }.width(150)
                }
                .contextMenu(forSelectionType: SearchResult.ID.self) { ids in
                    if let r = results.first(where: { ids.contains($0.id) }) { actions(for: r) }
                } primaryAction: { ids in
                    if let r = results.first(where: { ids.contains($0.id) }) { model.open(r) }
                }
                if let r = results.first(where: { $0.id == selection }) {
                    HStack {
                        Text(r.item.name).bold().lineLimit(1)
                        Spacer()
                        Button("Open") { model.open(r) }
                        Button("Reveal in Finder") { model.reveal(r) }
                        Button("Open in Google Drive") { model.openInDrive(r) }
                        Menu("More") { actions(for: r) }.fixedSize()
                    }
                    .padding(10)
                }
            }
        }
        .onChange(of: text) { run() }
        .onChange(of: accountFilter) { run() }
        .onChange(of: filters) { run() }
        .onChange(of: sizeFilter) { run() }
        .onChange(of: dateFilter) { run() }
        .onChange(of: ownerFilter) { run() }
        .onChange(of: model.accounts) { run() }
    }

    @ViewBuilder private func actions(for r: SearchResult) -> some View {
        Button("Open") { model.open(r) }
        Button("Reveal in Finder") { model.reveal(r) }
        Button("Open in Google Drive") { model.openInDrive(r) }
        Divider()
        Button("Add to My Files") { model.addToMyFiles(r) }
        Button("Move to Another Account…") { model.requestMove(r) }
        if r.item.isGoogleNative {
            Button("Export a Copy…") { model.exportRequest = ExportRequest(item: r.item) }
        }
    }

    private var filterBar: some View {
        HStack {
            Picker("Account", selection: $accountFilter) {
                Text("All accounts").tag("")
                ForEach(model.accounts) { Text($0.displayName).tag($0.id) }
            }.fixedSize()
            Picker("Type", selection: $filters.category) {
                Text("Any type").tag(FileCategory?.none)
                ForEach(FileCategory.allCases) { Text($0.label).tag(FileCategory?.some($0)) }
            }.fixedSize()
            Picker("Size", selection: $sizeFilter) { ForEach(SizeFilter.allCases) { Text($0.label).tag($0) } }.fixedSize()
            Picker("Modified", selection: $dateFilter) { ForEach(DateFilter.allCases) { Text($0.label).tag($0) } }.fixedSize()
            Picker("Owner", selection: $ownerFilter) { ForEach(OwnerChoice.allCases) { Text($0.label).tag($0) } }.fixedSize()
            Spacer()
        }
        .labelsHidden()
        .controlSize(.small)
    }

    private func run() {
        var f = filters
        f.accountIds = accountFilter.isEmpty ? [] : [accountFilter]
        (f.minSize, f.maxSize) = sizeFilter.range
        f.modifiedAfter = dateFilter.after
        f.owner = ownerFilter.filter
        guard let out = model.search(text, filters: f) else { return }
        results = out.results
        coverage = out.coverage
    }
}

enum SizeFilter: String, CaseIterable, Identifiable {
    case any, small, medium, large, huge
    var id: String { rawValue }
    var label: String {
        switch self {
        case .any: return "Any size"
        case .small: return "Under 10 MB"
        case .medium: return "10 MB – 1 GB"
        case .large: return "1 GB – 10 GB"
        case .huge: return "Over 10 GB"
        }
    }
    var range: (Int64?, Int64?) {
        let mb: Int64 = 1_000_000, gb: Int64 = 1_000_000_000
        switch self {
        case .any: return (nil, nil)
        case .small: return (nil, 10 * mb)
        case .medium: return (10 * mb, gb)
        case .large: return (gb, 10 * gb)
        case .huge: return (10 * gb, nil)
        }
    }
}

enum DateFilter: String, CaseIterable, Identifiable {
    case any, day, week, month, year
    var id: String { rawValue }
    var label: String {
        switch self {
        case .any: return "Any date"
        case .day: return "Last 24 hours"
        case .week: return "Last 7 days"
        case .month: return "Last 30 days"
        case .year: return "Last year"
        }
    }
    var after: Date? {
        let day: TimeInterval = 86_400
        switch self {
        case .any: return nil
        case .day: return Date().addingTimeInterval(-day)
        case .week: return Date().addingTimeInterval(-7 * day)
        case .month: return Date().addingTimeInterval(-30 * day)
        case .year: return Date().addingTimeInterval(-365 * day)
        }
    }
}

enum OwnerChoice: String, CaseIterable, Identifiable {
    case any, me, others
    var id: String { rawValue }
    var label: String {
        switch self {
        case .any: return "Any owner"
        case .me: return "Owned by me"
        case .others: return "Shared with me"
        }
    }
    var filter: OwnerFilter {
        switch self {
        case .any: return .any
        case .me: return .me
        case .others: return .others
        }
    }
}
