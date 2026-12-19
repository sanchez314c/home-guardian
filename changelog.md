# Home Guardian — Changelog

## 2026-08-15 21:17 — Retention repair (all three tiers were silently broken)

### What was wrong

Retention had not been enforced for weeks. Counts at time of discovery:

| Tier | Configured | Actual |
|---|---|---|
| snapshots | 48 | 501 |
| daily archives | 30 | 82 |
| weekly archives | 12 | 18 |

Archives alone had grown to 8.8 TB and were accruing ~133 GB/day with nothing
reclaiming. RAID was 61% full with 23 TB free — roughly five months from a full
pool.

Two independent root causes, both masked by `set -euo pipefail`:

**1. Snapshot prune wedged on a permission error (`do_snapshot`).**
The prune piped `find | sort | head` into a `while read` loop. A pipeline runs
its loop body in a subshell, so under `set -e` the first failed removal killed
the subshell and every remaining candidate was skipped. The failure repeated
identically every run: `rm -rf` could not unlink files inside
`snapshot-20260704_100035/go/pkg/mod/...`, because Go's module cache marks
package directories `0555` and `rsync -a` copied those perms verbatim. The
`go/pkg/` exclude added on 2026-07-08 stopped *new* snapshots from carrying the
modcache, but snapshots taken before that date still hold it — so the prune
stalled on 2026-07-04 and never advanced again. Logs show the same two lines
every two hours for six weeks, with the count climbing by one each time.

**2. Archive prunes were unreachable (`do_daily`, `do_weekly`).**
`tar ... 2>&1 | tail -5` ran under `pipefail`. Archiving a live home directory
reliably makes tar exit non-zero — unix sockets it cannot store, files mutating
mid-read, and a root-owned `.anydesk/AnyDesk` it cannot open — none of which
invalidate the archive. That exit failed the pipeline, `set -e` killed the
script, and execution never reached the prune block below. Daily prune fired
twice ever (05-27, 06-20). Weekly prune never fired at all.

Note the exit code is **2**, not 1. This was initially misdiagnosed as exit 1;
the live 2026-08-16 weekly run corrected it. GNU tar accumulates those warnings
into "Exiting with failure status due to previous errors" and returns 2.

### Changes to `home-guardian.sh`

- Added `safe_rm_tree()` — `chmod -R u+rwX` before `rm -rf`, verifies the tree
  is actually gone, logs and returns non-zero instead of aborting the run.
- Added `check_tar_archive()` — on any non-zero tar exit, runs `zstd -t` across
  the whole stream and keeps the archive if it verifies. On verification failure
  it renames to `.INCOMPLETE` rather than deleting. Verification costs ~4 min on
  a 137 GB archive, cheap enough to run every time.

  **Two earlier attempts at this were wrong and are recorded because the failure
  mode matters.** First: treat exit 1 as benign, exit 2+ as fatal. Wrong, because
  the routine exit here *is* 2 — that version would have failed every weekly run
  forever. Second: classify tar's stderr against an allowlist of benign patterns,
  deleting the archive on anything unrecognized. That version **deleted a
  complete 133 GB daily archive on 2026-08-16** because one root-owned AnyDesk
  binary could not be opened. Exit codes and error text cannot distinguish "one
  file skipped" from "volume filled, archive truncated". Only the artifact can
  answer that, so the final version asks the artifact — and never deletes.
- Extracted `prune_snapshots` / `prune_daily` / `prune_weekly` from the three
  inline blocks. All three now build their delete list with `mapfile` instead
  of piping into `while read`, so no subshell and no `set -e` abort. Each logs
  a removed/failed tally.
- `prune_snapshots` additionally refuses to delete whatever `latest` points at,
  regardless of sort position.
- Both tar calls now capture `PIPESTATUS[0]` with errexit temporarily off, so a
  benign tar exit can no longer skip retention.
- Added a `prune` command that enforces retention on all three tiers without
  creating anything. Re-runnable and idempotent.
- Added `PRUNE_TIME_BUDGET` (1800s). Removing one snapshot is a per-inode tree
  walk costing ~2.75 min on ZFS, so the 349-snapshot backlog would have held the
  lockfile ~16 hours and starved the 2-hourly snapshot timer — a 25-hour hole in
  a working backup tier, to reclaim ~0.7 TB. The budget caps how long any one run
  spends pruning snapshots; the backlog drains ~11 per run across normal
  schedules instead of blocking them, and the cap never triggers in steady state
  (one removal per run). A prune should never monopolize the lock.
- Removed dead config: `SYSBACKUP_DIR`, `SYSBACKUP_KEEP`, `SYSTEM_PATHS`. These
  were declared on 2026-04-07 but never referenced anywhere in the script — the
  system-paths backup feature was scaffolded and never implemented.

### Validation

Fixture reproduced the exact wedge (a snapshot tree with `0555` Go modcache
dirs): old idiom pruned 5 → 5, no progress; new idiom pruned 5 → 2, hitting the
retention target, with retained snapshots intact. tar-exit-1 guard confirmed to
leave the prune block reachable. `bash -n` clean, no new shellcheck findings, no
stubs.

### The deletions were not actually freeing space

Discovered mid-catch-up: an undocumented pool-wide ZFS snapshot,
`RAID@baseline-20260708` (created Jul 8 11:59, `referenced` 30.0T), was pinning
every block the prune deleted. Archives dropped 8.8 TB → 4.6 TB on the
filesystem while `zpool ALLOC` moved only 0.6 TB — 4.48 TB had migrated from the
live filesystem into the snapshot. Retention would have been "fixed" while the
pool kept filling.

No record of the snapshot existed in `~/.customizations.md`, CLAUDE.md, memory,
or shell history. Destroyed with User authorization after a `zfs destroy -nv`
dry run confirmed 4.53T. Result:

| | before | after |
|---|---|---|
| pool ALLOC | 54.2 T | 47.4 T |
| pool FREE | 34.9 T | 41.7 T |
| pool CAP | 60% | 53% |
| `usedbysnapshots` | 4.48 T | 0 B |

`RAID/Hosted@baseline-20260708` (176 K) was left in place — same baseline set,
but negligible and outside what was authorized.

**Generalize this:** on ZFS, `rm` is not a reclaim. Verify space work against
`zpool list` / `usedbysnapshots`, never `du` or `df` alone.

### Housekeeping

- `Backups/home/` — empty directory created 2026-04-07 19:12 alongside
  `archives/`, never written to. Moved to `AI-Pre-Trash/`.
- Pre-change copy of the script saved as
  `home-guardian.sh.backup.20260815_211726`.

### Not part of Home Guardian, left in place

- `jobalign/` — nightly `pg_dump` from `/etc/systemd/system/jobalign-pgbackup.timer`,
  3 AM, 30-day retention. Working correctly.
- `magento-vps-20260710/` — deliberate one-off off-VM rescue backup, documented.
- `claude-lens/` — one-off DB copy from 2026-07-04, nothing schedules it.
