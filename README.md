# cloud-storage-api

Drive common cloud storage operations from the shell.

The maintained native helpers use typed value maps in Icky C. Their
[compiler, source roles and qualification](docs/icky-native-helpers.md) keep
Grease provider ownership and local C effects explicit.

The first documented backend is Google Drive API v3. Keep the upstream API
contract, our notes, higher-level provider workflows, and executable code
separate:

- `vendor/google-drive/drive.v3.json` — generated exact mirror of the pinned
  Google Drive v3 discovery document.
- `vendor/google-drive/UPSTREAM` — provenance and exact upstream pin.
- `docs/google-drive-api-notes.md` — project notes and implementation
  implications; commentary, not the contract.
- `docs/storage-backends.md` — notes on non-corporate, self-hosted, federated,
  peer-to-peer, and distributed storage models and what they imply for the
  common API.
- `docs/ipfs-priority.md` — records IPFS + IPFS Cluster as the first non-Google
  backend target and the boundary it is meant to test.
- `AGENTS.md` — repository instructions and evidence boundaries.

## Grease commands

`commands/google-drive-api.grease` is the complete thin Drive v3 command
surface. `commands/google-drive-v3-methods.tsv` has one row for every method in
the pinned discovery document. CI derives the same rows from the vendored JSON
and fails if a method is missing, extra, or has drifted in HTTP method, path,
request-body shape, media-upload capability, or deprecation state.

Examples:

```sh
google-drive-api files.list \
  --query 'q=trashed=false' \
  --query 'fields=nextPageToken,files(id,name,mimeType,thumbnailLink,thumbnailVersion)'

google-drive-api files.get \
  --path fileId=FILE_ID \
  --query 'fields=id,name,mimeType,modifiedTime,thumbnailLink,thumbnailVersion'

google-drive-api permissions.create \
  --path fileId=FILE_ID \
  --body permission.json

google-drive-api approvals.start \
  --path fileId=FILE_ID \
  --body approval.json
```

The leading `drive.` in a discovery method ID is optional. Query parameter names
and provider IDs remain Google Drive names; the command does not flatten them
into filesystem concepts.

Methods that advertise media upload use `--media FILE` plus a required
`--session-file FILE`. The command starts a resumable upload session, records
the session URI before transferring content, and retains that record on failure.
This keeps the large-upload boundary restartable rather than quietly treating a
large body as an ordinary request.

The D client binds resumable state to the authenticated account, exact
request metadata and SHA-256 of the source. An older session file that lacks
these fields needs manual reconciliation. A generic create with an expired
session stops when its outcome is unknown.

For a supplied archive file, use `google-drive-api-d archive.put --parent ID
--media FILE --state FILE` with the opaque ID of a writable private My Drive
folder. Use the same private state path when retrying that file. The client
persists a provider-generated file ID before uploading so a lost response can
be reconciled without creating another object. It accepts the result only
after an independent, version-fenced read of the uploaded bytes. Preserve the
mode-0600 state as the receipt. A nonempty version identifies a verified
publication. Use absolute paths when running from an arbitrary directory.
Locking covers concurrent calls that use the same local state file. Keep the
state alongside the private capture and reuse it across retries. Use a
different state for each intentionally new original.

Use `google-drive-api-d archive.restore --state FILE --output NEW_FILE` with
a credential for the same account. The command verifies the saved object,
parent, version and SHA-256 before publishing the recovered bytes as a new
local file. Both commands emit private receipt fields to stdout. Leave the
source with its original owner until the separately restored archive can be
opened by its reader. For the D client, supply a current access token through
its documented access-token file or environment option.

To save supplied ChatGPT originals in batches, place the completed ZIP or JSON
files in a private inbox. Use an existing mode-0700 state directory and run
the sync command from any current directory. All paths are absolute.

```text
GREASE /repo/commands/google-drive-archive-sync.grease GREASE DRIVE_D EXPORTS_ID INBOX STATE_DIR CREDENTIAL_FILE
```

Replace `GREASE` with your Grease OSH launcher and `DRIVE_D` with the built D
client. `CREDENTIAL_FILE` can be omitted when the D client already has an
access token. When supplied, the existing OAuth helper obtains a current
token into a private temporary file. The OAuth principal needs access to
create and read objects in `EXPORTS_ID`.

Run the same command again after adding a new export. Receipts are named by
the original SHA-256, so identical copies share a receipt even after a
rename. A complete full export remains a separate immutable capture even
when it contains conversations from earlier exports. Restore a specific
capture with `archive.restore` and its own receipt.

`commands/google-drive-auth.grease` implements the installed-application OAuth
flow with PKCE, state validation, a random loopback callback port, private
refresh-token storage, expiry handling, and automatic refresh. Authorization is
read-only by default. `authorize`, `authorize-android`, and `begin` accept
`--copy-tree` to request `drive.readonly + drive.file` for server-side archive
copies without requesting the broad `drive` scope. Set
`GOOGLE_DRIVE_CREDENTIAL_FILE` to that private credential; ordinary API,
download, ZIP-range, and copy-tree requests no longer require a manually copied
hourly access token. Explicit `GOOGLE_ACCESS_TOKEN` and
`GOOGLE_ACCESS_TOKEN_FILE` remain lower-level fallbacks.

The Android authorization path uses the same durable credential and token
exchange but now depends on a narrow result-handoff adapter. The current adapter
still lowers the one-time server-code return to random IPv4 loopback; that
transport is provisional and can be replaced without changing the OAuth state
machine.

Tokens are placed in a private curl config rather than curl argv.
`GOOGLE_DRIVE_RESOURCE_KEYS` can supply the documented
`X-Goog-Drive-Resource-Keys` header when link-shared resources require it. See
[`docs/google-drive-auth-download.md`](docs/google-drive-auth-download.md) for
the one-time authorization and exact command path.

`commands/google-drive-files.grease` is the smaller convenience layer for the
operations already in use:

- `list` / search metadata;
- `get` metadata by opaque file ID;
- `download` stored bytes through `files.get?alt=media`;
- `export` Google Workspace-native content to an explicit MIME type;
- `copy-tree` make an independent recursive server-side folder copy.

Its list/get projection includes `hasThumbnail`, `thumbnailLink`,
`thumbnailVersion`, image metadata, and video metadata so a viewer can maintain
a local thumbnail cache without making those links part of durable identity.

`commands/google-drive-copy-tree.grease` recreates the source folder hierarchy
under a destination parent and uses Drive `files.copy`, so file bytes do not
round-trip through the phone or shell host. Private `appProperties` bind each
created object to its source ID, source root, role, and (for files) source
version. A rerun reconciles those markers and reuses completed work. The NDJSON
summary is successful only when every discovered source object has a matching
created or reused destination object and no copy failures occurred. Binary files
with source SHA-256/size metadata are checked against the copy response.

The copy is a current-state archive, not a complete Drive clone: source
permissions and revision history are not reproduced. Open Docs/Sheets/Slides
comments are requested with `copyComments=true`. Drive shortcuts fail closed
instead of creating a new shortcut that would remain dependent on the original
target. The deterministic CI contract uses a fake Drive transport; it is not a
live write-authorization or live Drive-copy receipt.

`commands/google-drive-download.grease` is the restartable stored-byte path for
large blobs. It takes an opaque Drive file ID and an explicit local destination,
inspects metadata before transfer, writes bounded HTTP ranges progressively,
and keeps the payload-bearing partial and segment beside the destination. A
small private sidecar binds resume state to the Drive ID, size, provider
version, modification time, strongest available provider checksum, chunk size,
and durable byte count. The fixed-width C helper owns offsets above 4 GiB plus
append/fsync/rename boundaries, including on ARMv7. Completion requires exact
length and any usable Drive checksum, and records a local SHA-256 receipt.
The convenience layer's older `download FILE` remains a one-shot byte stream;
it is not the large-file resume path.

`commands/google-drive-unzip.ysh` remains the separate Apps Script archive
workflow for now. It is not a Drive v3 endpoint: the Drive API itself has no
server-side unzip primitive.


## Large ZIP range inventory

`commands/google-drive-zip-inventory.grease` inventories classic ZIP and
ordinary single-disk ZIP64 archives stored in Drive without downloading the
complete archive. It first gets Drive metadata, then performs bounded byte-range
reads:

1. at most 65,577 bytes from the archive tail, covering the classic
   end-of-central-directory record, maximum classic comment, and the 20-byte
   ZIP64 locator when present;
2. for ZIP64 only, exactly the 56-byte fixed ZIP64 end-of-central-directory
   record identified by the locator;
3. exactly the central-directory byte range named by the validated classic or
   ZIP64 end record.

The command requires HTTP 206 and an exact `Content-Range` matching the
requested interval and Drive's metadata size. Each curl transfer also has a hard
maximum response size, so a server that ignores `Range` cannot quietly turn an
inventory request into a full-archive download. The command requires curl 8.4
or newer because earlier curl releases did not enforce `--max-filesize` as a
running-transfer limit when the response size was not known up front.

`commands/zip-central-directory.c` is deliberately narrower than a ZIP
library. Grease owns Drive identity, authentication, metadata, and ranged
transport; the C helper only parses already-bounded local binary slices and
performs fixed-width ZIP/ZIP64 offset arithmetic. ZIP64 member values are read
from extra field `0x0001` only when the corresponding classic field contains
its ZIP64 sentinel, in the ordering defined by the ZIP format. This keeps
NUL-containing binary records and multi-gigabyte offsets out of shell variables,
including on ARMv7.

Inventory output is NDJSON: one archive record followed by selected member
records. `--exact`, `--prefix`, and `--glob` select members after the complete
central directory has been validated. The current boundary accepts stored and
deflate members, caps a central directory at 64 MiB and one million entries, and
rejects multi-disk archives, encryption, malformed ZIP64 metadata, ZIP64
features newer than version 4.5, unsupported compression methods, unsafe member
paths, and duplicate ambiguous member names.

Issue #7 keeps acceptance staged. The deterministic local fixture now covers
both classic ZIP and a sparse 5 GiB ZIP64 archive; the fake Drive HTTP Range
transport executed by the pinned Grease runtime covers both paths. These remain
stages 1 and 2 only. They are not evidence for authenticated Drive inventory,
live extraction, retry/resume, or the 7.75 GB Takeout archive; those remain
stages 3–7.

OAuth and restartable-download fake-server tests do not advance issue #7's live
stages. In particular, automatic refresh and deterministic range-resume evidence
are not authenticated Drive, Takeout, or physical Android receipts.

## Provider boundary

Provider IDs remain first-class identity. Stored-byte download and Workspace
export stay distinct. Shared-drive scope, revisions, permissions, changes,
approvals, shortcuts, labels, resource keys, and deprecated Team Drive methods
remain visible rather than being forced through a pretend POSIX filesystem.

After the Google Drive boundary, **IPFS + IPFS Cluster is the first non-Google
backend target**. It should be implemented before Garage, Syncthing,
Tahoe-LAFS, Nextcloud federation, or Ceph so the common API is forced early to
support content-addressed identity, peer-to-peer retrieval, and explicit
persistence/replication rather than quietly becoming a Drive-shaped
abstraction.
