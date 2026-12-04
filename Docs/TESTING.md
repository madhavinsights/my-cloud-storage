# Testing report

Status as of 3 December 2026. This section is a plain statement of what has and has not been checked.

## 1. Tested with real Google accounts

**None.** No part of this build has been run against real Google accounts yet. Running it requires full Xcode, a signing team and a Google OAuth client, and none of these were available where it was written. The real-account checklist in section 4 is the next step.

## 2. Tested with simulated accounts (automated)

`swift test` runs 31 tests against `FakeDrive`, an in-memory Google Drive. FakeDrive models quotas, owners, folders, appProperties, resumable uploads (including interruptions), the changes feed, ownership requests, copies, MD5 checksums and Trash. All 31 pass.

| Suite | Test | Spec requirement |
|---|---|---|
| Placement | specExampleSingleVideoGoesToB | Spec example: 5 GB file goes to B |
| Placement | specExampleTwoVideosOnlyOneFits | Spec example: two 4 GB files, only one fits |
| Placement | excludesDisconnectedReconnectAndAutoOff | Exclude disconnected, needs-reconnect, auto-upload-off accounts |
| Placement | prefersFolderAccountWhenItFits | Prefer the account that already holds the folder |
| Placement | promisesReduceAvailability | Subtract space promised to pending uploads |
| Placement | summaryReportsUsableAndLargestFile | Usable today and largest single file |
| Account | twentyAccountsThenTwentyFirstDeclined | **20-account test**: 20 connect, 21st declined, "N of 20" |
| Account | reconnectingExistingAccountUsesNoNewSlot | Reconnect does not use a slot |
| Account | disconnectKeepsDriveFilesAndFreesSlot | Disconnect preserves Drive files |
| Upload | savesToMyFilesPicksRoomiestAccountAndKeepsPath | My Files placement plus Drive mirror path |
| Upload | repeatedSavesUpdateSameCloudFile | No duplicates from repeated saves |
| Upload | folderLargerThanAnyAccountSpreadsAcrossAccounts | Files spread across accounts and are never split |
| Upload | fileLargerThanEveryAccountIsPreservedWithShortfall | Preserve the file and report the exact shortfall |
| Upload | accountFolderFullOffersAnotherDestination | Account folder full: choose another account |
| Upload | restartAfterGoogleReceivedFileDoesNotDuplicate | After a restart, check whether Google already has the file |
| Upload | networkDropMidUploadResumes | Wi-Fi drop mid-upload resumes the session |
| Search | sameNameInThreeAccountsShowsAll | Same name in three accounts: all shown with account details |
| Search | preExistingFileFoundWithoutDownloading | Metadata index; no download |
| Search | folderNameFindsFilesAcrossAccounts | Folder-name search |
| Search | coverageMessagesDistinguishIncompleteSearch | "No matches across all…" vs. "…17 accounts checked; 2 indexing, 1 reconnect" |
| Search | renameInDriveIsPickedUp | Remote rename, move and delete reach the index |
| Transfer | interruptedCopyResumesWithoutDuplicateAndKeepsOriginalUntilVerified | Interrupted copy: no duplicate, original kept until verified |
| Transfer | ownershipTransferBetweenGmailAccountsKeepsLink | Ownership request and acceptance, both verified |
| Transfer | folderMoveNamesFailuresAndRetriesOnlyThose | Folder failures listed by name; retry only those |
| Transfer | refusesWhenDestinationLacksSpace | Destination space check |
| Layout | backupHasNoTokensAndRestoresPathsOnFreshInstall | Versioned backup with no tokens; restore on a fresh install |
| Layout | restoreReportsAccountsNotYetConnected | Restore lists accounts not yet connected |
| Layout | removeFromMyFilesKeepsCloudFile | "Remove from My Files" keeps the cloud file |
| Layout | duplicateDriveNamesGetDistinctFinderNames | Same-name Drive files get distinct Finder names |
| Layout | nodeIdentifiersRoundTrip | Stable Finder item identifiers |
| Layout | changeLogAnchorsCollapseUpdates | Finder change enumeration anchors |

## 3. Compile-checked only

These compile against the macOS 15+ SDK but have not run:

- The File Provider extension (`swift build`).
- The SwiftUI app. It was type-checked and linked with the Command Line Tools after a mechanical `@State` substitution, because that toolchain lacks the SwiftUI macro plugin. Xcode builds the sources as written.
- Info.plists and entitlements (`plutil -lint`), and the Xcode project (`plutil -lint` plus a check that every object reference resolves).

## 4. Unverified (needs a Mac with Xcode, signing and real Google accounts)

Everything that depends on macOS or Google at runtime:

- Opening the project in Xcode, building, and signing the app with the embedded extension.
- Finder: the location appears; enumeration, on-demand download, upload progress, Remove Download and Keep Downloaded, the right-click actions and their activation rules, the warning badge decoration, and the Open and Save windows in other apps.
- Google sign-in: loopback redirect, consent, the granted-scope check, refresh, invalid_grant leading to reconnect, revoke on disconnect.
- The real Drive API: resumable uploads above 16 MiB, Google-native export, the changes feed, ownership transfer rules (they differ between Gmail and Workspace accounts), `pendingOwner` acceptance, and rate-limit backoff.
- Sleep and wake, Wi-Fi loss, a full local disk, and concurrent use of the database by the app and the extension.
- Conflict copies created by Finder-side edits.
- Performance with 20 accounts and large indexes (more than 100,000 items).

## 5. First milestone workflow (manual, real accounts)

Run this with 2 or 3 real accounts before anything else. It covers the build priorities: a reliable Finder folder, safe saves, complete filename search and verified transfers.

1. Build and run. Connect account A and account B. Check that Finder shows My Cloud Storage › My Files and Accounts › A, B.
2. Set A's reserve so its available space is smaller than B's. Drag a file larger than A's available space into My Files. Expect: it uploads to B, Finder shows progress, and it appears under My Cloud Storage/… in B's Drive.
3. Open that file in TextEdit or Preview, edit it, and save 3 times. Expect: one Drive file with new revisions and no duplicates.
4. Quit the app (the menu bar item's Quit closes the window only; quit it fully). In TextEdit, use File › Save to save a new file into My Files. Expect: the save succeeds and the file uploads.
5. Turn Wi-Fi off and save a new file. Expect: the file stays on the Mac and shows as waiting. Turn Wi-Fi on. Expect: it uploads once, with no duplicate.
6. Search for the file's name. Expect: one result showing B's nickname, email and path. Rename it on drive.google.com. Within about a minute, search finds the new name.
7. Move Storage Account from B to A. Expect: both emails shown, the method stated, Transfer verified checked, the original in B's Trash, and the same path in My Files. Empty B's Trash on the website. Expect: Storage recovered checked.
8. Right-click › Move Cloud File to Trash on an entry. Expect: it is gone from My Files and in Drive Trash. In a separate test, delete an entry in Finder. Expect: only the entry is gone; the Drive file stays.

## 6. 20-account test (manual, real accounts)

Simulated coverage: `twentyAccountsThenTwentyFirstDeclined`.

With real accounts:
1. Connect 20 accounts. Check that the app shows "20 of 20 accounts connected".
2. Try a 21st. Expect: it is declined with the slot message.
3. Revoke the app's access for one account at myaccount.google.com › Security › Third-party access. Expect: that account shows Reconnect, and saves and search keep working in the other 19. Search reports "No matches in the 19 accounts checked; 1 needs reconnection".
4. Reconnect it. Expect: still 20 of 20.
5. Fill several accounts, then save a file larger than any single account's available space. Expect: it appears in Needs Attention with the exact shortfall.

## 7. Other spec acceptance tests (manual)

- Save, edit, rename and move in Finder.
- Repeated saves create no duplicates.
- Same-name files in three accounts show in search.
- A pre-existing Drive file appears in search without downloading it.
- A folder larger than any one account spreads across accounts.
- A file too large for any account is preserved with its shortfall.
- Restart mid-upload: no duplicate.
- Interrupted transfer: resumes without a duplicate, and the original stays until verified.
- A layout backup restores on a fresh install.
- Google Docs open in the browser; Export a Copy works.
- Closing the app window leaves Finder working.

Each test has a simulated counterpart in section 2 where one exists. All of them still need to be run against real Google accounts.
