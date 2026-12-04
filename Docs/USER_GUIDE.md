# My Cloud Storage — User Guide

## Setting up

1. Open My Cloud Storage and click **Sign in with Google**. Your browser opens Google's sign-in page.
2. Google asks you to allow access to **all of your Google Drive files**. The app needs this to show existing files, save edits back to the same file, and move files between your accounts. It **cannot** read Gmail or Google Photos.
3. Return to the app. The account appears with "1 of 20 accounts connected" and starts indexing file names in the background.
4. Repeat for up to 20 accounts. When all 20 slots are used, the app declines another sign-in. Signing in again to an account that is already listed reconnects it and does not use a new slot.

**My Cloud Storage** appears under Locations in the Finder sidebar, with two folders:

- **My Files**: your combined space. Save anything here and the app picks the account.
- **Accounts**: one folder per account, named by nickname. Files saved there go to that account only.

The location works in every app's Open and Save windows. It keeps working after you close the app window; the app stays in the menu bar.

## Account settings (Accounts)

- **Nickname**: click the name to rename it. You can also rename the account's folder in Finder.
- **Allow automatic uploads**: when off, My Files never puts new files in this account. Saving directly into the account's folder still works.
- **Keep this much space free**: a reserve the app never fills automatically.
- **Reconnect**: shown when Google needs you to sign in again. Your other accounts keep working.
- **Disconnect**: shows any work that hasn't finished syncing and lets you finish syncing or save local copies first. Disconnecting never deletes anything from Google Drive.

## How My Files chooses an account

For each new file the app calculates, per account: Google free space − your reserve − space already promised to uploads in progress.

- Accounts that are disconnected, need reconnection, or have automatic uploads off are skipped.
- If the folder's other files are in an account with room, that account is used. Otherwise the account with the most space is used.
- A file is never split between accounts.
- If no account has room, the file stays on this Mac, Finder shows it as needing attention, and **Needs Attention** shows the exact shortfall. You can choose an account, free up space and retry, save a copy elsewhere, or discard it.
- Space is checked again just before each upload.

Example: account A has 4 GB free with a 2 GB reserve (2 GB available); account B has 7 GB free with a 1 GB reserve (6 GB available). A 5 GB video goes to B. With two 4 GB videos, only one fits; the other waits in Needs Attention.

## Everyday use in Finder

| You want to… | Do this |
|---|---|
| Add a file | Drag it into My Files or an account folder, or save from any app. Finder shows upload progress. The local copy is kept until Google confirms it received the file. |
| Open a cloud-only file | Double-click it. It downloads on demand. |
| Keep a file on this Mac | Right-click › Download Now (or Keep Downloaded, where Finder offers it). |
| Free up Mac space | Right-click › Remove Download. The file stays in Google Drive. |
| Edit a file | Open, edit and save normally. The same Drive file is updated; repeated saves never create duplicates. |
| Rename or move | Rename or drag within Finder. Nothing is re-uploaded. |
| Put an existing Drive file in My Files | In an account folder, right-click › **Add to My Files**, or drag it into My Files. No second copy is made. |
| Remove from My Files | Move it to the Trash in Finder. **Only the My Files entry is removed; the file stays in Google Drive.** |
| Delete the file from Google Drive | Right-click › **Move Cloud File to Trash…**. The file goes to that account's Google Drive Trash. The app never empties Trash. |
| Change which account stores a file | Right-click › **Move Storage Account…**. Its place in My Files stays the same. |
| Google Docs, Sheets, Slides | Double-click to open in your browser. To get a Word, Excel, PowerPoint or PDF copy, right-click › **Export a Copy…**. |

Status in Finder: a cloud icon means cloud only; no icon means available offline; a progress indicator means uploading; a warning badge means needs attention. Finder's sync status column shows the same states.

**Conflicts.** If a file changes in Google Drive while you were editing it on this Mac, both versions are kept. Yours is saved as "name (conflict from <this Mac> <date>)".

## Search

Search looks at file and folder names across every account, using an index on this Mac (names and details only, never file contents). Filter by account, type, size, date and owner. Each result shows name, account nickname and email, path, size and date, with **Open**, **Reveal in Finder** and **Open in Google Drive**.

If nothing matches, the message tells you whether the search was complete, for example "No matches across all 20 accounts", or "No matches in the 17 accounts checked; 2 are still indexing and 1 needs reconnection".

Renames, moves and deletions made on the Google Drive website appear here after the next sync (about once a minute while the app is running).

## Moving files between accounts

When you choose Move Storage Account, the app shows both email addresses and how the move will happen:

- **Ownership transfer** (when Google allows it, usually between personal Gmail accounts): the source account asks the destination to become owner, and the app accepts as the destination. Links keep working.
- **Copy, then Trash** (otherwise): the app copies the file, keeping Google Docs as Google Docs, and then checks the copy's owner, folder, type, size and checksum. It also checks that the original did not change meanwhile. Only then does it move the original to Trash. **Shared links change** with this method.

Transfers shows three separate checks: **Transfer verified**, **Original in Trash** and **Storage recovered**. Storage is recovered only after you empty Trash in Google Drive; the app never does that for you. For folders, failed items are listed by name and **Retry Failed Items** retries only those.

## Storage

Shows usable space today, the largest single file that fits, and per account: limit, used, Other Google storage (Gmail and Photos), free, reserved and available. Also lists the largest files and folders, usage by type, and Trash. **Space on this Mac** (downloaded copies) is shown separately from cloud storage.

## Backup and recovery

- **Export Layout Backup** saves your My Files folders and which Drive file each entry points to. It never contains sign-in tokens or file contents.
- **Restore from Backup** rebuilds My Files on a new Mac after you connect the accounts. Files in accounts that are not connected yet are listed, so you can connect them and restore again.
- **Rebuild from Google Drive** uses the "My Cloud Storage" folder in each account, which mirrors your My Files layout.

The app resumes unfinished uploads and transfers after a restart, sleep, lost Wi-Fi or a full disk. Before re-sending, it checks whether Google already has the file, so nothing is duplicated.
