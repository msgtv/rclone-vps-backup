#!/usr/bin/env bash
#
# rclone-vps-backup: create a compressed archive of configured paths and upload it
# to an rclone remote, then apply a retention policy.
#
# Usage: backup.sh [--config FILE] [--paths FILE] [--check|--dry-run]
#                  [--help] [--version]
#
set -Eeuo pipefail

readonly SCRIPT_VERSION="1.0.0"
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"

# Paths can be overridden by the environment or by command-line options.
CONFIG_FILE="${CONFIG_FILE:-$SCRIPT_DIR/config.conf}"
PATHS_FILE="${PATHS_FILE:-$SCRIPT_DIR/paths.txt}"

DRY_RUN=0
CHECK_ONLY=0

# Defaults. Values from the environment are preserved; the configuration file
# can override them (except for BACKUP_HOST, which normally stays empty and is
# resolved from the system hostname).
REMOTE="${REMOTE:-}"
REMOTE_DIR="${REMOTE_DIR:-}"
KEEP_LAST="${KEEP_LAST:-7}"
TEMP_DIR="${TEMP_DIR:-/var/tmp/rclone-vps-backup}"
TRANSFERS="${TRANSFERS:-2}"
COMPRESSION_LEVEL="${COMPRESSION_LEVEL:-6}"
LOCK_FILE="${LOCK_FILE:-/run/lock/rclone-vps-backup.lock}"
RCLONE_CONFIG="${RCLONE_CONFIG:-}"
BACKUP_HOST="${BACKUP_HOST:-}"

# Derived at runtime.
HOST=""
DATE=""
ARCHIVE=""
ARCHIVE_PATH=""
FILE_LIST=""
RETENTION_LIST=""
REMOTE_PATH=""
SIZE_BYTES=""
SIZE_HUMAN=""
BACKUP_PATHS=()
EXCLUDE_PATTERNS=()

log() {
    printf '%s\n' "$*"
}

warn() {
    printf 'WARNING: %s\n' "$*" >&2
}

die() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}

usage() {
    cat <<'EOF'
Usage: backup.sh [OPTIONS]

Options:
  --config FILE   Configuration file (default: ./config.conf)
  --paths FILE    List of paths to back up (default: ./paths.txt)
  --check         Validate configuration and paths, do not back up (offline)
  --dry-run       Show what would be backed up, do not create or upload (offline)
  --help          Show this help and exit
  --version       Show version and exit

Environment:
  CONFIG_FILE     Default configuration file
  PATHS_FILE      Default paths file
  BACKUP_HOST     Override the hostname used in archive names and remote paths
                  (default: the system hostname, e.g. node1.example.com)
EOF
}

parse_args() {
    while (( $# > 0 )); do
        case "$1" in
            --config)
                (( $# >= 2 )) || die "Option --config requires a value"
                CONFIG_FILE="$2"
                shift 2
                ;;
            --paths)
                (( $# >= 2 )) || die "Option --paths requires a value"
                PATHS_FILE="$2"
                shift 2
                ;;
            --check)
                CHECK_ONLY=1
                shift
                ;;
            --dry-run)
                DRY_RUN=1
                shift
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            --version)
                printf '%s\n' "$SCRIPT_VERSION"
                exit 0
                ;;
            --)
                shift
                break
                ;;
            *)
                die "Unknown option: $1 (try --help)"
                ;;
        esac
    done

    (( $# == 0 )) || die "Unexpected argument: $1"
}

contains_glob_metacharacters() {
    local value="$1"
    [[ "$value" == *'*'* || "$value" == *'?'* || "$value" == *'['* || "$value" == *\\* ]]
}

has_parent_segment() {
    local value="$1"
    [[ "/$value/" == *"/../"* ]]
}

validate_absolute_path() {
    local name="$1"
    local value="$2"

    [[ "$value" == /* ]] || die "$name must be an absolute path: $value"
    [[ "$value" != "/" ]] || die "$name cannot be /"
    has_parent_segment "$value" && die "$name cannot contain '..': $value"
    contains_glob_metacharacters "$value" && die "$name cannot contain wildcard characters: $value"
    return 0
}

load_config() {
    [[ -f "$CONFIG_FILE" ]] || die "Configuration file not found: $CONFIG_FILE"
    [[ -r "$CONFIG_FILE" ]] || die "Configuration file is not readable: $CONFIG_FILE"

    # Normalise CRLF line endings so a configuration edited on Windows works.
    # The configuration file is trusted local input (mode 600).
    # shellcheck disable=SC1090
    source <(tr -d '\r' < "$CONFIG_FILE")

    # rclone reads the configuration path from the environment.
    if [[ -n "$RCLONE_CONFIG" ]]; then
        export RCLONE_CONFIG
    else
        unset RCLONE_CONFIG 2>/dev/null || true
        RCLONE_CONFIG=""
    fi

    [[ -f "$PATHS_FILE" ]] || die "Paths file not found: $PATHS_FILE"
    [[ -r "$PATHS_FILE" ]] || die "Paths file is not readable: $PATHS_FILE"
}

validate_config() {
    [[ -n "$REMOTE" ]] || die "REMOTE must be configured"
    [[ "$REMOTE" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] ||
        die "REMOTE must be a plain rclone remote name (letters, digits, '.', '_', '-'): $REMOTE"

    [[ -n "$REMOTE_DIR" ]] || die "REMOTE_DIR must be configured"

    # Normalise remote directory: relative, no leading/trailing slashes.
    while [[ "$REMOTE_DIR" == /* ]]; do
        REMOTE_DIR="${REMOTE_DIR#/}"
    done
    while [[ "$REMOTE_DIR" == */ ]]; do
        REMOTE_DIR="${REMOTE_DIR%/}"
    done
    [[ -n "$REMOTE_DIR" ]] || die "REMOTE_DIR must not be empty or /"
    has_parent_segment "$REMOTE_DIR" && die "REMOTE_DIR cannot contain '..': $REMOTE_DIR"

    [[ "$KEEP_LAST" =~ ^[0-9]+$ ]] || die "KEEP_LAST must be a non-negative integer: $KEEP_LAST"
    [[ "$TRANSFERS" =~ ^[1-9][0-9]*$ ]] || die "TRANSFERS must be a positive integer: $TRANSFERS"
    [[ "$COMPRESSION_LEVEL" =~ ^[1-9]$ ]] || die "COMPRESSION_LEVEL must be between 1 and 9: $COMPRESSION_LEVEL"

    validate_absolute_path "TEMP_DIR" "$TEMP_DIR"
    validate_absolute_path "LOCK_FILE" "$LOCK_FILE"

    while [[ "$TEMP_DIR" == */ ]]; do
        TEMP_DIR="${TEMP_DIR%/}"
    done
    while [[ "$LOCK_FILE" == */ ]]; do
        LOCK_FILE="${LOCK_FILE%/}"
    done

    if [[ -n "$RCLONE_CONFIG" ]]; then
        [[ -f "$RCLONE_CONFIG" ]] || die "RCLONE_CONFIG file not found: $RCLONE_CONFIG"
        [[ -r "$RCLONE_CONFIG" ]] || die "RCLONE_CONFIG file is not readable: $RCLONE_CONFIG"
    fi

    if [[ -z "$BACKUP_HOST" ]]; then
        # Use the full hostname as configured on the system (usually an FQDN
        # such as node1.example.com), not the short name.
        BACKUP_HOST="$(hostname 2>/dev/null || true)"
        [[ -n "$BACKUP_HOST" ]] || die "Cannot determine hostname; set BACKUP_HOST"
    fi

    [[ "$BACKUP_HOST" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] ||
        die "Invalid hostname '$BACKUP_HOST' (letters, digits, '.', '_', '-')"

    HOST="$BACKUP_HOST"

    if (( ! CHECK_ONLY && ! DRY_RUN && EUID != 0 )); then
        warn "not running as root; files unreadable by this user will not be backed up"
    fi
}

path_is_within() {
    local path="$1"
    local parent="$2"
    [[ "$path" == "$parent" || "$path" == "$parent"/* ]]
}

parse_paths() {
    BACKUP_PATHS=()
    local -A seen=()
    local line path

    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%$'\r'}"

        [[ "$line" =~ ^[[:space:]]*$ ]] && continue
        [[ "$line" =~ ^[[:space:]]*# ]] && continue

        [[ "$line" == /* ]] || die "Path must be absolute: $line"
        [[ "$line" != "/" ]] || die "Path cannot be /"
        has_parent_segment "$line" && die "Path cannot contain '..': $line"
        [[ -e "$line" || -L "$line" ]] || die "Path does not exist: $line"

        if path_is_within "$line" "$TEMP_DIR"; then
            die "Path is inside TEMP_DIR ($TEMP_DIR): $line"
        fi
        if path_is_within "$TEMP_DIR" "$line"; then
            warn "TEMP_DIR ($TEMP_DIR) is inside backup path $line and will be excluded"
        fi

        if [[ -n "${seen[$line]+x}" ]]; then
            warn "Duplicate path skipped: $line"
            continue
        fi
        seen["$line"]=1
        BACKUP_PATHS+=("$line")
    done < "$PATHS_FILE"

    (( ${#BACKUP_PATHS[@]} > 0 )) || die "No paths to back up"
}

prepare_run() {
    DATE="$(date +%Y-%m-%d_%H-%M-%S)"
    ARCHIVE="${HOST}-${DATE}.tar.gz"
    ARCHIVE_PATH="$TEMP_DIR/$ARCHIVE"
    FILE_LIST="$TEMP_DIR/paths-$$.txt"
    RETENTION_LIST="$TEMP_DIR/retention-$$.txt"
    REMOTE_PATH="${REMOTE}:${REMOTE_DIR}/${HOST}"

    EXCLUDE_PATTERNS=("${TEMP_DIR#/}" "${LOCK_FILE#/}")
}

require_commands() {
    local cmd
    for cmd in tar gzip rclone flock stat; do
        command -v "$cmd" >/dev/null 2>&1 || die "Required command not found: $cmd"
    done
}

write_file_list() {
    : > "$FILE_LIST"
    local path
    for path in "${BACKUP_PATHS[@]}"; do
        printf '%s\0' "${path#/}" >> "$FILE_LIST"
        log "Added: $path"
    done
    [[ -s "$FILE_LIST" ]] || die "No paths to back up"
}

acquire_lock() {
    mkdir -p -- "$(dirname -- "$LOCK_FILE")" || die "Cannot create lock directory for $LOCK_FILE"

    exec 9>"$LOCK_FILE" || die "Cannot open lock file: $LOCK_FILE"
    flock -n 9 || die "Another backup is already running (lock: $LOCK_FILE)"
}

check_remote() {
    log "Checking remote ${REMOTE}..."

    rclone lsd "${REMOTE}:" >/dev/null 2>&1 ||
        die "rclone remote is unavailable: ${REMOTE}:"
}

create_archive() {
    log "Creating archive: $ARCHIVE"

    # Exclusions are positional in GNU tar, so they must precede
    # --files-from; otherwise tar ignores them and exits with an error.
    local -a args=(--create)

    local pattern
    for pattern in "${EXCLUDE_PATTERNS[@]}"; do
        args+=(--exclude="$pattern")
    done

    args+=(
        --use-compress-program="gzip -${COMPRESSION_LEVEL}"
        --file="$ARCHIVE_PATH"
        --directory=/
        --null
        --files-from="$FILE_LIST"
        --acls
        --xattrs
        --numeric-owner
    )

    tar "${args[@]}"

    log "Testing archive..."

    tar -tzf "$ARCHIVE_PATH" >/dev/null
}

report_archive_size() {
    SIZE_BYTES="$(stat -c '%s' -- "$ARCHIVE_PATH")"
    if command -v numfmt >/dev/null 2>&1; then
        SIZE_HUMAN="$(numfmt --to=iec-i --suffix=B "$SIZE_BYTES")"
    else
        SIZE_HUMAN="${SIZE_BYTES} bytes"
    fi
    log "Archive size: $SIZE_HUMAN ($SIZE_BYTES bytes)"
}

upload_archive() {
    log "Creating remote directory: $REMOTE_PATH"

    rclone mkdir "$REMOTE_PATH" || die "Cannot create remote directory: $REMOTE_PATH"

    log "Uploading archive..."

    rclone copyto \
        "$ARCHIVE_PATH" \
        "$REMOTE_PATH/$ARCHIVE" \
        --transfers "$TRANSFERS" \
        --checkers 4 \
        --retries 3 \
        --low-level-retries 10 \
        --log-level INFO ||
        die "Upload failed: $ARCHIVE"
}

verify_upload() {
    log "Verifying uploaded archive..."

    rclone check \
        "$TEMP_DIR" \
        "$REMOTE_PATH" \
        --include "$ARCHIVE" \
        --one-way ||
        die "Verification failed for uploaded archive: $ARCHIVE"
}

apply_retention() {
    if (( KEEP_LAST == 0 )); then
        log "KEEP_LAST=0: unlimited backup retention"
        return 0
    fi

    log "Applying retention policy: KEEP_LAST=$KEEP_LAST"

    : > "$RETENTION_LIST"
    rclone lsf "$REMOTE_PATH" --files-only > "$RETENTION_LIST" ||
        die "Cannot list remote backups in $REMOTE_PATH"

    local -a backups=()
    local name
    while IFS= read -r name || [[ -n "$name" ]]; do
        name="${name%$'\r'}"
        [[ -n "$name" ]] || continue
        [[ "$name" == "$HOST"-*.tar.gz ]] || continue
        backups+=("$name")
    done < "$RETENTION_LIST"

    local total="${#backups[@]}"
    log "Found backups for $HOST: $total"

    if (( total <= KEEP_LAST )); then
        return 0
    fi

    mapfile -t backups < <(printf '%s\n' "${backups[@]}" | LC_ALL=C sort -r)

    local -a failed=()
    local i old
    for (( i = KEEP_LAST; i < total; i++ )); do
        old="${backups[$i]}"
        [[ "$old" == "$ARCHIVE" ]] && continue

        log "Deleting old backup: $old"

        if ! rclone deletefile "$REMOTE_PATH/$old"; then
            failed+=("$old")
        fi
    done

    if (( ${#failed[@]} > 0 )); then
        die "Backup was uploaded, but retention failed for: ${failed[*]}"
    fi
}

cleanup() {
    [[ -n "${ARCHIVE_PATH:-}" ]] && rm -f -- "$ARCHIVE_PATH"
    [[ -n "${FILE_LIST:-}" ]] && rm -f -- "$FILE_LIST"
    [[ -n "${RETENTION_LIST:-}" ]] && rm -f -- "$RETENTION_LIST"
    return 0
}

on_error() {
    local rc=$1
    local line=$2
    local command=$3
    printf 'ERROR: command failed (exit %d) at line %s: %s\n' "$rc" "$line" "$command" >&2
    exit "$rc"
}

main() {
    parse_args "$@"
    load_config
    validate_config
    prepare_run
    parse_paths

    if (( CHECK_ONLY )); then
        log "Configuration OK: $CONFIG_FILE"
        log "Paths file: $PATHS_FILE"
        log "Paths configured: ${#BACKUP_PATHS[@]}"
        log "Remote not checked (offline mode)"
        return 0
    fi

    if (( DRY_RUN )); then
        log "DRY RUN: no archive will be created and nothing will be uploaded"
        log "Host: $HOST"
        log "Archive: $ARCHIVE_PATH"
        log "Remote: $REMOTE_PATH"
        local path
        for path in "${BACKUP_PATHS[@]}"; do
            log "Would back up: $path"
        done
        return 0
    fi

    trap 'on_error "$?" "$LINENO" "$BASH_COMMAND"' ERR
    trap cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    require_commands
    acquire_lock
    check_remote

    mkdir -p -- "$TEMP_DIR" || die "Cannot create TEMP_DIR: $TEMP_DIR"
    chmod 700 "$TEMP_DIR" || die "Cannot set permissions on TEMP_DIR: $TEMP_DIR"

    log
    log "=========================================="
    log "BACKUP START: $(date)"
    log "SERVER: $HOST"
    log "REMOTE: $REMOTE_PATH"
    log "=========================================="

    write_file_list

    create_archive
    report_archive_size
    upload_archive
    verify_upload

    log "UPLOAD SUCCESSFUL"

    apply_retention

    log "=========================================="
    log "BACKUP COMPLETED SUCCESSFULLY"
    log "Archive: $ARCHIVE"
    log "Size: $SIZE_HUMAN"
    log "Finished: $(date)"
    log "=========================================="
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
