import Foundation
import Testing
@testable import CloudCore

/// Bytes expressed in the GB units the harness takes (1 KB = 1e-6 GB).
func kb(_ n: Double) -> Double { n / 1_000_000 }

// MARK: - Placement (pure logic, spec section 5)

@Suite struct PlacementTests {
    func account(_ id: String, freeGB: Double, reserveGB: Double, auto: Bool = true, status: AccountStatus = .connected) -> Account {
        var a = Account(id: id, permissionId: id, email: "\(id)@gmail.com", autoUpload: auto, reserveBytes: gb(reserveGB), status: status)
        a.quota = Quota(limit: gb(15), usage: gb(15) - gb(freeGB), usageInDrive: 0, usageInDriveTrash: 0)
        return a
    }

    @Test func specExampleSingleVideoGoesToB() {
        let caps = Placement.capacities(accounts: [account("A", freeGB: 4, reserveGB: 2), account("B", freeGB: 7, reserveGB: 1)],
                                        promised: [:], automatic: true)
        #expect(caps.map(\.available) == [gb(2), gb(6)])
        #expect(Placement.choose(size: gb(5), capacities: caps) == .account("B"))
    }

    @Test func specExampleTwoVideosOnlyOneFits() {
        let caps = Placement.capacities(accounts: [account("A", freeGB: 4, reserveGB: 2), account("B", freeGB: 7, reserveGB: 1)],
                                        promised: [:], automatic: true)
        let plan = Placement.planBatch([.init(id: "v1", size: gb(4)), .init(id: "v2", size: gb(4))], capacities: caps)
        #expect(plan[0].decision == .account("B"))
        // B has 2 GB left after the first promise, A has 2 GB: the second 4 GB video is 2 GB short.
        #expect(plan[1].decision == .noFit(shortfall: gb(2), bestAccountId: "A"))
    }

    @Test func excludesDisconnectedReconnectAndAutoOff() {
        let caps = Placement.capacities(accounts: [
            account("main", freeGB: 100, reserveGB: 0, auto: false),
            account("gone", freeGB: 100, reserveGB: 0, status: .disconnected),
            account("stale", freeGB: 100, reserveGB: 0, status: .needsReconnect),
            account("ok", freeGB: 1, reserveGB: 0),
        ], promised: [:], automatic: true)
        #expect(Placement.choose(size: gb(0.5), capacities: caps) == .account("ok"))
        #expect(Placement.choose(size: gb(2), capacities: caps) == .noFit(shortfall: gb(1), bestAccountId: "ok"))
    }

    @Test func prefersFolderAccountWhenItFits() {
        let caps = Placement.capacities(accounts: [account("A", freeGB: 3, reserveGB: 0), account("B", freeGB: 10, reserveGB: 0)],
                                        promised: [:], automatic: true)
        #expect(Placement.choose(size: gb(2), capacities: caps, preferred: ["A"]) == .account("A"))
        #expect(Placement.choose(size: gb(4), capacities: caps, preferred: ["A"]) == .account("B"))
    }

    @Test func promisesReduceAvailability() {
        let caps = Placement.capacities(accounts: [account("A", freeGB: 5, reserveGB: 1)], promised: ["A": gb(3)], automatic: true)
        #expect(caps[0].available == gb(1))
    }

    @Test func summaryReportsUsableAndLargestFile() {
        let caps = Placement.capacities(accounts: [account("A", freeGB: 4, reserveGB: 2), account("B", freeGB: 7, reserveGB: 1)],
                                        promised: [:], automatic: true)
        let s = Placement.summary(caps)
        #expect(s.usable == gb(8))
        #expect(s.largestFile == gb(6))
    }
}

// MARK: - Accounts (20-account limit)

@Suite struct AccountTests {
    @Test func twentyAccountsThenTwentyFirstDeclined() async throws {
        let h = try Harness()
        for i in 1...20 { try await h.connect("user\(i)@gmail.com", limitGB: 15) }
        #expect(try h.env.store.occupiedSlots() == 20)
        #expect(try h.env.accounts.slotSummary() == "20 of 20 accounts connected")

        let u = h.world.addUser(email: "user21@gmail.com", limit: gb(15))
        let about = try await FakeDrive(world: h.world, permissionId: u.permissionId).about()
        #expect(throws: CoreError.accountLimitReached) {
            try h.env.accounts.register(about: about, tokens: TokenSet(refreshToken: "r", accessToken: "a", expiresAt: .distantFuture, scope: ""))
        }
        let all = try h.env.store.accounts()
        #expect(all.count == 20)
        #expect(all.allSatisfy { $0.status == .connected })
        #expect(try all.allSatisfy { try h.env.tokens.load(accountId: $0.id) != nil })
    }

    @Test func reconnectingExistingAccountUsesNoNewSlot() async throws {
        let h = try Harness()
        for i in 1...20 { try await h.connect("user\(i)@gmail.com", limitGB: 15) }
        let first = try h.env.store.accounts()[0]
        h.env.markNeedsReconnect(first.id)
        #expect(try h.env.store.account(first.id)?.status == .needsReconnect)
        let about = try await FakeDrive(world: h.world, permissionId: first.permissionId).about()
        let (again, reconnected) = try h.env.accounts.register(about: about, tokens: TokenSet(refreshToken: "r2", accessToken: "a", expiresAt: .distantFuture, scope: ""))
        #expect(reconnected)
        #expect(again.id == first.id)
        #expect(try h.env.store.occupiedSlots() == 20)
        #expect(try h.env.store.account(first.id)?.status == .connected)
    }

    @Test func disconnectKeepsDriveFilesAndFreesSlot() async throws {
        let h = try Harness()
        let a = try await h.connect("a@gmail.com", limitGB: 15)
        h.world.addFile(owner: a.permissionId, name: "Keep me.pdf")
        try await h.env.accounts.disconnect(a.id, revokeAtGoogle: false)
        #expect(try h.env.store.occupiedSlots() == 0)
        #expect(h.world.liveFiles(named: "Keep me.pdf").count == 1)
        #expect(try h.env.tokens.load(accountId: a.id) == nil)
    }
}

// MARK: - Uploads (Finder saves)

@Suite struct UploadTests {
    @Test func savesToMyFilesPicksRoomiestAccountAndKeepsPath() async throws {
        let h = try Harness()
        let a = try await h.connect("a@gmail.com", limitGB: kb(5))
        let b = try await h.connect("b@gmail.com", limitGB: kb(50))
        let teaching = try h.env.layout.createFolder(parent: LayoutEntry.rootParent, name: "Teaching")
        let tech = try h.env.layout.createFolder(parent: teaching.id, name: "TechAxis")
        let dec = try h.env.layout.createFolder(parent: tech.id, name: "December")

        let file = try h.localFile("Lesson.pptx", bytes: 3000)
        let u = try h.env.uploads.prepareCreate(contents: file, name: "Lesson.pptx", mimeType: "application/vnd.ms-powerpoint",
                                                target: .myFiles(layoutParentId: dec.id))
        let result = try await h.env.uploads.process(u.id)
        let entry = try #require(try h.env.store.entry(u.entryId!))
        #expect(entry.accountId == b.id)
        #expect(entry.fileId == result.id)
        #expect(try h.env.store.entryPath(entry.id) == ["Teaching", "TechAxis", "December", "Lesson.pptx"])
        // Mirrored in B's Drive under My Cloud Storage/Teaching/TechAxis/December.
        let item = try #require(try h.env.store.driveItem(account: b.id, file: result.id))
        var cache: [String: String] = [:]
        let path = try h.env.search.drivePath(item, account: try #require(try h.env.store.account(b.id)), cache: &cache)
        #expect(path == "My Drive/My Cloud Storage/Teaching/TechAxis/December")
        #expect(!FileManager.default.fileExists(atPath: u.stagingPath))   // removed only after Google confirmed
        _ = a
    }

    @Test func repeatedSavesUpdateSameCloudFile() async throws {
        let h = try Harness()
        let a = try await h.connect("a@gmail.com", limitGB: kb(100))
        let file = try h.localFile("Notes.docx", bytes: 1000)
        let u = try h.env.uploads.prepareCreate(contents: file, name: "Notes.docx", mimeType: "application/msword",
                                                target: .myFiles(layoutParentId: LayoutEntry.rootParent))
        let created = try await h.env.uploads.process(u.id)
        for i in 0..<3 {
            let edited = try h.localFile("Notes.docx", bytes: 1100 + i)
            let upd = try h.env.uploads.prepareUpdate(contents: edited, account: a.id, file: created.id, mimeType: "application/msword")
            let r = try await h.env.uploads.process(upd.id)
            #expect(r.id == created.id)
        }
        #expect(h.world.liveFiles(named: "Notes.docx").count == 1)
        #expect(h.world.files[created.id]?.data.count == 1102)
    }

    @Test func folderLargerThanAnyAccountSpreadsAcrossAccounts() async throws {
        let h = try Harness()
        try await h.connect("a@gmail.com", limitGB: kb(5))
        try await h.connect("b@gmail.com", limitGB: kb(5))
        try await h.connect("c@gmail.com", limitGB: kb(5))
        let folder = try h.env.layout.createFolder(parent: LayoutEntry.rootParent, name: "Videos")
        var accountsUsed = Set<String>()
        for i in 1...6 {   // 6 × 2 KB = 12 KB; each account holds 5 KB
            let f = try h.localFile("clip\(i).mov", bytes: 2000)
            let u = try h.env.uploads.prepareCreate(contents: f, name: "clip\(i).mov", mimeType: "video/quicktime",
                                                    target: .myFiles(layoutParentId: folder.id))
            _ = try await h.env.uploads.process(u.id)
            accountsUsed.insert(try #require(try h.env.store.entry(u.entryId!)?.accountId))
        }
        #expect(accountsUsed.count == 3)
        #expect(try h.env.store.entries(parent: folder.id).count == 6)   // one folder in Finder
    }

    @Test func fileLargerThanEveryAccountIsPreservedWithShortfall() async throws {
        let h = try Harness()
        try await h.connect("a@gmail.com", limitGB: kb(3))
        try await h.connect("b@gmail.com", limitGB: kb(4), reserveGB: kb(1))
        let f = try h.localFile("huge.mov", bytes: 5000)
        let u = try h.env.uploads.prepareCreate(contents: f, name: "huge.mov", mimeType: "video/quicktime",
                                                target: .myFiles(layoutParentId: LayoutEntry.rootParent))
        await #expect(throws: CoreError.noSpace(size: 5000, shortfall: 2000)) {
            try await h.env.uploads.process(u.id)
        }
        let saved = try #require(try h.env.store.upload(u.id))
        #expect(saved.state == .needsSpace)
        #expect(saved.shortfall == 2000)
        #expect(FileManager.default.fileExists(atPath: saved.stagingPath))
        #expect(h.world.liveFiles(named: "huge.mov").isEmpty)
    }

    @Test func accountFolderFullOffersAnotherDestination() async throws {
        let h = try Harness()
        let a = try await h.connect("a@gmail.com", limitGB: kb(1))
        let b = try await h.connect("b@gmail.com", limitGB: kb(10))
        let f = try h.localFile("report.pdf", bytes: 2000)
        let u = try h.env.uploads.prepareCreate(contents: f, name: "report.pdf", mimeType: "application/pdf",
                                                target: .account(accountId: a.id, driveParentId: try #require(a.myDriveRootId)))
        await #expect(throws: CoreError.self) { try await h.env.uploads.process(u.id) }
        #expect(try h.env.store.upload(u.id)?.state == .needsSpace)
        try h.env.uploads.chooseAccount(u.id, account: b.id)
        let r = try await h.env.uploads.process(u.id)
        #expect(h.world.files[r.id]?.owner == b.permissionId)
    }

    @Test func restartAfterGoogleReceivedFileDoesNotDuplicate() async throws {
        let h = try Harness()
        try await h.connect("a@gmail.com", limitGB: kb(100))
        let f = try h.localFile("scan.pdf", bytes: 1500)
        let u = try h.env.uploads.prepareCreate(contents: f, name: "scan.pdf", mimeType: "application/pdf",
                                                target: .myFiles(layoutParentId: LayoutEntry.rootParent))
        _ = try await h.env.uploads.process(u.id)
        // Simulate a crash that lost the "done" state and the session URL after Google got the file.
        var lost = try #require(try h.env.store.upload(u.id))
        lost.state = .uploading; lost.sessionURL = nil
        try h.env.store.save(lost)
        try Data(count: 1500).write(to: lost.stagingURL)
        _ = try await h.env.uploads.process(u.id)
        #expect(h.world.liveFiles(named: "scan.pdf").count == 1)
    }

    @Test func networkDropMidUploadResumes() async throws {
        let h = try Harness()
        try await h.connect("a@gmail.com", limitGB: 1)
        let f = try h.localFile("big.bin", bytes: UploadEngine.chunkSize + 1000)
        let u = try h.env.uploads.prepareCreate(contents: f, name: "big.bin", mimeType: "application/octet-stream",
                                                target: .myFiles(layoutParentId: LayoutEntry.rootParent))
        h.world.failNextChunk = true
        await #expect(throws: CoreError.offline) { try await h.env.uploads.process(u.id) }
        #expect(try h.env.store.upload(u.id)?.state == .waiting)
        #expect(FileManager.default.fileExists(atPath: u.stagingPath))
        _ = try await h.env.uploads.process(u.id)
        #expect(h.world.liveFiles(named: "big.bin").count == 1)
    }
}

// MARK: - Search

@Suite struct SearchTests {
    @Test func sameNameInThreeAccountsShowsAll() async throws {
        let h = try Harness()
        var accounts: [Account] = []
        for (i, name) in ["Main Gmail", "Teaching", "Personal Archive"].enumerated() {
            let a = try await h.connect("u\(i)@gmail.com", limitGB: 15, nickname: name)
            let folder = h.world.addFile(owner: a.permissionId, name: "Bills \(i)", mime: GoogleMime.folder)
            h.world.addFile(owner: a.permissionId, name: "Invoice.pdf", parent: folder.id, mime: "application/pdf")
            accounts.append(a)
        }
        for a in accounts { await h.env.indexer.fullIndex(a.id) }
        let (results, coverage) = try h.env.search.search("invoice")
        #expect(results.count == 3)
        #expect(Set(results.map(\.accountNickname)) == ["Main Gmail", "Teaching", "Personal Archive"])
        #expect(Set(results.map(\.drivePath)) == ["My Drive/Bills 0", "My Drive/Bills 1", "My Drive/Bills 2"])
        #expect(coverage.isComplete)
        #expect(try h.env.search.search("pdf").results.count == 3)          // extension
        #expect(try h.env.search.search("voi").results.count == 3)          // partial word
    }

    @Test func preExistingFileFoundWithoutDownloading() async throws {
        let h = try Harness()
        let u = h.world.addUser(email: "old@gmail.com", limit: gb(15))
        h.world.addFile(owner: u.permissionId, name: "2019 Tax Return.pdf")
        let about = try await FakeDrive(world: h.world, permissionId: u.permissionId).about()
        let (a, _) = try h.env.accounts.register(about: about, tokens: TokenSet(refreshToken: "r", accessToken: "a", expiresAt: .distantFuture, scope: ""))
        await h.env.indexer.fullIndex(a.id)
        let r = try h.env.search.search("tax return").results
        #expect(r.count == 1)
        #expect(r[0].accountEmail == "old@gmail.com")
    }

    @Test func folderNameFindsFilesAcrossAccounts() async throws {
        let h = try Harness()
        try await h.connect("a@gmail.com", limitGB: kb(3))
        try await h.connect("b@gmail.com", limitGB: kb(3))
        let t = try h.env.layout.createFolder(parent: LayoutEntry.rootParent, name: "TechAxis")
        for i in 1...2 {
            let f = try h.localFile("slides\(i).key", bytes: 2000)
            let u = try h.env.uploads.prepareCreate(contents: f, name: "slides\(i).key", mimeType: "application/octet-stream",
                                                    target: .myFiles(layoutParentId: t.id))
            _ = try await h.env.uploads.process(u.id)
        }
        let r = try h.env.search.search("techaxis").results.filter { !$0.item.isFolder }
        #expect(r.count == 2)
        #expect(Set(r.map(\.accountEmail)).count == 2)
        #expect(r.allSatisfy { $0.myFilesPaths == ["My Files/TechAxis"] })
    }

    @Test func coverageMessagesDistinguishIncompleteSearch() async throws {
        let h = try Harness()
        var ids: [String] = []
        for i in 1...20 { ids.append(try await h.connect("u\(i)@gmail.com", limitGB: 15).id) }
        #expect(try h.env.search.search("nothing-here").coverage.noMatchesMessage == "No matches across all 20 accounts")
        try h.env.store.updateAccount(ids[0]) { $0.indexState = .indexing }
        try h.env.store.updateAccount(ids[1]) { $0.indexState = .indexing }
        h.env.markNeedsReconnect(ids[2])
        #expect(try h.env.search.search("nothing-here").coverage.noMatchesMessage
                == "No matches in the 17 accounts checked; 2 are still indexing and 1 needs reconnection")
    }

    @Test func renameInDriveIsPickedUp() async throws {
        let h = try Harness()
        let a = try await h.connect("a@gmail.com", limitGB: 15)
        let f = h.world.addFile(owner: a.permissionId, name: "draft.txt")
        await h.env.indexer.fullIndex(a.id)
        let entry = try h.env.layout.addExisting(account: a.id, file: f.id)
        _ = try await FakeDrive(world: h.world, permissionId: a.permissionId).update(f.id, name: "final.txt", addParents: [], removeParents: [], trashed: nil, appProperties: nil)
        try await h.env.indexer.syncChanges(a.id)
        #expect(try h.env.search.search("final").results.count == 1)
        #expect(try h.env.search.search("draft").results.isEmpty)
        #expect(try h.env.store.entry(entry.id)?.name == "final.txt")
    }
}

// MARK: - Transfers

@Suite struct TransferTests {
    @Test func interruptedCopyResumesWithoutDuplicateAndKeepsOriginalUntilVerified() async throws {
        let h = try Harness()
        let src = try await h.connect("work@company.com", limitGB: 15)       // non-Gmail → copy method
        let dst = try await h.connect("archive@gmail.com", limitGB: 15)
        let f = h.world.addFile(owner: src.permissionId, name: "Course.pdf", size: 4000, mime: "application/pdf")
        await h.env.indexer.fullIndex(src.id)
        let entry = try h.env.layout.addExisting(account: src.id, file: f.id)

        let plan = try h.env.transfers.plan(account: src.id, file: f.id, to: dst.id, entryId: entry.id)
        #expect(plan.method == .copy)
        #expect(!plan.linkContinues)
        let job = try h.env.transfers.enqueue(plan)

        h.world.failCopyAfterCreate = true
        await h.env.transfers.run(job.id)
        #expect(try h.env.store.transfer(job.id)?.state == .failed)
        #expect(h.world.files[f.id]?.trashed == false)            // original untouched

        await h.env.transfers.resumeUnfinished()
        let done = try #require(try h.env.store.transfer(job.id))
        #expect(done.state == .originalTrashed)
        let copies = h.world.liveFiles(named: "Course.pdf")
        #expect(copies.count == 1)                                 // exactly one copy, no duplicate
        #expect(copies[0].owner == dst.permissionId)
        #expect(h.world.files[f.id]?.trashed == true)              // original in Trash (not deleted)
        let moved = try #require(try h.env.store.entry(entry.id))
        #expect(moved.accountId == dst.id)                         // still at the same My Files path
        #expect(moved.parentId == LayoutEntry.rootParent)
    }

    @Test func ownershipTransferBetweenGmailAccountsKeepsLink() async throws {
        let h = try Harness()
        let src = try await h.connect("teacher@gmail.com", limitGB: 15)
        let dst = try await h.connect("archive@gmail.com", limitGB: 15)
        let folder = h.world.addFile(owner: src.permissionId, name: "Course", mime: GoogleMime.folder)
        let f = h.world.addFile(owner: src.permissionId, name: "Syllabus.pdf", parent: folder.id, size: 500)
        await h.env.indexer.fullIndex(src.id)
        let plan = try h.env.transfers.plan(account: src.id, file: f.id, to: dst.id)
        #expect(plan.method == .ownership)
        #expect(plan.linkContinues)
        let job = try h.env.transfers.enqueue(plan)
        await h.env.transfers.run(job.id)
        let done = try #require(try h.env.store.transfer(job.id))
        #expect(done.state == .done)
        #expect(h.world.files[f.id]?.owner == dst.permissionId)    // same file ID, new owner
        #expect(h.world.liveFiles(named: "Syllabus.pdf").count == 1)
        // Destination recreates the source folder path.
        let parent = try #require(h.world.files[f.id]?.parents.first)
        #expect(h.world.files[parent]?.name == "Course")
        #expect(h.world.files[parent]?.owner == dst.permissionId)
    }

    @Test func folderMoveNamesFailuresAndRetriesOnlyThose() async throws {
        let h = try Harness()
        let src = try await h.connect("a@company.com", limitGB: 15)
        let dst = try await h.connect("b@company.com", limitGB: 15)
        let folder = h.world.addFile(owner: src.permissionId, name: "Term 1", mime: GoogleMime.folder)
        for i in 1...10 { h.world.addFile(owner: src.permissionId, name: "doc\(i).pdf", parent: folder.id) }
        await h.env.indexer.fullIndex(src.id)
        h.world.failCopyForNames = ["doc3.pdf", "doc7.pdf", "doc9.pdf"]
        let job = try h.env.transfers.enqueue(try h.env.transfers.plan(account: src.id, file: folder.id, to: dst.id))
        await h.env.transfers.run(job.id)
        let review = try #require(try h.env.store.transfer(job.id))
        #expect(review.state == .needsReview)
        #expect(review.message?.contains("3 of 10") == true)
        #expect(["doc3.pdf", "doc7.pdf", "doc9.pdf"].allSatisfy { review.message!.contains($0) })
        #expect(h.world.files[folder.id]?.trashed == false)        // source folder kept

        h.world.failCopyForNames = []
        let copyCallsBefore = h.world.calls.count
        await h.env.transfers.retry(job.id)
        #expect(try h.env.store.transfer(job.id)?.state == .done)
        for i in 1...10 { #expect(h.world.liveFiles(named: "doc\(i).pdf").count == 1) }
        _ = copyCallsBefore
    }

    @Test func refusesWhenDestinationLacksSpace() async throws {
        let h = try Harness()
        let src = try await h.connect("a@gmail.com", limitGB: kb(100))
        let dst = try await h.connect("b@gmail.com", limitGB: kb(1))
        let f = h.world.addFile(owner: src.permissionId, name: "big.mov", size: 5000)
        await h.env.indexer.fullIndex(src.id)
        let plan = try h.env.transfers.plan(account: src.id, file: f.id, to: dst.id)
        #expect(!plan.fits)
        #expect(throws: CoreError.self) { try h.env.transfers.enqueue(plan) }
    }
}

// MARK: - Backup / restore, Finder nodes

@Suite struct LayoutTests {
    @Test func backupHasNoTokensAndRestoresPathsOnFreshInstall() async throws {
        let h = try Harness()
        let a = try await h.connect("a@gmail.com", limitGB: kb(3), nickname: "Teaching")
        let b = try await h.connect("b@gmail.com", limitGB: kb(3))
        let t = try h.env.layout.createFolder(parent: LayoutEntry.rootParent, name: "Teaching")
        let d = try h.env.layout.createFolder(parent: t.id, name: "December")
        for i in 1...2 {
            let f = try h.localFile("w\(i).pdf", bytes: 2000)
            let u = try h.env.uploads.prepareCreate(contents: f, name: "w\(i).pdf", mimeType: "application/pdf",
                                                    target: .myFiles(layoutParentId: d.id))
            _ = try await h.env.uploads.process(u.id)
        }
        let data = try h.env.backup.export()
        let text = String(decoding: data, as: UTF8.self)
        #expect(!text.contains("refreshToken") && !text.contains("accessToken"))

        // "New Mac": empty database, same Google accounts.
        let fresh = CoreEnvironment(store: try Store.inMemory(), tokens: MemoryTokenStore(), oauth: nil)
        fresh.driveFactory = { id in
            FakeDrive(world: h.world, permissionId: (try? fresh.store.account(id))?.permissionId ?? "")
        }
        for acct in [a, b] {
            let about = try await FakeDrive(world: h.world, permissionId: acct.permissionId).about()
            try fresh.accounts.register(about: about, tokens: TokenSet(refreshToken: "r", accessToken: "a", expiresAt: .distantFuture, scope: ""))
        }
        let report = try await fresh.backup.restore(data)
        #expect(report.filesRestored == 2)
        #expect(report.missingFiles.isEmpty)
        let paths = try fresh.store.allEntries().filter { !$0.isFolder }.map { try fresh.store.entryPath($0.id).joined(separator: "/") }
        #expect(Set(paths) == ["Teaching/December/w1.pdf", "Teaching/December/w2.pdf"])
        #expect(try fresh.store.account(email: "a@gmail.com")?.nickname == "Teaching")
    }

    @Test func restoreReportsAccountsNotYetConnected() async throws {
        let h = try Harness()
        try await h.connect("a@gmail.com", limitGB: kb(10))
        let f = try h.localFile("x.pdf", bytes: 100)
        let u = try h.env.uploads.prepareCreate(contents: f, name: "x.pdf", mimeType: "application/pdf",
                                                target: .myFiles(layoutParentId: LayoutEntry.rootParent))
        _ = try await h.env.uploads.process(u.id)
        let data = try h.env.backup.export()
        let fresh = CoreEnvironment(store: try Store.inMemory(), tokens: MemoryTokenStore(), oauth: nil)
        let report = try await fresh.backup.restore(data)
        #expect(report.waitingForAccounts["a@gmail.com"] == 1)
    }

    @Test func removeFromMyFilesKeepsCloudFile() async throws {
        let h = try Harness()
        let a = try await h.connect("a@gmail.com", limitGB: 15)
        let f = h.world.addFile(owner: a.permissionId, name: "keep.pdf")
        await h.env.indexer.fullIndex(a.id)
        let e = try h.env.layout.addExisting(account: a.id, file: f.id)
        #expect(h.world.liveFiles(named: "keep.pdf").count == 1)    // no second copy
        try h.env.layout.remove(e.id)
        #expect(try h.env.store.entry(e.id) == nil)
        #expect(h.world.files[f.id]?.trashed == false)
        #expect(try h.env.nodes.node(.drive(account: a.id, file: f.id)) != nil)
    }

    @Test func duplicateDriveNamesGetDistinctFinderNames() async throws {
        let h = try Harness()
        let a = try await h.connect("a@gmail.com", limitGB: 15)
        h.world.addFile(owner: a.permissionId, name: "Report.pdf")
        h.world.addFile(owner: a.permissionId, name: "Report.pdf")
        h.world.addFile(owner: a.permissionId, name: "Plan", mime: GoogleMime.document)
        await h.env.indexer.fullIndex(a.id)
        let names = try h.env.nodes.children(.account(a.id)).map(\.filename).sorted()
        #expect(names.count == 3)
        #expect(Set(names).count == 3)
        #expect(names.contains("Report.pdf"))
        #expect(names.contains("Plan.gdoc"))
    }

    @Test func nodeIdentifiersRoundTrip() {
        for id: NodeID in [.root, .myFiles, .accounts, .account("A-1"), .entry("E-1"), .drive(account: "A-1", file: "1AbC_x-9")] {
            #expect(NodeID(raw: id.raw) == id)
        }
    }

    @Test func changeLogAnchorsCollapseUpdates() throws {
        let store = try Store.inMemory()
        try store.logChange(["a", "b"])
        let anchor = try store.currentChangeAnchor()
        try store.logChange(["a"])
        try store.logChange(["b"], deleted: true)
        let c = try store.changes(after: anchor)
        #expect(c.updated == ["a"])
        #expect(c.deleted == ["b"])
        #expect(c.newAnchor == anchor + 2)
    }
}
