#!/usr/bin/env bash
#
# Installer for the rclone-vps-backup systemd service and timer.
#
# Usage: install.sh [OPTIONS]
#
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"

INSTALL_DIR="${INSTALL_DIR:-/opt/rclone-vps-backup}"
SYSTEMD_DIR="${SYSTEMD_DIR:-/etc/systemd/system}"
SERVICE_NAME="${SERVICE_NAME:-rclone-vps-backup}"

ACTION="install"
FORCE_CONFIG=0
PURGE=0

log() {
    printf '%s\n' "$*"
}

die() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}

usage() {
    cat <<'EOF'
Usage: install.sh [OPTIONS]

Options:
  --uninstall       Remove the systemd units (and stop the timer)
  --purge           With --uninstall: also remove the installation directory
  --force-config    Overwrite an existing config.conf/paths.txt on reinstall
  --install-dir DIR Installation directory (default: /opt/rclone-vps-backup)
  --service-name N  systemd unit base name (default: rclone-vps-backup)
  --systemd-dir DIR systemd unit directory (default: /etc/systemd/system)
  --help            Show this help and exit

Environment overrides: INSTALL_DIR, SYSTEMD_DIR, SERVICE_NAME
EOF
}

parse_args() {
    while (( $# > 0 )); do
        case "$1" in
            --uninstall)
                ACTION="uninstall"
                shift
                ;;
            --purge)
                PURGE=1
                shift
                ;;
            --force-config)
                FORCE_CONFIG=1
                shift
                ;;
            --install-dir)
                (( $# >= 2 )) || die "Option --install-dir requires a value"
                INSTALL_DIR="$2"
                shift 2
                ;;
            --service-name)
                (( $# >= 2 )) || die "Option --service-name requires a value"
                SERVICE_NAME="$2"
                shift 2
                ;;
            --systemd-dir)
                (( $# >= 2 )) || die "Option --systemd-dir requires a value"
                SYSTEMD_DIR="$2"
                shift 2
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                die "Unknown option: $1 (try --help)"
                ;;
        esac
    done

    if (( PURGE == 1 )) && [[ "$ACTION" != "uninstall" ]]; then
        die "--purge can only be used with --uninstall"
    fi
}

require_root() {
    (( EUID == 0 )) || die "Run as root: sudo $0"
}

validate_settings() {
    [[ "$SERVICE_NAME" =~ ^[A-Za-z0-9][A-Za-z0-9_.@-]*$ ]] ||
        die "Invalid service name: $SERVICE_NAME"

    [[ "$INSTALL_DIR" == /* && "$INSTALL_DIR" != "/" ]] ||
        die "INSTALL_DIR must be an absolute path other than /: $INSTALL_DIR"
    [[ "$SYSTEMD_DIR" == /* && "$SYSTEMD_DIR" != "/" ]] ||
        die "SYSTEMD_DIR must be an absolute path other than /: $SYSTEMD_DIR"

    [[ "$INSTALL_DIR" != *[[:space:]%]* ]] ||
        die "INSTALL_DIR cannot contain whitespace or '%': $INSTALL_DIR"

    [[ -d /run/systemd/system ]] || die "systemd is not running on this host"
}

require_commands() {
    local cmd
    for cmd in bash install rclone tar gzip flock systemctl systemd-analyze tr; do
        command -v "$cmd" >/dev/null 2>&1 || die "Required command not found: $cmd"
    done
}

install_or_keep() {
    local src="$1"
    local dst="$2"
    local mode="$3"

    if [[ -e "$dst" && "$FORCE_CONFIG" -eq 0 ]]; then
        log "Keeping existing $dst (use --force-config to overwrite)"
        return 0
    fi

    if [[ -e "$dst" ]]; then
        local backup
        backup="${dst}.bak.$(date +%Y%m%d%H%M%S)"
        cp -p -- "$dst" "$backup" || die "Cannot back up $dst"
        log "Previous file saved as $backup"
    fi

    install -m "$mode" -- "$src" "$dst" || die "Cannot install $dst"
}

install_files() {
    local file
    for file in backup.sh config.conf paths.txt; do
        [[ -f "$SCRIPT_DIR/$file" ]] || die "Missing source file: $SCRIPT_DIR/$file"
    done

    log "[1/6] Installing files to $INSTALL_DIR"

    install -d -m 700 -- "$INSTALL_DIR" || die "Cannot create $INSTALL_DIR"
    install -m 700 -- "$SCRIPT_DIR/backup.sh" "$INSTALL_DIR/backup.sh" ||
        die "Cannot install backup.sh"

    install_or_keep "$SCRIPT_DIR/config.conf" "$INSTALL_DIR/config.conf" 600
    install_or_keep "$SCRIPT_DIR/paths.txt" "$INSTALL_DIR/paths.txt" 600
}

load_installed_config() {
    local installed_config="$INSTALL_DIR/config.conf"
    local installed_paths="$INSTALL_DIR/paths.txt"

    [[ -f "$installed_config" ]] || die "Installed configuration not found: $installed_config"
    [[ -f "$installed_paths" ]] || die "Installed paths file not found: $installed_paths"

    # The installed configuration is root-owned and trusted.
    # shellcheck disable=SC1090
    source <(tr -d '\r' < "$installed_config")

    RANDOMIZED_DELAY="${RANDOMIZED_DELAY:-}"
}

validate_installed_config() {
    log "[2/6] Validating configuration"

    if ! declare -p BACKUP_SCHEDULE >/dev/null 2>&1; then
        die "BACKUP_SCHEDULE is not configured in $INSTALL_DIR/config.conf"
    fi

    (( ${#BACKUP_SCHEDULE[@]} > 0 )) || die "BACKUP_SCHEDULE is empty"

    local schedule
    for schedule in "${BACKUP_SCHEDULE[@]}"; do
        [[ -n "$schedule" ]] || die "Empty schedule entry"
        [[ "$schedule" != *$'\n'* ]] || die "Schedule cannot contain a newline: $schedule"
        systemd-analyze calendar "$schedule" >/dev/null 2>&1 ||
            die "Invalid systemd OnCalendar expression: $schedule"
    done

    if [[ -n "$RANDOMIZED_DELAY" ]]; then
        systemd-analyze timespan "$RANDOMIZED_DELAY" >/dev/null 2>&1 ||
            die "Invalid RANDOMIZED_DELAY value: $RANDOMIZED_DELAY"
    fi

    "$BASH_BIN" "$INSTALL_DIR/backup.sh" \
        --check \
        --config "$INSTALL_DIR/config.conf" \
        --paths "$INSTALL_DIR/paths.txt" ||
        die "Installed configuration failed validation"
}

write_service_unit() {
    local service_file="$SYSTEMD_DIR/$SERVICE_NAME.service"

    log "[3/6] Creating $service_file"

    cat > "$service_file" <<EOF
[Unit]
Description=VPS Backup (rclone)
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
User=root
Group=root
WorkingDirectory=$INSTALL_DIR
ExecStart=$BASH_BIN $INSTALL_DIR/backup.sh

Nice=10
IOSchedulingClass=idle

StandardOutput=journal
StandardError=journal
SyslogIdentifier=$SERVICE_NAME

TimeoutStartSec=infinity
EOF
}

write_timer_unit() {
    local timer_file="$SYSTEMD_DIR/$SERVICE_NAME.timer"
    local schedule

    log "[4/6] Creating $timer_file"

    {
        cat <<EOF
[Unit]
Description=VPS Backup Schedule (rclone)

[Timer]
Persistent=true
AccuracySec=1s
Unit=$SERVICE_NAME.service
EOF

        for schedule in "${BACKUP_SCHEDULE[@]}"; do
            printf 'OnCalendar=%s\n' "$schedule"
        done

        if [[ -n "$RANDOMIZED_DELAY" ]]; then
            printf 'RandomizedDelaySec=%s\n' "$RANDOMIZED_DELAY"
        fi

        cat <<'EOF'

[Install]
WantedBy=timers.target
EOF
    } > "$timer_file" || die "Cannot write $timer_file"
}

enable_units() {
    log "[5/6] Enabling systemd units"

    systemctl daemon-reload || die "systemctl daemon-reload failed"
    systemctl enable "$SERVICE_NAME.timer" || die "Cannot enable $SERVICE_NAME.timer"
    systemctl restart "$SERVICE_NAME.timer" || die "Cannot start $SERVICE_NAME.timer"
    systemctl is-active --quiet "$SERVICE_NAME.timer" ||
        die "Timer is not active: $SERVICE_NAME.timer"
}

print_summary() {
    local schedule

    log "[6/6] Installation completed"
    log
    log "Installation: $INSTALL_DIR"
    log "Service:      $SERVICE_NAME.service"
    log "Timer:        $SERVICE_NAME.timer"
    log "Rclone config: ${RCLONE_CONFIG:-<rclone default>}"
    log
    log "Configured schedules:"
    for schedule in "${BACKUP_SCHEDULE[@]}"; do
        log "  - $schedule"
    done
    [[ -n "$RANDOMIZED_DELAY" ]] && log "  randomized delay: $RANDOMIZED_DELAY"
    log
    systemctl list-timers --all --no-pager "$SERVICE_NAME.timer" || true
    log
    log "Useful commands:"
    log "  systemctl status $SERVICE_NAME.timer"
    log "  systemctl start $SERVICE_NAME.service"
    log "  journalctl -u $SERVICE_NAME.service -f"
    log "  $INSTALL_DIR/backup.sh --check"
    log "  $INSTALL_DIR/backup.sh --dry-run"
}

uninstall_units() {
    log "Stopping and disabling $SERVICE_NAME.timer"

    systemctl disable --now "$SERVICE_NAME.timer" 2>/dev/null || true
    systemctl stop "$SERVICE_NAME.service" 2>/dev/null || true

    rm -f -- "$SYSTEMD_DIR/$SERVICE_NAME.service" "$SYSTEMD_DIR/$SERVICE_NAME.timer"
    systemctl daemon-reload || die "systemctl daemon-reload failed"
    systemctl reset-failed "$SERVICE_NAME.service" 2>/dev/null || true

    if (( PURGE == 1 )); then
        [[ "$INSTALL_DIR" != "/" && -n "$INSTALL_DIR" ]] || die "Refusing to remove INSTALL_DIR"
        log "Removing $INSTALL_DIR"
        rm -rf -- "$INSTALL_DIR"
    fi

    log "Uninstallation completed"
}

main() {
    parse_args "$@"

    require_root
    validate_settings

    if [[ "$ACTION" == "uninstall" ]]; then
        command -v systemctl >/dev/null 2>&1 || die "Required command not found: systemctl"
        uninstall_units
        return 0
    fi

    require_commands

    BASH_BIN="$(command -v bash)" || die "Cannot locate bash"
    [[ "$BASH_BIN" == /* ]] || die "Unexpected bash path: $BASH_BIN"

    log "=========================================="
    log "RCLONE-VPS-BACKUP INSTALLER"
    log "=========================================="

    install_files
    load_installed_config
    validate_installed_config
    write_service_unit
    write_timer_unit
    enable_units
    print_summary
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
