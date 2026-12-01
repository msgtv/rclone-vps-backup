#!/usr/bin/env bash
#
# Test suite for backup.sh. Runs without root, rclone, or systemd:
# rclone and flock are replaced by stubs from tests/stubs.
#
set -Eeuo pipefail

TEST_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
PROJECT_DIR="$(cd -- "$TEST_DIR/.." && pwd -P)"
BACKUP_SH="$PROJECT_DIR/backup.sh"

TMP_ROOT="$(mktemp -d)"
STUBS_DIR="$TMP_ROOT/stubs"
PASS=0
FAIL=0

cleanup() {
    rm -rf -- "$TMP_ROOT"
}
trap cleanup EXIT

fail() {
    printf 'ASSERTION FAILED: %s\n' "$*" >&2
    exit 1
}

new_case() {
    local name="$1"
    local dir="$TMP_ROOT/cases/$name"
    mkdir -p -- "$dir"
    printf '%s\n' "$dir"
}

setup_stubs() {
    mkdir -p -- "$STUBS_DIR"
    install -m 755 -- "$TEST_DIR/stubs/rclone" "$STUBS_DIR/rclone"
    install -m 755 -- "$TEST_DIR/stubs/flock" "$STUBS_DIR/flock"
}

run_backup() {
    local dir="$1"
    shift
    local -a env_vars=(
        "PATH=${TEST_PATH_PREFIX:-}${STUBS_DIR}:${PATH}"
        "RCLONE_STUB_REMOTE_ROOT=$dir/remote"
        "RCLONE_STUB_LOG=$dir/rclone.log"
    )

    # TEST_UNSET_BACKUP_HOST leaves the hostname resolution to the script.
    if [[ -z "${TEST_UNSET_BACKUP_HOST:-}" ]]; then
        env_vars+=("BACKUP_HOST=${TEST_BACKUP_HOST:-testhost}")
    fi

    env -u BACKUP_HOST "${env_vars[@]}" bash "$BACKUP_SH" "$@"
}

write_hostname_stub() {
    local dir="$1"

    mkdir -p -- "$dir/bin"
    cat > "$dir/bin/hostname" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "${HOSTNAME_STUB_OUTPUT-}"
exit "${HOSTNAME_STUB_RC:-0}"
EOF
    chmod 755 "$dir/bin/hostname"
}

write_config() {
    local dir="$1"
    local keep="${2:-7}"
    local temp="${3:-}"

    [[ -n "$temp" ]] || temp="$dir/tmp"

    cat > "$dir/config.conf" <<EOF
RCLONE_CONFIG=""
REMOTE="test"
REMOTE_DIR="backups"
KEEP_LAST=$keep
TEMP_DIR="$temp"
TRANSFERS=1
COMPRESSION_LEVEL=1
LOCK_FILE="$dir/lock/rclone-vps-backup.lock"
BACKUP_SCHEDULE=("*-*-* 03:00:00")
EOF
}

write_paths() {
    local dir="$1"
    shift
    printf '%s\n' "$@" > "$dir/paths.txt"
}

expect_failure() {
    local dir="$1"
    local pattern="$2"
    shift 2

    if run_backup "$dir" "$@" > "$dir/out.log" 2>&1; then
        fail "expected failure but command succeeded: $*"
    fi

    if ! grep -qF -- "$pattern" "$dir/out.log"; then
        sed 's/^/    /' "$dir/out.log" >&2
        fail "expected output to contain: $pattern"
    fi
}

assert_file() {
    [[ -f "$1" ]] || fail "expected file: $1"
}

assert_no_file() {
    [[ ! -e "$1" ]] || fail "expected no file: $1"
}

test_help_and_version() {
    local dir
    dir="$(new_case help)"

    bash "$BACKUP_SH" --help > "$dir/help.txt" 2>&1
    grep -q 'Usage: backup.sh' "$dir/help.txt" || fail "--help output"

    bash "$BACKUP_SH" --version > "$dir/version.txt" 2>&1
    grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$' "$dir/version.txt" || fail "--version output"
}

test_check_ok() {
    local dir
    dir="$(new_case check_ok)"

    mkdir -p -- "$dir/src"
    printf 'data\n' > "$dir/src/file.txt"
    write_paths "$dir" "$dir/src"
    write_config "$dir"

    run_backup "$dir" --check \
        --config "$dir/config.conf" \
        --paths "$dir/paths.txt" > "$dir/out.log" 2>&1

    grep -q 'Configuration OK' "$dir/out.log" || fail "--check did not validate"
    assert_no_file "$dir/tmp"
    assert_no_file "$dir/rclone.log"
}

test_dry_run() {
    local dir
    dir="$(new_case dry_run)"

    mkdir -p -- "$dir/src"
    printf 'data\n' > "$dir/src/file.txt"
    write_paths "$dir" "$dir/src"
    write_config "$dir"

    run_backup "$dir" --dry-run \
        --config "$dir/config.conf" \
        --paths "$dir/paths.txt" > "$dir/out.log" 2>&1

    grep -q 'DRY RUN' "$dir/out.log" || fail "dry-run banner missing"
    grep -q 'testhost-' "$dir/out.log" || fail "archive name missing"
    assert_no_file "$dir/tmp"
    assert_no_file "$dir/rclone.log"
}

test_full_backup() {
    local dir remote_dir archive listing
    dir="$(new_case full_backup)"

    mkdir -p -- "$dir/src"
    printf 'important data\n' > "$dir/src/file.txt"
    write_paths "$dir" "$dir/src"
    write_config "$dir" 3

    run_backup "$dir" \
        --config "$dir/config.conf" \
        --paths "$dir/paths.txt" > "$dir/out.log" 2>&1

    grep -q 'BACKUP COMPLETED SUCCESSFULLY' "$dir/out.log" || fail "backup did not complete"

    remote_dir="$dir/remote/backups/testhost"
    archive="$(find "$remote_dir" -maxdepth 1 -type f -name 'testhost-*.tar.gz' -print -quit)"
    [[ -n "$archive" ]] || fail "archive was not uploaded"
    assert_file "$archive"

    listing="$dir/listing.txt"
    tar -tzf "$archive" > "$listing"
    grep -q 'src/file.txt' "$listing" || fail "backed up file missing from archive"

    grep -q 'rclone copyto' "$dir/rclone.log" || fail "copyto was not called"
    grep -q 'rclone check' "$dir/rclone.log" || fail "check was not called"

    [[ -z "$(find "$dir/tmp" -maxdepth 1 -type f -name '*.tar.gz' -print -quit)" ]] ||
        fail "temporary archive was not removed"
}

test_retention() {
    local dir remote_dir file
    dir="$(new_case retention)"

    mkdir -p -- "$dir/src" "$dir/remote/backups/testhost"
    printf 'data\n' > "$dir/src/file.txt"
    write_paths "$dir" "$dir/src"
    write_config "$dir" 2

    for file in \
        testhost-2020-01-01_00-00-00.tar.gz \
        testhost-2021-01-01_00-00-00.tar.gz \
        testhost-2022-01-01_00-00-00.tar.gz; do
        : > "$dir/remote/backups/testhost/$file"
    done

    run_backup "$dir" \
        --config "$dir/config.conf" \
        --paths "$dir/paths.txt" > "$dir/out.log" 2>&1

    remote_dir="$dir/remote/backups/testhost"
    assert_file "$remote_dir/testhost-2022-01-01_00-00-00.tar.gz"
    assert_no_file "$remote_dir/testhost-2021-01-01_00-00-00.tar.gz"
    assert_no_file "$remote_dir/testhost-2020-01-01_00-00-00.tar.gz"

    local -a remaining=()
    mapfile -t remaining < <(find "$remote_dir" -maxdepth 1 -type f -name 'testhost-*.tar.gz')
    (( ${#remaining[@]} == 2 )) || fail "expected 2 backups, found ${#remaining[@]}"
}

test_retention_unlimited() {
    local dir remote_dir file
    dir="$(new_case retention_unlimited)"

    mkdir -p -- "$dir/src" "$dir/remote/backups/testhost"
    printf 'data\n' > "$dir/src/file.txt"
    write_paths "$dir" "$dir/src"
    write_config "$dir" 0

    for file in testhost-2020-01-01_00-00-00.tar.gz testhost-2021-01-01_00-00-00.tar.gz; do
        : > "$dir/remote/backups/testhost/$file"
    done

    run_backup "$dir" \
        --config "$dir/config.conf" \
        --paths "$dir/paths.txt" > "$dir/out.log" 2>&1

    remote_dir="$dir/remote/backups/testhost"
    assert_file "$remote_dir/testhost-2020-01-01_00-00-00.tar.gz"
    assert_file "$remote_dir/testhost-2021-01-01_00-00-00.tar.gz"
    grep -q 'unlimited' "$dir/out.log" || fail "unlimited retention message missing"
}

test_retention_list_failure() {
    local dir
    dir="$(new_case retention_list_failure)"

    mkdir -p -- "$dir/src"
    printf 'data\n' > "$dir/src/file.txt"
    write_paths "$dir" "$dir/src"
    write_config "$dir" 1

    export RCLONE_STUB_FAIL_LSF=1
    expect_failure "$dir" "Cannot list remote backups" \
        --config "$dir/config.conf" \
        --paths "$dir/paths.txt"
}

test_remote_unavailable() {
    local dir
    dir="$(new_case remote_unavailable)"

    mkdir -p -- "$dir/src"
    printf 'data\n' > "$dir/src/file.txt"
    write_paths "$dir" "$dir/src"
    write_config "$dir"

    export RCLONE_STUB_FAIL_LSD=1
    expect_failure "$dir" "rclone remote is unavailable" \
        --config "$dir/config.conf" \
        --paths "$dir/paths.txt"
}

test_self_exclusion() {
    local dir temp archive listing temp_rel
    dir="$(new_case self_exclusion)"

    mkdir -p -- "$dir/src"
    printf 'data\n' > "$dir/src/file.txt"
    temp="$dir/src/tmp"
    write_paths "$dir" "$dir/src"
    write_config "$dir" 3 "$temp"

    run_backup "$dir" \
        --config "$dir/config.conf" \
        --paths "$dir/paths.txt" > "$dir/out.log" 2>&1

    grep -q 'will be excluded' "$dir/out.log" || fail "self-exclusion warning missing"

    archive="$(find "$dir/remote/backups/testhost" -maxdepth 1 -type f -name '*.tar.gz' -print -quit)"
    [[ -n "$archive" ]] || fail "archive missing"

    listing="$dir/listing.txt"
    tar -tzf "$archive" > "$listing"
    grep -q 'src/file.txt' "$listing" || fail "source file missing"

    temp_rel="${temp#/}"
    if grep -F -- "$temp_rel" "$listing" >/dev/null; then
        fail "temporary directory was included in the archive"
    fi
}

test_crlf_config_and_paths() {
    local dir file
    dir="$(new_case crlf)"

    mkdir -p -- "$dir/src"
    printf 'data\n' > "$dir/src/file.txt"
    write_paths "$dir" "$dir/src"
    write_config "$dir"

    for file in config.conf paths.txt; do
        sed 's/$/\r/' "$dir/$file" > "$dir/$file.crlf"
        mv -- "$dir/$file.crlf" "$dir/$file"
    done

    run_backup "$dir" --check \
        --config "$dir/config.conf" \
        --paths "$dir/paths.txt" > "$dir/out.log" 2>&1

    grep -q 'Configuration OK' "$dir/out.log" || fail "CRLF configuration was rejected"
}

test_invalid_keep_last() {
    local dir
    dir="$(new_case invalid_keep_last)"

    mkdir -p -- "$dir/src"
    printf 'data\n' > "$dir/src/file.txt"
    write_paths "$dir" "$dir/src"
    write_config "$dir"
    sed -i.bak 's/^KEEP_LAST=.*/KEEP_LAST=abc/' "$dir/config.conf"

    expect_failure "$dir" "KEEP_LAST must be a non-negative integer" \
        --config "$dir/config.conf" \
        --paths "$dir/paths.txt"
}

test_invalid_remote_name() {
    local dir
    dir="$(new_case invalid_remote_name)"

    mkdir -p -- "$dir/src"
    printf 'data\n' > "$dir/src/file.txt"
    write_paths "$dir" "$dir/src"
    write_config "$dir"
    sed -i.bak 's/^REMOTE=.*/REMOTE="bad:name"/' "$dir/config.conf"

    expect_failure "$dir" "plain rclone remote name" \
        --config "$dir/config.conf" \
        --paths "$dir/paths.txt"
}

test_relative_temp_dir() {
    local dir
    dir="$(new_case relative_temp_dir)"

    mkdir -p -- "$dir/src"
    printf 'data\n' > "$dir/src/file.txt"
    write_paths "$dir" "$dir/src"
    write_config "$dir"
    sed -i.bak 's|^TEMP_DIR=.*|TEMP_DIR="relative/tmp"|' "$dir/config.conf"

    expect_failure "$dir" "TEMP_DIR must be an absolute path" \
        --config "$dir/config.conf" \
        --paths "$dir/paths.txt"
}

test_missing_path() {
    local dir
    dir="$(new_case missing_path)"

    mkdir -p -- "$dir/src"
    write_paths "$dir" "$dir/src" "$dir/does-not-exist"
    write_config "$dir"

    expect_failure "$dir" "Path does not exist" \
        --config "$dir/config.conf" \
        --paths "$dir/paths.txt"
}

test_path_traversal() {
    local dir
    dir="$(new_case path_traversal)"

    mkdir -p -- "$dir/src"
    write_paths "$dir" "$dir/src/../src"
    write_config "$dir"

    expect_failure "$dir" "cannot contain '..'" \
        --config "$dir/config.conf" \
        --paths "$dir/paths.txt"
}

test_root_path() {
    local dir
    dir="$(new_case root_path)"

    mkdir -p -- "$dir/src"
    write_paths "$dir" "/"
    write_config "$dir"

    expect_failure "$dir" "Path cannot be /" \
        --config "$dir/config.conf" \
        --paths "$dir/paths.txt"
}

test_path_inside_temp() {
    local dir
    dir="$(new_case path_inside_temp)"

    mkdir -p -- "$dir/tmp/data"
    write_paths "$dir" "$dir/tmp/data"
    write_config "$dir"

    expect_failure "$dir" "inside TEMP_DIR" \
        --config "$dir/config.conf" \
        --paths "$dir/paths.txt"
}

test_duplicate_paths() {
    local dir
    dir="$(new_case duplicate_paths)"

    mkdir -p -- "$dir/src"
    printf 'data\n' > "$dir/src/file.txt"
    write_paths "$dir" "$dir/src" "$dir/src"
    write_config "$dir"

    run_backup "$dir" --check \
        --config "$dir/config.conf" \
        --paths "$dir/paths.txt" > "$dir/out.log" 2>&1

    grep -q 'Duplicate path skipped' "$dir/out.log" || fail "duplicate warning missing"
    grep -q 'Configuration OK' "$dir/out.log" || fail "duplicate paths caused failure"
}

test_invalid_hostname() {
    local dir
    dir="$(new_case invalid_hostname)"

    mkdir -p -- "$dir/src"
    printf 'data\n' > "$dir/src/file.txt"
    write_paths "$dir" "$dir/src"
    write_config "$dir"

    if PATH="$STUBS_DIR:$PATH" \
        BACKUP_HOST='bad*host' \
        RCLONE_STUB_REMOTE_ROOT="$dir/remote" \
        RCLONE_STUB_LOG="$dir/rclone.log" \
        bash "$BACKUP_SH" --check \
        --config "$dir/config.conf" \
        --paths "$dir/paths.txt" > "$dir/out.log" 2>&1; then
        fail "invalid hostname was accepted"
    fi

    grep -qF 'Invalid hostname' "$dir/out.log" || fail "invalid hostname message missing"
}

test_full_hostname() {
    local dir
    dir="$(new_case full_hostname)"

    mkdir -p -- "$dir/src"
    printf 'data\n' > "$dir/src/file.txt"
    write_paths "$dir" "$dir/src"
    write_config "$dir"
    write_hostname_stub "$dir"

    export HOSTNAME_STUB_OUTPUT="node1.example.com"
    export TEST_UNSET_BACKUP_HOST=1
    export TEST_PATH_PREFIX="$dir/bin:"

    run_backup "$dir" --dry-run \
        --config "$dir/config.conf" \
        --paths "$dir/paths.txt" > "$dir/out.log" 2>&1

    grep -qF 'node1.example.com-' "$dir/out.log" ||
        fail "full hostname not used in archive name"
    grep -qF 'backups/node1.example.com' "$dir/out.log" ||
        fail "full hostname not used in remote path"
}

test_missing_hostname() {
    local dir
    dir="$(new_case missing_hostname)"

    mkdir -p -- "$dir/src"
    printf 'data\n' > "$dir/src/file.txt"
    write_paths "$dir" "$dir/src"
    write_config "$dir"
    write_hostname_stub "$dir"

    export HOSTNAME_STUB_OUTPUT=""
    export TEST_UNSET_BACKUP_HOST=1
    export TEST_PATH_PREFIX="$dir/bin:"

    if run_backup "$dir" --check \
        --config "$dir/config.conf" \
        --paths "$dir/paths.txt" > "$dir/out.log" 2>&1; then
        fail "empty hostname was accepted"
    fi

    grep -qF 'Cannot determine hostname' "$dir/out.log" ||
        fail "hostname error message missing"
}

test_unknown_option() {
    local dir
    dir="$(new_case unknown_option)"
    write_config "$dir"

    if bash "$BACKUP_SH" --no-such-option > "$dir/out.log" 2>&1; then
        fail "unknown option was accepted"
    fi

    grep -q 'Unknown option' "$dir/out.log" || fail "unknown option message missing"
}

test_missing_config() {
    local dir
    dir="$(new_case missing_config)"
    write_paths "$dir" "/tmp"

    if bash "$BACKUP_SH" --check \
        --config "$dir/does-not-exist.conf" \
        --paths "$dir/paths.txt" > "$dir/out.log" 2>&1; then
        fail "missing config was accepted"
    fi

    grep -q 'Configuration file not found' "$dir/out.log" || fail "missing config message missing"
}

test_install_help() {
    local dir
    dir="$(new_case install_help)"

    bash "$PROJECT_DIR/install.sh" --help > "$dir/help.txt" 2>&1
    grep -q 'Usage: install.sh' "$dir/help.txt" || fail "install --help output"
}

test_install_arg_validation() {
    local dir
    dir="$(new_case install_args)"

    if bash "$PROJECT_DIR/install.sh" --purge > "$dir/out.log" 2>&1; then
        fail "--purge without --uninstall was accepted"
    fi
    grep -q -- '--purge can only be used with --uninstall' "$dir/out.log" ||
        fail "purge validation message missing"

    if bash "$PROJECT_DIR/install.sh" --bogus > "$dir/out2.log" 2>&1; then
        fail "unknown install option was accepted"
    fi
    grep -q 'Unknown option' "$dir/out2.log" || fail "unknown install option message missing"
}

run_case() {
    local name="$1"
    local out="$TMP_ROOT/logs/$name.log"

    mkdir -p -- "$TMP_ROOT/logs"

    if ( set -Eeuo pipefail; "test_$name" ) > "$out" 2>&1; then
        printf 'ok   %s\n' "$name"
        PASS=$((PASS + 1))
    else
        printf 'FAIL %s\n' "$name"
        sed 's/^/    /' "$out" >&2
        FAIL=$((FAIL + 1))
    fi
}

main() {
    setup_stubs

    local test
    for test in \
        help_and_version \
        check_ok \
        dry_run \
        full_backup \
        retention \
        retention_unlimited \
        retention_list_failure \
        remote_unavailable \
        self_exclusion \
        crlf_config_and_paths \
        invalid_keep_last \
        invalid_remote_name \
        relative_temp_dir \
        missing_path \
        path_traversal \
        root_path \
        path_inside_temp \
        duplicate_paths \
        invalid_hostname \
        full_hostname \
        missing_hostname \
        unknown_option \
        missing_config \
        install_help \
        install_arg_validation; do
        run_case "$test"
    done

    printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
    (( FAIL == 0 ))
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
