<!-- COMPANION-CURRENT-NOTE-BEGIN -->
**Current note (2026-12-24, #2121, #1112): the oldest mail goes first, across every folder and account.** Both passes
of `SyncEngine.runPruneIfOverBudget` (bodies, then headers) take one batch of `SyncConfig.pruneChunkSize` (50) at a time
from the folder whose next batch is the oldest, over all accounts together (`SyncEngine.pruneOldestFirst`), until the
space used is at the 80% target. Until then each pass emptied one folder down to its floor before the next, in the order
the folders were read, so recent mail of one folder went while another kept mail years older.
- **Inside a folder nothing changed:** its rows still go in its sync order (#1062: lowest UID first on IMAP, oldest date
  first on Gmail and Exchange), so an IMAP folder keeps one contiguous top range of UIDs once its older-mail walk is
  complete, and its `CatchUpPruneCutoff` is
  exact as before.
- **A batch is judged by the middle one of its rows' dates** (`pruneBatchDate`). A date is the sender's word; one email
  dated years ahead or back must not decide for its batch.
- **The floor is exact (#1112).** A batch is taken only while the folder keeps `StorageEstimator.floorPerFolder` (50)
  rows after it, so a folder ends with 50 to 99 rows, bodies and headers alike. Until then the last batch could take it
  below 50.
- **Nothing is deleted from an old reading.** A folder's batch is read right before it is deleted; when folders take
  turns a folder is read once more, between 1 and 2 reads for each batch. No new index, no stored marker, no migration.
- **Trade-off:** batches interleave between folders, so mail goes in date order to within one batch per folder, and an
  IMAP Archive still goes by UID: an old message archived lately stays longer than its date alone would give it.
- **Cost (accepted 2026-12-25):** while a clean-up runs, another write can wait up to about 0.03 s longer than before.
  Measured with the app's code in the iOS simulator on a Mac, 525,000 emails, 10 runs each: the longest wait while whole
  emails go is 216 ms (206 to 242), before 184 ms (166 to 193); a middle step is 25.6 ms, before 25.3 ms, and for saved
  bodies 1.3 ms, before 1.0 ms. The wait is the WAL checkpoint: the oldest mail lies in several folders, so a checkpoint
  has more pages to write. No PRAGMA or checkpoint interval was changed for it. Not measured on a phone. A clean-up runs
  only under a limit, from 90% overnight or 95% with the app open, down to 80%.
Tests: `StoragePruneOrderTests`, `StoragePrunePagingTests`, `StoragePrunePassReadTests`.

**Amended after this fragment was pinned (moved into this note on 2026-12-08).** Later notes written into the pinned body below are moved here verbatim and the body is restored byte for byte. Where the text below and these notes differ, these notes are current.

Where the body below reads:

> > steps that stop when the app comes to the foreground. In the note below, "auto_vacuum is NONE" now

it now reads:

> steps that stop when the app comes to the foreground; the Optimize Storage tap in Settings runs the same
> steps at once while the app is open (#1448, ADR-IOS-121 decision 5). In the note below, "auto_vacuum is NONE" now

**Current note (2026-12-24, #1115): on IMAP the older-mail walk stops inside a folder.** The note of
2026-11-24 below says a folder once picked is walked until it is complete or the run's time is up. On IMAP
the time was in fact checked only between folders. Each worker now checks the run's deadline and the 80%
target before it takes the next UID range, so after either only the ranges under way are finished: at most one
per worker, and a folder's workers share one connection. No range is handed back: the saved UID cursor (`backfillUidCursor`) already claims only finished ranges, the next
run goes on from it, and nothing new is stored. Gmail and Exchange already stopped between two pages.
- **A message whose FETCH always times out** holds the saved place above it, so every run starts there again. In a
  walk with an end time (the overnight job) the halves of its range (#1006) therefore wait until no new range is
  left: the message costs the run one timeout before the mail below loads. Halving at once costs one
  timeout per halving, which could use up every run's time at the same place. A walk with no end time
  (app open) halves at once, as before, so the message's neighbours usually load there even under a limit (not once the target is reached).
  *Known limit, an estimate, not measured:* such a run asks each range below the saved place again (a SELECT and a
  SEARCH; stored messages are not downloaded again). A night on one connection gets no further only once these
  repeats fill it: after some hundreds of thousands of UIDs on a slow server (0.5 s a round trip), over a million at
  0.1 s. The mail below that then waits until the app is open.
- **Effect under a limit:** a large folder stays incomplete at the target, as on Gmail and Exchange, and Sync
  Status says so. After each prune the walk loads at most one more range per worker. That mail is older than
  what the prune just removed from this folder; the next prune takes the oldest batch over all folders (#2121). Each
  range is asked once, so the walk loads no
  more in total than when it loaded the whole folder at once; only below a message that never loads are ranges
  asked again, and mail pruned there can load again.
- **Known gap, kept:** the catch-up's one listing after the walk skips UIDs at or below the prune's cutoff
  (`CatchUpPruneCutoff`), so under a limit it does not check the part the walk loaded below an earlier cutoff.
  Dropping the cutoff when the walk completes would load again mail the limit removed during the same walk, and
  telling the two cutoffs apart would need a new marker.

Tests: `BackfillStopInsideFolderTests`.

**Current note (2026-12-24, #1151): a higher limit brings older mail back.** Choosing a higher Email Index Limit, or
Unlimited, in Settings (`SyncEngine.changeStorageLimit`) starts every folder's older-mail walk again from the top,
with Smart Reindex's own folder reset (`resetCrawlState(foldersOnly:)`; emails without text are not retried), then
stores the limit, then starts the workers afresh. Every folder is listed once more, also when nothing had been
removed; mail on the phone is not downloaded again. The Wi-Fi and battery rules and the 80% stop hold as for any
walk. A reset that fails stores nothing and the picker goes back. A lower limit is only stored. A walk already
running under the old limit cannot finish a folder over the reset: its writes check the folder's version. A prune
keeps the limit it started with, so the foreground maintenance it runs in is ended when the higher limit is stored;
the batch in hand still lands, and the next poll starts maintenance again under the new limit. Known limit: the
overnight job's prune is a task of its own and is not ended, so mail it deletes after the user raises the limit in
the same minutes stays away until a Smart Reindex.
Until now the picker only stored the number, and mail the prune had removed stayed away until a Smart Reindex.
Tests: `StorageLimitChangeTests`.
<!-- COMPANION-CURRENT-NOTE-END -->

## ADR-IOS-006: Storage-Budget Retention with Progressive Crawling

> **Current note (2026-11-25, #1450): empty pages go back to the file system (ADR-IOS-121).** Both
> databases now use `auto_vacuum = INCREMENTAL`: a new install from its first page, an existing install
> after a one-time upgrade the user starts from a notice and an inbox banner (one `VACUUM` per database,
> when the device has about twice the database's data free: its pages less its empty pages, times 2.05, amended 2026-11-26, #1449). On an upgraded database, after its prune, the job gives the empty pages back in short `incremental_vacuum`
> steps that stop when the app comes to the foreground. In the note below, "auto_vacuum is NONE" now
> describes a database that has not switched yet, and "returning the empty pages to the file system ... is
> separate work" is this work. The measure is unchanged: a delete still moves its pages to the freelist
> and the measure counts pages less empty pages. A switch changes no data; a step lowers the pages and the
> empty pages by the same count, plus the pointer-map pages it no longer needs (about one page in 800),
> which the measure loses.
>
> **Current note (2026-11-24, #1437): what the limit counts, and where the prune starts and stops.**
> The space the Email Index Limit counts is the space Settings reports (`StorageEstimator.totalSizeMB`,
> a walk of Application Support) with the email and search databases counted by the data they hold, not
> by the size of their files: a row delete moves the pages it frees to the freelist and writes to the
> WAL, and neither shrinks a file (auto_vacuum is NONE; the app ran VACUUM only after "Delete All Email
> Index Data"; the app's truncating checkpoint is throttled), so the walk alone never fell and every
> prune trimmed every folder to its 50-message floor. A run (a prune, or one run of the older-mail walk)
> walks the folder and reads the size on disk of both database files and their WAL files once, at its
> start and outside any write, then re-reads only the page totals from the database headers: used =
> reported at the start - database and WAL files at the start + pages now - empty pages now, where pages
> are `page_count x page_size` (the logical database, pages still in the WAL included) and empty pages
> `freelist_count x page_size`, both databases together (`StorageEstimator.SpaceMeter`). A delete lowers
> it as soon as it commits. A checkpoint or a VACUUM moves bytes between the files and changes no data, so
> it leaves the measure as it was: a VACUUM whose database file keeps its old size until the next full
> checkpoint does not make a prune delete again. It is exact but for the other files in the folder
> changing during a run, and a checkpoint landing between the start's reads. The prune starts at 90% of
> the limit in the background processing job and at 95% in the foreground maintenance task, and deletes
> until the space used is at or below 80% (`SyncConfig.storagePrune*Percent`); the order is unchanged
> (cached HTML beyond each folder's newest 50 first, then headers in batches of 50 in each account's
> prune order, 50 per folder kept). Each header batch waits for its search entries and bodies to be
> released before the next check. After each batch's write (a page of bodies or a batch of headers),
> outside it, the prune runs the throttled `PASSIVE` checkpoint, so the WAL does not grow through a run
> (autocheckpoint is off on the email database). The limit is read once, at the prune's start. The
> older-mail walk stops at the same 80% (`StorageEstimator.WalkCheck`), checked at each folder pick as the
> check it replaced was: a folder once picked is walked until it is complete or the run's time is up, so
> one run can carry the space past 80% by up to that folder's mail, which the next prune deletes. A
> measure that cannot be read stops the walk for the run. Settings still shows the whole `totalSizeMB`. No limit set:
> the prune and the walk measure nothing and change nothing. *Superseded in place:* decision 3's "Storage
> budget gates whether backfill proceeds" was a walk of the folder against 100% of the limit before every
> folder pick (`StorageEstimator.isOverBudget`, deleted); decision 4's measurement is now the reported half
> of the measure, not the whole of it. Returning the empty pages to the file system (an
> overnight VACUUM of both databases, for every user) is separate work.
>
> **Current note (2026-11-21, #1062): what was pruned is recorded, not inferred.** The lowest held UID
> is no evidence of what was pruned: an infinite-scroll page caches rows below the pruned UIDs, and a
> window UID whose header could not be read sits below the first local one. The IMAP prune now records
> the highest UID it deleted, with the folder's UIDVALIDITY (`CatchUpPruneCutoff`, `pruneCutoff` in
> the folder's `catchUpState` JSON, no migration), in its own write transaction, only for a UID prune
> order and only from rows that transaction deleted and that carried the folder's epoch; under a limit
> the catch-up loads nothing at or below it (ADR-IOS-107, *Storage limit, prune cutoff*). Released
> versions recorded no cutoff, so under a limit every UID-windowed folder with a known epoch, local rows
> and no cutoff of that epoch gets ONE from the catch-up, whether a released version pruned it or not
> (nothing tells the two apart): the lower of its first local UID and its window floor of the current
> epoch (none: the first local UID alone), minus one. *Superseded in place:* in the note below,
> "its lowest held UID is a clean floor, and the IMAP catch-up loads only above the higher of it and
> the walk's start" and "the catch-up downloads them once (they sit above the lowest held UID)": a
> released store's date-holes above the seeded cutoff are downloaded once, as before; holes below it
> are not. Under a limit everything at or below the cutoff counts as pruned, including a UID that was
> never local; scroll and search reach it. A deleted row with no epoch stamp does not raise the cutoff,
> so the catch-up may download it once more, stamped; the next prune counts it.
>
> **Current note (2026-11-20, #1062).** The prune deletes each folder oldest-first in that folder's
> SYNC ORDER, the fetch's ordering dimension (ADR-IOS-042): an IMAP folder loses its LOWEST UIDs
> first (`CAST(messageId AS INTEGER)`, the form `SyncEngine.selectStaleHeaders` uses); a Gmail or
> Exchange folder its oldest DATES first, as before. Bodies and headers are pruned in the same order.
> The order comes from each account's `EmailProvider.staleWindowMode`, resolved by the caller
> (`SyncEngine.pruneOrderByAccount`) and passed to `SyncEngine.runPruneIfOverBudget`; an account with
> no registered provider (it failed to register) is still pruned, oldest date first as before #1062. So an IMAP folder under a limit holds one
> contiguous top range of UIDs, its lowest held UID is a clean floor, and the IMAP catch-up loads
> only above the higher of it and the walk's start (ADR-IOS-107, #1062), so rows infinite scroll
> cached below the walk's cursor never pull the floor down; the catch-up insert's date skip is gone.
> **Trade-off (Archive):** an IMAP Archive keeps its most recently ARCHIVED mail (highest UIDs), not
> its newest-DATED mail: an old message archived today is kept, a recent one archived long ago may be
> pruned. **No migration and no cleanup:** a store already pruned by date keeps its date-holes; the
> catch-up downloads them once (they sit above the lowest held UID), and later prunes, now by UID,
> settle the store into one contiguous top range. *Superseded:* decision 2's "oldest messages are
> pruned" meant oldest by date for every provider; on IMAP that left pruned holes throughout the UID
> range that every catch-up listing downloaded again.
> **Gmail and Exchange under a limit (accepted):** their catch-up stops at the folder's oldest local
> row by `providerDate`, while the prune orders by `date`, so a loaded message older by `date` than the
> folder's oldest kept row can be inserted and pruned again at the next pass. Rare (those providers
> list again only after a lapse) and harmless: it costs one download, never a kept message.
>
> **Current note (2026-11-12).** While a storage limit is in force, a Gmail catch-up listing goes no
> lower than a folder's oldest local row, so the catch-up's direct load brings no pruned old mail
> back; the re-arm (and its decline) is gone (ADR-IOS-107 decision 8, "the direct load"). The
> 2026-11-11 note below is superseded and kept as written.
>
> **Current note (2026-11-11).** While a storage limit is in force (`StorageEstimator.budgetMB` finite;
> the code's default is `Int.max`, unlimited), the full sync's catch-up re-arms no backfill walk and
> lists no Gmail mail older than a folder's oldest local row, so mail the prune deleted is not loaded
> back every week. Trade-off: old mail moved into a folder under a limit is not loaded. ADR-IOS-107
> decision 8, "No old mail is loaded back under a storage limit". The text below is kept as written.

**Context:** ADR-IOS-005 used age-based message eviction — messages older than `maxSyncAgeDays` were actively deleted during sync. This caused emails to disappear after being fetched, wasting bandwidth and confusing users. Users expect their mail client to keep downloaded messages, similar to Apple Mail which stores ~2GB of data.

**Decision:**
1. **No age-based eviction** — Once a message is fetched, it stays in local storage. Storage budget is the only limiting factor.
2. **Global storage budget** — `StorageEstimator.budgetMB` (UserDefaults, default 2048 = 2GB) is a global soft cap across all accounts. When exceeded, oldest messages are pruned across all accounts — bodies first (re-fetchable), then headers. Always keeps minimum 50 messages per folder.
3. **Complete backfill** — Backfill walks to completion (UID 1 for IMAP, last page for Gmail/Exchange). Storage budget gates whether backfill proceeds, but never prematurely marks folders as complete.
4. **Actual file size measurement** — `StorageEstimator` measures actual disk usage of GRDB database (`tabmail.sqlite` + WAL/SHM) and FTS files (`fts.db` + WAL/SHM) via recursive directory enumeration. No formula estimation.
5. **Infinite scroll** — When users scroll to the bottom of a mailbox, older messages are fetched on-demand via `fetchOlderMessages` regardless of age settings.
6. **50-message floor per folder** — Every folder always syncs at least 50 recent messages, regardless of age settings or storage budget.
7. **No body duplication** — `MessageBody` stores only `htmlContent` (plain-text-only emails are wrapped in HTML on ingest). FTS stores stripped plain text for search. No `textContent` field.

**Rationale:**
- Users don't expect fetched emails to disappear
- Apple Mail stores ~2GB — users accept this storage usage
- Progressive crawling fills storage naturally without aggressive initial downloads
- Actual file measurement is fast (3 `attributesOfItem` calls) and accurate
- Global budget is simpler UX (one setting in app settings) and matches single-file SQLite reality
- Eliminating `textContent` removes body duplication between main database and FTS
- Infinite scroll makes any historical email accessible without configuration

**Consequences:**
- Storage UI in SettingsView (global) shows actual usage and limit picker
- Pruning works globally across all accounts, oldest messages first
- Deep backfill increases IMAP/API traffic but runs at low priority with throttling

---
