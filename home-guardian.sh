#!/usr/bin/env bash
# ============================================================================
# HOME GUARDIAN - Automated Home Directory Backup System
# ============================================================================
# Created: 2026-04-07
# Purpose: Never lose /home/user again.
# Location: Lives on RAID so it survives home directory destruction.
# ============================================================================

set -euo pipefail

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------
SOURCE="/home/user"
RAID="/home/user/RAID"
BACKUP_ROOT="${RAID}/Backups"
SNAPSHOT_DIR="${BACKUP_ROOT}/snapshots"
DAILY_DIR="${BACKUP_ROOT}/archives/daily"
WEEKLY_DIR="${BACKUP_ROOT}/archives/weekly"
LOG_DIR="${BACKUP_ROOT}/logs"
LOCKFILE="/tmp/home-guardian.lock"
CHECKSUM_FILE="${BACKUP_ROOT}/critical-checksums.sha256"

# Retention
SNAPSHOT_KEEP=48       # 48 x 2hr = 4 days of hourly snapshots
DAILY_KEEP=30          # 30 days of daily archives
WEEKLY_KEEP=12         # 12 weeks of weekly archives

# Removing one snapshot is a per-inode tree walk costing minutes on ZFS, so a
# large backlog can otherwise hold the lockfile for many hours and starve the
# 2-hourly snapshot timer. Cap the time any single run spends pruning snapshots;
# the backlog then drains a chunk at a time across normal runs instead of
# blocking the schedule. Must stay well under the 2h timer interval.
PRUNE_TIME_BUDGET=1800  # seconds (30 min)

# A freshly booted machine has a cold ZFS ARC while every service (models,
# VMs, browsers) hammers the disks restarting at once. Running the snapshot
# cycle inside that window turned the usual 90-second prune into a 26-minute
# pool-saturating rm on 2026-09-15 and wedged every app loading from the RAID
# (stream-grid launch hung, renderers stuck in D-state). Systemd-fired
# snapshot runs inside this grace window defer to the next 2-hourly cycle;
# manual invocations always run - the caller knows why they are early.
BOOT_GRACE_SECONDS=1800  # seconds (30 min)

# Timestamp
NOW=$(date +"%Y%m%d_%H%M%S")
TODAY=$(date +"%Y%m%d")
LOG_FILE="${LOG_DIR}/home-guardian-${TODAY}.log"

# ---------------------------------------------------------------------------
# Exclusions - reinstallable caches, not worth backing up
# ---------------------------------------------------------------------------
EXCLUDES=(
    --exclude='.cache/'
    --exclude='.npm/'
    --exclude='.bun/install/'
    --exclude='.cargo/registry/'
    --exclude='.cargo/git/'
    --exclude='.rustup/toolchains/'
    --exclude='.rustup/downloads/'
    --exclude='.go/pkg/'
    --exclude='.var/'
    --exclude='snap/'
    --exclude='.docker/'
    --exclude='node_modules/'
    --exclude='__pycache__/'
    --exclude='.Trash*'
    --exclude='*.tmp'
    --exclude='.zoom/'
    --exclude='.local/share/Trash/'
    --exclude='.local/share/baloo/'
    --exclude='.local/share/gvfs-metadata/'
    --exclude='*.pyc'
    --exclude='.thumbnails/'
    --exclude='.local/share/recently-used.xbel'
    --exclude='.xsession-errors*'
    --exclude='photorec.ses'
    --exclude='photorec.log'
    --exclude='.anydesk/'
    --exclude='.teamviewer/'
    --exclude='go/pkg/'
    --exclude='.local/share/containers/'
)

# Critical files to checksum every run
CRITICAL_FILES=(
    ".claude/CLAUDE.md"
    ".claude/settings.json"
    ".bashrc"
    ".profile"
    ".zshenv"
    ".gitconfig"
    ".ssh/config"
    ".ssh/authorized_keys"
    ".ssh/id_ed25519"
    ".ssh/id_ed25519.pub"
    ".ssh/id_rsa"
    ".ssh/id_rsa.pub"
)

# ---------------------------------------------------------------------------
# Functions
# ---------------------------------------------------------------------------

log() {
    local msg="[$(date '+%Y-%m-%d %H:%M:%S')] $1"
    echo "$msg" | tee -a "$LOG_FILE"
}

log_error() {
    local msg="[$(date '+%Y-%m-%d %H:%M:%S')] ERROR: $1"
    echo "$msg" | tee -a "$LOG_FILE" >&2
}

# Remove a backup tree that may contain read-only directories. Go's module
# cache and Cargo's registry mark package dirs 0555, rsync -a copies those
# perms verbatim, and rm then cannot unlink files inside them. Before the
# go/pkg/ exclude was added on 2026-07-08 those trees landed in snapshots, and
# a plain rm -rf under `set -e` wedged the prune on the same directory forever.
# Try the cheap path first. A full `chmod -R` walks every inode in a ~40GB
# snapshot and costs minutes on ZFS, but only snapshots taken before the
# go/pkg/ exclude actually need it - so pay that cost on retry, not up front.
safe_rm_tree() {
    local target="$1"
    [ -e "$target" ] || return 0

    rm -rf "$target" 2>/dev/null || true
    [ -e "$target" ] || return 0

    log "  read-only dirs present, retrying with chmod: $(basename "$target")"
    chmod -R u+rwX "$target" 2>/dev/null || true
    rm -rf "$target" 2>/dev/null || true

    if [ -e "$target" ]; then
        log_error "Could not remove ${target} - leaving in place"
        return 1
    fi
    return 0
}

# Decide whether a non-zero tar exit actually invalidated the archive.
#
# Exit codes cannot answer this. GNU tar returns 2 both for "one file was
# unreadable and got skipped" and for "the volume filled and the archive is
# truncated". Archiving a live home directory reliably produces the harmless
# kind: unix sockets tar cannot store, files mutating mid-read, and root-owned
# files the backup user cannot open. Under the original `set -o pipefail` that
# exit killed the run before the prune block, which is why weekly archives never
# pruned once since 2026-04-07 and daily archives pruned only twice.
#
# Matching stderr against an allowlist does not work either. That approach
# deleted a complete 133GB daily archive on 2026-08-16 because a single
# root-owned AnyDesk binary could not be opened - a skipped file, not a
# corrupted archive.
#
# So ask the artifact instead of the exit code or the error text. zstd -t walks
# the entire compressed stream and verifies every frame checksum; if that
# passes, the archive is intact no matter what tar complained about. If it
# fails, quarantine rather than delete - a truncated archive still restores most
# of a home directory, and destroying backups is never this function's job.
check_tar_archive() {
    local rc="$1" errfile="$2" archive="$3"
    [ "$rc" -eq 0 ] && return 0

    if [ ! -f "$archive" ]; then
        log_error "tar exited ${rc} and produced no archive at ${archive}"
        return 1
    fi

    log "tar exited ${rc} - verifying archive integrity before accepting"
    if zstd -t "$archive" >/dev/null 2>&1; then
        local skipped=0
        [ -s "$errfile" ] && skipped=$(grep -cE 'Cannot open|Cannot read|socket ignored|file changed as we read it' "$errfile" 2>/dev/null || true)
        log "Archive verified intact (${skipped} file(s) skipped or changed during read) - keeping"
        return 0
    fi

    log_error "Archive FAILED zstd integrity check - quarantining, not deleting"
    if mv -f "$archive" "${archive}.INCOMPLETE" 2>/dev/null; then
        log_error "Quarantined: $(basename "$archive").INCOMPLETE"
    else
        log_error "Could not quarantine ${archive} - left in place"
    fi
    return 1
}

notify() {
    # Desktop notification if display available
    if [ -n "${DISPLAY:-}" ] || [ -n "${WAYLAND_DISPLAY:-}" ]; then
        notify-send "Home Guardian" "$1" --icon=drive-harddisk 2>/dev/null || true
    fi
}

cleanup() {
    rm -f "$LOCKFILE"
}

# Defer systemd-triggered snapshot runs on a freshly booted machine. See
# BOOT_GRACE_SECONDS above. Runs after preflight() so the RAID mount check
# happens first and the lockfile/EXIT trap are already in place - exit 0
# here still cleans up the lockfile via that trap.
boot_grace_check() {
    [ -n "${INVOCATION_ID:-}" ] || return 0  # manual run - proceed
    local up
    up=$(cut -d. -f1 /proc/uptime)
    if [ "$up" -lt "$BOOT_GRACE_SECONDS" ]; then
        log "System booted $((up / 60)) min ago - deferring snapshot to next cycle (cold ZFS cache, prune would saturate the pool)"
        exit 0
    fi
}

preflight() {
    # Verify RAID is mounted
    if ! mountpoint -q "$RAID" 2>/dev/null; then
        log_error "RAID not mounted at $RAID - ABORTING"
        notify "BACKUP FAILED: RAID not mounted!"
        exit 1
    fi

    # Verify source exists
    if [ ! -d "$SOURCE" ]; then
        log_error "Source directory $SOURCE does not exist - ABORTING"
        notify "BACKUP FAILED: Home directory missing!"
        exit 1
    fi

    # Check available space on RAID (need at least 20GB free)
    local avail_kb
    avail_kb=$(df --output=avail "$RAID" | tail -1 | tr -d ' ')
    if [ "$avail_kb" -lt 20971520 ]; then
        log_error "Less than 20GB free on RAID - ABORTING"
        notify "BACKUP FAILED: RAID low on space!"
        exit 1
    fi

    # Lockfile - prevent overlapping runs
    if [ -f "$LOCKFILE" ]; then
        local lock_pid
        lock_pid=$(cat "$LOCKFILE" 2>/dev/null || echo "")
        if [ -n "$lock_pid" ] && kill -0 "$lock_pid" 2>/dev/null; then
            log_error "Another backup is running (PID $lock_pid) - ABORTING"
            exit 1
        else
            log "Stale lockfile found, removing"
            rm -f "$LOCKFILE"
        fi
    fi

    echo $$ > "$LOCKFILE"
    trap cleanup EXIT

    # Ensure dirs exist
    mkdir -p "$SNAPSHOT_DIR" "$DAILY_DIR" "$WEEKLY_DIR" "$LOG_DIR"
}

checksum_critical() {
    log "Checksumming critical files..."
    local checksum_tmp="${CHECKSUM_FILE}.${NOW}"
    > "$checksum_tmp"
    for f in "${CRITICAL_FILES[@]}"; do
        local full_path="${SOURCE}/${f}"
        if [ -f "$full_path" ]; then
            sha256sum "$full_path" >> "$checksum_tmp"
        fi
    done

    # Compare with previous checksums
    if [ -f "$CHECKSUM_FILE" ]; then
        local changes
        changes=$(diff "$CHECKSUM_FILE" "$checksum_tmp" 2>/dev/null || true)
        if [ -n "$changes" ]; then
            log "Critical file changes detected since last backup:"
            echo "$changes" >> "$LOG_FILE"
        fi
    fi

    mv "$checksum_tmp" "$CHECKSUM_FILE"
}

# ---------------------------------------------------------------------------
# Retention / Pruning
#
# Each prune builds its delete list with mapfile instead of piping into a
# `while read` loop. A pipeline runs its loop in a subshell, so under
# `set -e` the first failed removal killed the subshell and every remaining
# candidate was silently skipped - the snapshot prune stalled on 2026-07-04
# and never removed anything again.
# ---------------------------------------------------------------------------
prune_snapshots() {
    local snap_count
    snap_count=$(find "$SNAPSHOT_DIR" -maxdepth 1 -name "snapshot-*" -type d | wc -l)
    [ "$snap_count" -gt "$SNAPSHOT_KEEP" ] || return 0

    # Never prune whatever `latest` points at, regardless of sort position.
    local keep_latest=""
    [ -L "${SNAPSHOT_DIR}/latest" ] && keep_latest=$(readlink -f "${SNAPSHOT_DIR}/latest")

    local to_remove=$((snap_count - SNAPSHOT_KEEP))
    log "Pruning ${to_remove} old snapshots (keeping ${SNAPSHOT_KEEP})"

    local -a olds=()
    mapfile -t olds < <(find "$SNAPSHOT_DIR" -maxdepth 1 -name "snapshot-*" -type d | sort | head -n "$to_remove")

    local removed=0 failed=0 budget_hit=0
    local started; started=$(date +%s)
    for old in "${olds[@]}"; do
        if [ $(( $(date +%s) - started )) -ge "$PRUNE_TIME_BUDGET" ]; then
            budget_hit=1
            break
        fi
        if [ -n "$keep_latest" ] && [ "$(readlink -f "$old")" = "$keep_latest" ]; then
            log "  Skipping (is latest): $(basename "$old")"
            continue
        fi
        if safe_rm_tree "$old"; then
            removed=$((removed + 1))
        else
            failed=$((failed + 1))
        fi
    done

    local still_over=$(( $(find "$SNAPSHOT_DIR" -maxdepth 1 -name "snapshot-*" -type d | wc -l) - SNAPSHOT_KEEP ))
    [ "$still_over" -lt 0 ] && still_over=0
    if [ "$budget_hit" -eq 1 ]; then
        log "Snapshot prune: ${removed} removed, ${failed} failed - ${PRUNE_TIME_BUDGET}s budget reached, ${still_over} still over retention (resumes next run)"
    else
        log "Snapshot prune: ${removed} removed, ${failed} failed"
    fi
}

prune_daily() {
    local daily_count
    daily_count=$(find "$DAILY_DIR" -maxdepth 1 -name "home-daily-*.tar.zst" -type f | wc -l)
    [ "$daily_count" -gt "$DAILY_KEEP" ] || return 0

    local to_remove=$((daily_count - DAILY_KEEP))
    log "Pruning ${to_remove} old daily archives (keeping ${DAILY_KEEP})"

    local -a olds=()
    mapfile -t olds < <(find "$DAILY_DIR" -maxdepth 1 -name "home-daily-*.tar.zst" -type f | sort | head -n "$to_remove")

    local removed=0
    for old in "${olds[@]}"; do
        log "  Removing: $(basename "$old")"
        rm -f "$old" && removed=$((removed + 1)) || log_error "Could not remove ${old}"
    done
    log "Daily prune: ${removed} removed"
}

prune_weekly() {
    local weekly_count
    weekly_count=$(find "$WEEKLY_DIR" -maxdepth 1 -name "home-weekly-*.tar.zst" -type f | wc -l)
    [ "$weekly_count" -gt "$WEEKLY_KEEP" ] || return 0

    local to_remove=$((weekly_count - WEEKLY_KEEP))
    log "Pruning ${to_remove} old weekly archives (keeping ${WEEKLY_KEEP})"

    local -a olds=()
    mapfile -t olds < <(find "$WEEKLY_DIR" -maxdepth 1 -name "home-weekly-*.tar.zst" -type f | sort | head -n "$to_remove")

    local removed=0
    for old in "${olds[@]}"; do
        log "  Removing: $(basename "$old")"
        rm -f "$old" && removed=$((removed + 1)) || log_error "Could not remove ${old}"
    done
    log "Weekly prune: ${removed} removed"
}

# Archives first: they are single-file unlinks that reclaim terabytes in
# seconds, whereas snapshot removal is a slow per-inode tree walk. Doing the
# cheap, high-yield tier first means a long snapshot prune can be interrupted
# without losing the space win.
do_prune() {
    log "=== PRUNE START ==="
    prune_daily
    prune_weekly
    prune_snapshots
    log "=== PRUNE COMPLETE ==="
}

# ---------------------------------------------------------------------------
# Snapshot Mode (rsync incremental with hardlinks)
# ---------------------------------------------------------------------------
do_snapshot() {
    log "=== SNAPSHOT BACKUP START ==="
    local snap_name="snapshot-${NOW}"
    local snap_path="${SNAPSHOT_DIR}/${snap_name}"
    local latest_link="${SNAPSHOT_DIR}/latest"

    # Build rsync link-dest from previous snapshot
    local link_opts=()
    if [ -L "$latest_link" ] && [ -d "$latest_link" ]; then
        link_opts=(--link-dest="$latest_link")
    fi

    log "Creating snapshot: ${snap_name}"
    rsync -a --delete \
        "${EXCLUDES[@]}" \
        "${link_opts[@]}" \
        "${SOURCE}/" \
        "${snap_path}/" \
        2>&1 | tail -5 >> "$LOG_FILE" \
        || { local rc=$?; if [ $rc -eq 23 ] || [ $rc -eq 24 ]; then log "rsync partial transfer (exit $rc) - non-fatal, continuing"; else exit $rc; fi; }

    # Update latest symlink
    rm -f "$latest_link"
    ln -s "$snap_path" "$latest_link"

    # Calculate size
    local snap_size
    snap_size=$(du -sh "$snap_path" 2>/dev/null | cut -f1)
    log "Snapshot complete: ${snap_name} (${snap_size})"

    prune_snapshots

    checksum_critical
    log "=== SNAPSHOT BACKUP COMPLETE ==="
}

# ---------------------------------------------------------------------------
# Daily Archive Mode (compressed tar)
# ---------------------------------------------------------------------------
do_daily() {
    log "=== DAILY ARCHIVE START ==="
    local archive_name="home-daily-${NOW}.tar.zst"
    local archive_path="${DAILY_DIR}/${archive_name}"

    # Build exclude args for tar
    local tar_excludes=()
    for ex in "${EXCLUDES[@]}"; do
        if [[ "$ex" == --exclude=* ]]; then
            tar_excludes+=("$ex")
        fi
    done

    log "Creating daily archive: ${archive_name}"
    local tar_err tar_rc=0
    tar_err=$(mktemp)
    set +e
    tar -C "$(dirname "$SOURCE")" \
        "${tar_excludes[@]}" \
        -I 'zstd -T0 -3' \
        -cf "$archive_path" \
        "$(basename "$SOURCE")" \
        2> "$tar_err"
    tar_rc=$?
    set -e
    tail -5 "$tar_err" >> "$LOG_FILE"
    if ! check_tar_archive "$tar_rc" "$tar_err" "$archive_path"; then
        rm -f "$tar_err"
        return 1
    fi
    rm -f "$tar_err"

    local archive_size
    archive_size=$(du -sh "$archive_path" 2>/dev/null | cut -f1)
    log "Daily archive complete: ${archive_name} (${archive_size})"

    prune_daily

    log "=== DAILY ARCHIVE COMPLETE ==="
}

# ---------------------------------------------------------------------------
# Weekly Archive Mode (full compressed tar)
# ---------------------------------------------------------------------------
do_weekly() {
    log "=== WEEKLY ARCHIVE START ==="
    local archive_name="home-weekly-${NOW}.tar.zst"
    local archive_path="${WEEKLY_DIR}/${archive_name}"

    # Weekly includes EVERYTHING except the heaviest caches
    local weekly_excludes=(
        --exclude='.cache/'
        --exclude='node_modules/'
        --exclude='__pycache__/'
        --exclude='.Trash*'
        --exclude='.local/share/Trash/'
    )

    log "Creating weekly full archive: ${archive_name}"
    local tar_err tar_rc=0
    tar_err=$(mktemp)
    set +e
    tar -C "$(dirname "$SOURCE")" \
        "${weekly_excludes[@]}" \
        -I 'zstd -T0 -3' \
        -cf "$archive_path" \
        "$(basename "$SOURCE")" \
        2> "$tar_err"
    tar_rc=$?
    set -e
    tail -5 "$tar_err" >> "$LOG_FILE"
    if ! check_tar_archive "$tar_rc" "$tar_err" "$archive_path"; then
        rm -f "$tar_err"
        return 1
    fi
    rm -f "$tar_err"

    local archive_size
    archive_size=$(du -sh "$archive_path" 2>/dev/null | cut -f1)
    log "Weekly archive complete: ${archive_name} (${archive_size})"

    prune_weekly

    log "=== WEEKLY ARCHIVE COMPLETE ==="
}

# ---------------------------------------------------------------------------
# Status Check
# ---------------------------------------------------------------------------
do_status() {
    echo "============================================"
    echo "  HOME GUARDIAN - Backup Status Report"
    echo "============================================"
    echo ""

    # RAID health
    echo "RAID Mount: $(mountpoint -q "$RAID" 2>/dev/null && echo 'OK' || echo 'NOT MOUNTED!')"
    echo "RAID Free:  $(df -h "$RAID" 2>/dev/null | tail -1 | awk '{print $4}')"
    echo ""

    # Source size
    echo "Home Dir Size: $(du -sh "$SOURCE" 2>/dev/null | cut -f1) (total)"
    echo ""

    # Snapshots
    echo "--- Snapshots (${SNAPSHOT_DIR}) ---"
    local snap_count
    snap_count=$(find "$SNAPSHOT_DIR" -maxdepth 1 -name "snapshot-*" -type d 2>/dev/null | wc -l)
    echo "  Count: ${snap_count} / ${SNAPSHOT_KEEP} max"
    if [ -L "${SNAPSHOT_DIR}/latest" ]; then
        local latest_target
        latest_target=$(readlink "${SNAPSHOT_DIR}/latest")
        local latest_name
        latest_name=$(basename "$latest_target")
        local latest_ts
        latest_ts=$(echo "$latest_name" | sed 's/snapshot-//' | sed 's/_/ /' | sed 's/\([0-9]\{4\}\)\([0-9]\{2\}\)\([0-9]\{2\}\)/\1-\2-\3/')
        echo "  Latest:  ${latest_name}"
        local latest_size
        latest_size=$(du -sh "$latest_target" 2>/dev/null | cut -f1)
        echo "  Size:    ${latest_size}"
    else
        echo "  Latest:  NONE - no snapshots exist yet!"
    fi
    echo ""

    # Daily archives
    echo "--- Daily Archives (${DAILY_DIR}) ---"
    local daily_count
    daily_count=$(find "$DAILY_DIR" -maxdepth 1 -name "home-daily-*.tar.zst" -type f 2>/dev/null | wc -l)
    echo "  Count: ${daily_count} / ${DAILY_KEEP} max"
    local latest_daily
    latest_daily=$(find "$DAILY_DIR" -maxdepth 1 -name "home-daily-*.tar.zst" -type f 2>/dev/null | sort | tail -1)
    if [ -n "$latest_daily" ]; then
        echo "  Latest:  $(basename "$latest_daily") ($(du -sh "$latest_daily" | cut -f1))"
    else
        echo "  Latest:  NONE"
    fi
    echo ""

    # Weekly archives
    echo "--- Weekly Archives (${WEEKLY_DIR}) ---"
    local weekly_count
    weekly_count=$(find "$WEEKLY_DIR" -maxdepth 1 -name "home-weekly-*.tar.zst" -type f 2>/dev/null | wc -l)
    echo "  Count: ${weekly_count} / ${WEEKLY_KEEP} max"
    local latest_weekly
    latest_weekly=$(find "$WEEKLY_DIR" -maxdepth 1 -name "home-weekly-*.tar.zst" -type f 2>/dev/null | sort | tail -1)
    if [ -n "$latest_weekly" ]; then
        echo "  Latest:  $(basename "$latest_weekly") ($(du -sh "$latest_weekly" | cut -f1))"
    else
        echo "  Latest:  NONE"
    fi
    echo ""

    # Critical file checksums
    if [ -f "$CHECKSUM_FILE" ]; then
        echo "--- Critical File Integrity ---"
        echo "  Checksum file: $(stat -c '%y' "$CHECKSUM_FILE" 2>/dev/null | cut -d. -f1)"
        local total_tracked
        total_tracked=$(wc -l < "$CHECKSUM_FILE")
        echo "  Files tracked: ${total_tracked}"

        # Verify current checksums
        local failed=0
        while IFS= read -r line; do
            local checksum file
            checksum=$(echo "$line" | awk '{print $1}')
            file=$(echo "$line" | awk '{print $2}')
            if [ -f "$file" ]; then
                local current
                current=$(sha256sum "$file" | awk '{print $1}')
                if [ "$checksum" != "$current" ]; then
                    echo "  CHANGED: $file"
                    ((failed++)) || true
                fi
            else
                echo "  MISSING: $file"
                ((failed++)) || true
            fi
        done < "$CHECKSUM_FILE"

        if [ "$failed" -eq 0 ]; then
            echo "  Status: All critical files match last backup"
        else
            echo "  Status: ${failed} file(s) changed since last backup"
        fi
    else
        echo "--- Critical File Integrity ---"
        echo "  No checksum data yet (run a snapshot first)"
    fi
    echo ""

    # Recent log entries
    echo "--- Recent Log Activity ---"
    local latest_log
    latest_log=$(find "$LOG_DIR" -name "home-guardian-*.log" -type f 2>/dev/null | sort | tail -1)
    if [ -n "$latest_log" ]; then
        tail -10 "$latest_log" 2>/dev/null | sed 's/^/  /'
    else
        echo "  No logs yet"
    fi
    echo ""
    echo "============================================"

    # Systemd timer status
    echo ""
    echo "--- Systemd Timer Status ---"
    systemctl --user list-timers 'home-guardian*' 2>/dev/null || echo "  No systemd timers found"
    echo ""
}

# ---------------------------------------------------------------------------
# Restore Helper
# ---------------------------------------------------------------------------
do_restore() {
    local restore_source="${1:-}"
    local restore_target="${2:-/home/user}"

    if [ -z "$restore_source" ]; then
        echo "Usage: $0 restore <snapshot-name|archive-path> [target-dir]"
        echo ""
        echo "Available snapshots:"
        find "$SNAPSHOT_DIR" -maxdepth 1 -name "snapshot-*" -type d 2>/dev/null | sort | while read -r s; do
            echo "  $(basename "$s")  ($(du -sh "$s" 2>/dev/null | cut -f1))"
        done
        echo ""
        echo "Available daily archives:"
        find "$DAILY_DIR" -maxdepth 1 -name "home-daily-*.tar.zst" -type f 2>/dev/null | sort | while read -r a; do
            echo "  $(basename "$a")  ($(du -sh "$a" 2>/dev/null | cut -f1))"
        done
        echo ""
        echo "Available weekly archives:"
        find "$WEEKLY_DIR" -maxdepth 1 -name "home-weekly-*.tar.zst" -type f 2>/dev/null | sort | while read -r a; do
            echo "  $(basename "$a")  ($(du -sh "$a" 2>/dev/null | cut -f1))"
        done
        return 0
    fi

    # Determine if it's a snapshot name or archive path
    if [ -d "${SNAPSHOT_DIR}/${restore_source}" ]; then
        echo "Restoring from snapshot: ${restore_source}"
        echo "Target: ${restore_target}"
        echo ""
        read -rp "This will overwrite files in ${restore_target}. Continue? [y/N] " confirm
        if [[ "$confirm" =~ ^[Yy]$ ]]; then
            rsync -a --progress "${SNAPSHOT_DIR}/${restore_source}/" "${restore_target}/"
            echo "Restore complete."
        else
            echo "Restore cancelled."
        fi
    elif [ -f "$restore_source" ] || [ -f "${DAILY_DIR}/${restore_source}" ] || [ -f "${WEEKLY_DIR}/${restore_source}" ]; then
        local archive="$restore_source"
        [ -f "${DAILY_DIR}/${restore_source}" ] && archive="${DAILY_DIR}/${restore_source}"
        [ -f "${WEEKLY_DIR}/${restore_source}" ] && archive="${WEEKLY_DIR}/${restore_source}"

        echo "Restoring from archive: $(basename "$archive")"
        echo "Target: ${restore_target}"
        echo ""
        read -rp "This will extract into ${restore_target}. Continue? [y/N] " confirm
        if [[ "$confirm" =~ ^[Yy]$ ]]; then
            tar -I 'zstd -d' -xf "$archive" -C "$(dirname "$restore_target")"
            echo "Restore complete."
        else
            echo "Restore cancelled."
        fi
    else
        echo "Error: '${restore_source}' not found as snapshot or archive."
        echo "Run '$0 restore' with no args to list available backups."
        return 1
    fi
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
usage() {
    echo "Home Guardian - Automated Home Directory Backup"
    echo ""
    echo "Usage: $0 <command>"
    echo ""
    echo "Commands:"
    echo "  snapshot    Create incremental rsync snapshot (runs every 2 hours)"
    echo "  daily       Create compressed daily archive (runs at 4 AM)"
    echo "  weekly      Create full compressed weekly archive (runs Sunday 3 AM)"
    echo "  prune       Enforce retention on all three tiers, create nothing"
    echo "  status      Show backup health and status"
    echo "  restore     Restore from a backup (interactive)"
    echo "  all         Run snapshot + daily (for initial setup)"
    echo ""
    echo "Backup location: ${BACKUP_ROOT}"
    echo "Logs: ${LOG_DIR}"
}

case "${1:-}" in
    snapshot)
        preflight
        boot_grace_check
        do_snapshot
        ;;
    daily)
        preflight
        do_daily
        ;;
    weekly)
        preflight
        do_weekly
        ;;
    prune)
        preflight
        do_prune
        ;;
    status)
        do_status
        ;;
    restore)
        do_restore "${2:-}" "${3:-}"
        ;;
    all)
        preflight
        do_snapshot
        do_daily
        ;;
    *)
        usage
        ;;
esac
