
#!/bin/bash

set -uo pipefail
umask 077

# ============================================================
# CONFIGURATION
# ============================================================

RetentionDays=30
LogRetentionDays=30

BackupUser="Etienne"
BackupGroup="Etienne"

HomeDir="/home/${BackupUser}"
HKDir="${HomeDir}/HK"

ShareDir="/mnt/Share"
ConfigDir="${ShareDir}/Configurations"
LogDir="${HKDir}/Logs"

SSHKey="${HomeDir}/.ssh/id_rsa"
KnownHosts="${HomeDir}/.ssh/known_hosts"

ZPool="Share"
SnapshotPrefix="HK-Backup"

S3Remote="S3-OVH:/stdo-s3-share"
RcloneConfig="${HKDir}/RClone/rclone.conf"
RcloneExclude="${HKDir}/RClone/Exclude"

RunDate=$(date +'%Y-%m-%d_%H-%M-%S')
StartTime=$(date +%s)

Errors=0

OPNSenseHosts=(OPNSENSE001 OPNSENSE002)
OpenWRTHosts=(AP1 AP2 AP3)

SSHOptions=(
    -i "$SSHKey"
    -o BatchMode=yes
    -o ConnectTimeout=15
    -o ServerAliveInterval=15
    -o ServerAliveCountMax=3
    -o StrictHostKeyChecking=yes
    -o UserKnownHostsFile="$KnownHosts"
    -o IdentitiesOnly=yes
)

RcloneOptions=(
    --metadata
    --checkers 16
    --transfers 8
    --s3-chunk-size 64M
    --s3-upload-concurrency 4
    --fast-list
    --skip-links
    --retries 3
    --low-level-retries 10
    --contimeout 30s
    --timeout 5m
    --stats 1m
    --log-level INFO
    --config "$RcloneConfig"
    --exclude-from "$RcloneExclude"
)

# ============================================================
# INITIALIZATION
# ============================================================

if [[ $EUID -ne 0 ]]; then
    echo "ERROR: This script must run as root."
    exit 1
fi

# Prevent concurrent execution
exec 9>/run/lock/HK-Backup.lock

if ! flock -n 9; then
    echo "ERROR: Another backup is already running."
    exit 1
fi

mkdir -p "$LogDir" || exit 1

LogFile="${LogDir}/Backup-${RunDate}.log"

exec > >(tee -a "$LogFile") 2>&1

# ============================================================
# COMMON FUNCTIONS
# ============================================================

log() {
    printf '[%s] %s\n' \
        "$(date +'%Y-%m-%d %H:%M:%S')" "$*"
}

error() {
    log "ERROR: $*"
    Errors=$((Errors + 1))
}

run() {
    local description="$1"
    shift

    log "START: $description"

    if "$@"; then
        log "SUCCESS: $description"
    else
        error "$description"
        return 1
    fi
}

finish() {
    local rc=$?
    local duration=$(( $(date +%s) - StartTime ))

    log "================================================"
    log "Backup completed"
    log "Duration: $((duration / 3600))h $((duration % 3600 / 60))m $((duration % 60))s"
    log "Errors: $Errors"
    log "Exit code: $rc"
    log "================================================"

    chown "$BackupUser:$BackupGroup" "$LogFile"
}

trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

remote() {
    ssh "${SSHOptions[@]}" "$@"
}

# Verify that the expected ZFS filesystem is mounted
check_share() {
    local source

    source=$(findmnt -n -o SOURCE \
        --mountpoint "$ShareDir") || return 1

    [[ "$source" == "$ZPool" ]] &&
        [[ -d "$ConfigDir" ]] &&
        [[ -d "$ShareDir/Medias" ]] &&
        [[ -d "$ShareDir/Documents" ]]
}

# Capture command output without overwriting a valid
# backup if the command fails.
atomic_capture() {
    local destination="$1"
    shift

    local tmpfile

    tmpfile=$(mktemp "${destination}.tmp.XXXXXX") ||
        return 1

    if "$@" > "$tmpfile" &&
        [[ -s "$tmpfile" ]] &&
        chown "$BackupUser:$BackupGroup" "$tmpfile" &&
        chmod 600 "$tmpfile" &&
        mv -f "$tmpfile" "$destination"; then
        return 0
    fi

    rm -f "$tmpfile"
    return 1
}

# ============================================================
# PREFLIGHT CHECKS
# ============================================================

log "Starting backup"

for cmd in ssh scp rsync rclone zfs findmnt flock \
           tar gzip xmllint mktemp; do

    if ! command -v "$cmd" >/dev/null 2>&1; then
        error "Required command not found: $cmd"
        exit 1
    fi
done

for file in "$SSHKey" "$KnownHosts" \
            "$RcloneConfig" "$RcloneExclude"; do

    if [[ ! -r "$file" ]]; then
        error "Required file is not readable: $file"
        exit 1
    fi
done

if ! check_share; then
    error "Expected ZFS filesystem is not mounted."
    error "Aborting to prevent accidental data deletion."
    exit 1
fi

# ============================================================
# OPNSENSE BACKUP
# ============================================================

backup_opnsense() {
    local host="$1"
    local directory="${ConfigDir}/OPNSENSE"
    local destination="${directory}/${host}.xml"
    local tmpfile

    mkdir -p "$directory" || return 1

    tmpfile=$(mktemp "${destination}.tmp.XXXXXX") ||
        return 1

    if remote "${BackupUser}@${host}" \
        'sudo -n cat /conf/config.xml' > "$tmpfile" &&
        [[ -s "$tmpfile" ]] &&
        xmllint --nonet --noout "$tmpfile" &&
        chown "$BackupUser:$BackupGroup" "$tmpfile" &&
        chmod 600 "$tmpfile" &&
        mv -f "$tmpfile" "$destination"; then

        return 0
    fi

    rm -f "$tmpfile"
    return 1
}

for host in "${OPNSenseHosts[@]}"; do
    run "Backing up $host" backup_opnsense "$host"
done

# ============================================================
# JUNIPER BACKUP RETENTION
# ============================================================

run "Removing old SWG001 backups" \
    find "${ConfigDir}/SWG001" \
    -type f \
    -iname '*_juniper.conf.gz' \
    -mmin "+$((RetentionDays * 1440))" \
    -print -delete

# ============================================================
# OPENWRT BACKUP
# ============================================================

backup_openwrt() {
    local host="$1"
    local directory="${ConfigDir}/TP-Link/${host}"
    local destination="${directory}/${host}_OpenWRT_backup.tar.gz"
    local tmpfile

    mkdir -p "$directory" || return 1

    tmpfile=$(mktemp "${destination}.tmp.XXXXXX") ||
        return 1

    if remote "root@${host}" \
        'sysupgrade --create-backup -' > "$tmpfile" &&
        [[ -s "$tmpfile" ]] &&
        gzip -t "$tmpfile" &&
        tar -tzf "$tmpfile" >/dev/null &&
        chown "$BackupUser:$BackupGroup" "$tmpfile" &&
        chmod 600 "$tmpfile" &&
        mv -f "$tmpfile" "$destination"; then

        return 0
    fi

    rm -f "$tmpfile"
    return 1
}

for host in "${OpenWRTHosts[@]}"; do
    run "Backing up $host" backup_openwrt "$host"
done

# ============================================================
# COREDNS BACKUP AND SYNCHRONIZATION
# ============================================================

backup_coredns() (
    local directory="${ConfigDir}/CoreDNS"
    local staging
    local remote_staging

    mkdir -p "$directory" || return 1

    staging=$(mktemp -d) || return 1

    trap 'rm -rf "$staging"' EXIT

    # Retrieve a fresh copy from the primary DNS server
    scp "${SSHOptions[@]}" \
        "${BackupUser}@coredns001:/etc/coredns/*" \
        "$staging/" || return 1

    [[ -s "$staging/Corefile" ]] || return 1
    [[ -f "$staging/Hosts.conf" ]] || return 1

    # Update local backup only after successful retrieval
    rsync -a \
        --chown="${BackupUser}:${BackupGroup}" \
        --chmod=F600,D700 \
        "$staging/" "$directory/" || return 1

    # Avoid restarting CoreDNS if nothing has changed
    if remote "${BackupUser}@coredns002" \
        'sha256sum /etc/coredns/Corefile /etc/coredns/Hosts.conf' \
        > "$staging/remote.sha256"; then

        local_hashes=$(
            cd "$staging" &&
            sha256sum Corefile Hosts.conf |
                awk '{print $1}'
        )

        remote_hashes=$(
            awk '{print $1}' "$staging/remote.sha256"
        )

        if [[ "$local_hashes" == "$remote_hashes" ]]; then
            log "CoreDNS configuration unchanged"
            return 0
        fi
    fi

    remote_staging=$(
        remote "${BackupUser}@coredns002" \
            'mktemp -d /tmp/HK-CoreDNS.XXXXXX'
    ) || return 1

    if ! scp "${SSHOptions[@]}" \
        "$staging/Corefile" \
        "$staging/Hosts.conf" \
        "${BackupUser}@coredns002:${remote_staging}/"; then

        remote "${BackupUser}@coredns002" \
            "rm -rf '$remote_staging'"

        return 1
    fi

    # Preserve previous configuration and roll back
    # if installation or service restart fails.
    remote "${BackupUser}@coredns002" \
        "sudo -n /bin/bash -s -- '$remote_staging'" <<'REMOTE'
set -u

staging="$1"
directory="/etc/coredns"

rollback() {
    cp -p "$staging/Corefile.previous" "$directory/Corefile"
    cp -p "$staging/Hosts.conf.previous" "$directory/Hosts.conf"
    systemctl restart coredns.service
}

cp -p "$directory/Corefile" "$staging/Corefile.previous" ||
    exit 1

cp -p "$directory/Hosts.conf" "$staging/Hosts.conf.previous" ||
    exit 1

if cp "$staging/Corefile" "$directory/Corefile" &&
   cp "$staging/Hosts.conf" "$directory/Hosts.conf" &&
   systemctl restart coredns.service; then

    sleep 3

    if systemctl is-active --quiet coredns.service; then
        exit 0
    fi
fi

echo "CoreDNS update failed. Restoring previous configuration."

rollback
exit 1
REMOTE

    local rc=$?

    remote "${BackupUser}@coredns002" \
        "rm -rf '$remote_staging'" || return 1

    return "$rc"
)

run "Backing up and synchronizing CoreDNS" backup_coredns

# ============================================================
# HYPER002 BACKUP
# ============================================================

backup_hyper002() {
    local directory="${ConfigDir}/HYPER/HYPER002"

    mkdir -p "$directory/Etienne" || return 1

    atomic_capture "$directory/fstab" \
        remote "${BackupUser}@HYPER002" \
        'cat /etc/fstab' || return 1

    atomic_capture "$directory/crontab" \
        remote "${BackupUser}@HYPER002" \
        'sudo -n crontab -l' || return 1

    rsync -a \
        --chown="${BackupUser}:${BackupGroup}" \
        -e "ssh ${SSHOptions[*]}" \
        "${BackupUser}@HYPER002:/home/Etienne/" \
        "$directory/Etienne/" || return 1
}

run "Backing up HYPER002" backup_hyper002

# ============================================================
# HYPER001 BACKUP
# ============================================================

backup_hyper001() {
    local directory="${ConfigDir}/HYPER/HYPER001"

    mkdir -p "$directory/Etienne" || return 1

    atomic_capture "$directory/fstab" \
        cat /etc/fstab || return 1

    atomic_capture "$directory/smb.conf" \
        cat /etc/samba/smb.conf || return 1

    atomic_capture "$directory/crontab" \
        crontab -l || return 1

    rsync -a \
        --chown="${BackupUser}:${BackupGroup}" \
        --exclude='/HK/Logs/' \
        --exclude='/HK/RClone*.log' \
        "$HomeDir/" \
        "$directory/Etienne/" || return 1
}

run "Backing up HYPER001" backup_hyper001

# ============================================================
# ZFS SNAPSHOT
# ============================================================

create_snapshot() {
    local snapshot="${ZPool}@${SnapshotPrefix}-${RunDate}"

    check_share || return 1

    zfs snapshot "$snapshot" || return 1

    log "Created snapshot: $snapshot"
}

cleanup_snapshots() {
    local cutoff
    local snapshots
    local snapshot
    local creation
    local failed=0

    cutoff=$(date -d "$RetentionDays days ago" +%s) ||
        return 1

    snapshots=$(
        zfs list -H -p -t snapshot \
            -o name,creation -s creation -r "$ZPool"
    ) || return 1

    while IFS=$'\t' read -r snapshot creation; do

        [[ "$snapshot" == "${ZPool}@${SnapshotPrefix}-"* ]] ||
            continue

        [[ "$creation" =~ ^[0-9]+$ ]] || continue

        if (( creation < cutoff )); then

            log "Destroying snapshot: $snapshot"

            zfs destroy "$snapshot" || failed=1

        fi

    done <<< "$snapshots"

    return "$failed"
}

LocalBackupErrors=$Errors

if (( LocalBackupErrors == 0 )); then

    if run "Creating ZFS snapshot" create_snapshot; then
        run "Removing old HK ZFS snapshots" cleanup_snapshots
    fi

else

    log "WARNING: Local backup errors detected."
    log "Skipping snapshot creation and snapshot cleanup."

fi

# ============================================================
# S3 BACKUP
# ============================================================

sync_s3() {
    local directory="$1"

    check_share || return 1

    rclone sync \
        "${ShareDir}/${directory}" \
        "${S3Remote}/${directory}" \
        "${RcloneOptions[@]}" \
        --delete-after \
        --log-file="${LogDir}/RClone-${directory}-${RunDate}.log"
}

run "Synchronizing Medias with S3" \
    sync_s3 Medias

if (( LocalBackupErrors == 0 )); then

    run "Synchronizing Configurations with S3" \
        sync_s3 Configurations

else

    log "WARNING: Skipping configuration S3 synchronization"
    log "because one or more local backups failed."

fi

run "Synchronizing Documents with S3" \
    sync_s3 Documents

# ============================================================
# LOG RETENTION
# ============================================================

run "Removing expired backup logs" \
    find "$LogDir" \
    -maxdepth 1 \
    -type f \
    -name '*.log' \
    -mmin "+$((LogRetentionDays * 1440))" \
    -print -delete

run "Updating log ownership" \
    chown -R "$BackupUser:$BackupGroup" "$LogDir"

# ============================================================
# FINAL STATUS
# ============================================================

if (( Errors > 0 )); then
    exit 1
fi

exit 0
