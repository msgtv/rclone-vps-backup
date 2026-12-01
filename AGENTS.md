# AGENTS.md

Instructions for AI agents and developers working on this repository.

## What this project is

A small, dependency-light backup tool for Debian/Ubuntu VPS hosts:

- `backup.sh` builds a full `tar.gz` archive of configured paths, uploads it to an
  rclone remote, verifies the upload, and applies a retention policy.
- `install.sh` installs the tool under `/opt/rclone-vps-backup` and manages a systemd
  service/timer.
- Everything runs as root under systemd; there is no daemon, database, or
  external service owned by this project.

Keep the project simple. It is intentionally a pair of Bash scripts plus a test
harness, not a framework.

## Repository layout

| Path | Purpose |
|---|---|
| `backup.sh` | Runtime: CLI, config loading, validation, archive, upload, verify, retention. |
| `install.sh` | Installer: copies files, validates config, generates systemd units, uninstall. |
| `config.conf` | Configuration template, copied to the install dir on first install. Sourced as Bash. |
| `paths.txt` | Absolute paths to back up, one per line; `#` comments and blank lines ignored. |
| `Makefile` | Developer entry points: `check`, `lint`, `test`, `ci`, `install`, `uninstall`, `dry-run`. |
| `tests/run.sh` | Self-contained test suite; no root, network, rclone, or systemd required. |
| `tests/stubs/` | `rclone` and `flock` stubs used by tests. |
| `.github/workflows/ci.yml` | CI: installs shellcheck and runs `make ci`. |
| `README.md` | User documentation (Russian). |
| `AGENTS.md` | This file (English). |

Installed layout: `/opt/rclone-vps-backup/{backup.sh,config.conf,paths.txt}`,
`/etc/systemd/system/rclone-vps-backup.{service,timer}`.

## Runtime flow (backup.sh)

1. `parse_args` — `--config`, `--paths`, `--check`, `--dry-run`, `--help`, `--version`.
2. `load_config` — sources `config.conf` with CR removed; only then exports
   `RCLONE_CONFIG` to rclone (or unsets it to use rclone's default).
3. `validate_config` — validates every setting, normalises `REMOTE_DIR`,
   `TEMP_DIR`, `LOCK_FILE`, and resolves/validates the hostname.
4. `prepare_run` — derives archive name, temp paths, remote path, exclusions.
5. `parse_paths` — validates paths, deduplicates, rejects `/` and `..`.
6. `--check`/`--dry-run` stop here (offline).
7. `acquire_lock` → `check_remote` → create `TEMP_DIR` → `write_file_list`.
8. `create_archive` → `report_archive_size` → `upload_archive` → `verify_upload`.
9. `apply_retention` — lists remote files, filters by host prefix, sorts names
   descending, deletes everything beyond `KEEP_LAST`.
10. `EXIT` trap removes only files created by this run.

Non-obvious invariants:

- GNU tar treats `--exclude` positionally. Exclusions must come **before**
  `--files-from`, otherwise tar ignores them and exits non-zero.
- The archive is excluded from itself by excluding `TEMP_DIR`. Never remove this
  without replacing it with equivalent protection.
- `flock` is acquired on a dedicated lock file, not the temp directory.
- `RCLONE_CONFIG` must be exported after config loading; otherwise a non-default
  rclone config is silently ignored.
- Hostname is used in archive names and remote paths; it is taken verbatim from
  `hostname` (full name, not `hostname -s`) and must match
  `^[A-Za-z0-9][A-Za-z0-9._-]*$` to prevent glob/path injection.
- `KEEP_LAST=0` means unlimited retention.

## Installer flow (install.sh)

1. Parse options (`--uninstall`, `--purge`, `--force-config`, `--install-dir`,
   `--service-name`, `--systemd-dir`, `--help`).
2. Require root and running systemd.
3. Copy `backup.sh` (mode 700); copy `config.conf`/`paths.txt` only if absent,
   unless `--force-config` (old files are kept as `*.bak.<timestamp>`).
4. Source the installed config and validate `BACKUP_SCHEDULE` with
   `systemd-analyze calendar`, and `RANDOMIZED_DELAY` with `systemd-analyze timespan`.
5. Validate the installed config by running `backup.sh --check` (single source of
   truth for runtime validation).
6. Generate units. `OnCalendar=` lines must be inside `[Timer]`, before
   `[Install]`. Putting them after `[Install]` makes systemd ignore them.
7. `daemon-reload`, enable and restart the timer, verify it is active.

Reinstall must preserve user configuration. Do not change that behaviour without
an explicit opt-in flag.

## Tech stack and compatibility

- Bash 4.4+ (`set -Eeuo pipefail`, arrays, associative arrays, `mapfile`).
- GNU tar (uses `--acls`, `--xattrs`, `--numeric-owner`, `--use-compress-program`).
- GNU coreutils (`install`, `stat`, `numfmt`, `tr`), gzip, `flock`.
- systemd 240+ (`OnCalendar`, `RandomizedDelaySec`, timers).
- rclone with any backend; Google Drive is only an example.
- No package manager, runtime libraries, Python/Node, or compiled code.
- Target OS: Debian 12 / Ubuntu 22.04+; avoid Bash 5-only syntax and GNU-only
  flags that are not already used.

## Coding rules

- Keep strict mode; do not disable `set -e`/`set -u` globally.
- Quote expansions; use arrays for argument lists; never build commands as strings.
- Use `die "message"` for fatal errors (message goes to stderr) and return
  non-zero on failure. Do not silently skip failed uploads, checks, or deletions.
- Keep functions small and single-purpose; add new behaviour as a function and
  call it from `main`.
- Keep user-facing logs and comments in English. README stays Russian; AGENTS.md
  stays English.
- Preserve existing config keys and defaults. New keys must be optional with a
  safe default and documented in `config.conf` and `README.md`.
- Prefer a new validation + test over defensive `|| true` swallowing.
- No new runtime dependencies without a strong reason; no abstractions for a
  single caller.
- Do not store secrets, rclone configs, hostnames, or credentials in the repo.
  `.env` is ignored and must not be reintroduced.
- Files must stay LF (`.gitattributes` enforces this). Test CRLF handling when
  touching config/paths parsing.

## Adding a feature or config option

1. Decide whether it belongs in `backup.sh`, `install.sh`, or both.
2. Add the default in `backup.sh` (`VAR="${VAR:-default}"`) so the environment
   override still works.
3. Validate it in `validate_config` (or `validate_settings` for installer-only
   options) with a precise error message.
4. Use it; keep the existing code path working when the option is unset.
5. Add a test in `tests/run.sh` (positive and, where relevant, negative case).
6. Document the key in `config.conf` and the table in `README.md`.
7. Run `make ci` (shellcheck must be installed).

If a change affects archive contents, retention, or units, also run the manual
integration scenario on a throwaway Debian VM with systemd and a local rclone
remote.

## Testing and verification

Automated (inside the repo, no root/network):

```bash
make check    # bash -n for all scripts including stubs
make lint     # shellcheck -x, uses .shellcheckrc
make test     # bash tests/run.sh
make ci       # all of the above
```

Rules for tests:

- Every bug fix or new behaviour gets a regression test.
- Tests must be hermetic: use `mktemp -d`, the stubs, and cleanup via `trap`.
- Do not require root, rclone, systemd, or network in `tests/run.sh`.
- Simulate failures through stub environment variables
  (`RCLONE_STUB_FAIL_LSD`, `RCLONE_STUB_FAIL_LSF`) instead of editing stubs ad hoc.
- Keep the test harness plain Bash; do not introduce bats or other dependencies.

Manual integration (requires a disposable Debian VM with systemd and passwordless
sudo; never commit its address or credentials):

1. Install `rclone`; create a local backend config: `[test] type = local`.
2. Point a test config at a small temp directory and a relative `REMOTE_DIR`.
3. Run `backup.sh` end to end and verify the archive on the "remote".
4. `sudo make install` with `INSTALL_DIR`/`SERVICE_NAME` overrides; check
   `systemctl cat <name>.timer`, `systemctl list-timers`, run the service manually,
   inspect `journalctl`.
5. Re-run the installer and confirm existing config is preserved.
6. Run `install.sh --uninstall --purge` and confirm units and files are gone.

Do not claim checks passed unless they were actually executed. If a check cannot
run in the current environment, say so explicitly in the final report.

## Commands

```bash
sudo ./install.sh                 # install/update
sudo ./install.sh --force-config  # overwrite config/paths (keeps *.bak.*)
sudo ./install.sh --uninstall     # remove units
sudo ./install.sh --uninstall --purge

backup.sh --check                 # offline validation
backup.sh --dry-run               # show plan
sudo /opt/rclone-vps-backup/backup.sh    # manual backup

systemctl list-timers rclone-vps-backup.timer
journalctl -u rclone-vps-backup.service -f
```

## Do not

- Do not add a shared library/module just to avoid one function reuse between two
  scripts; the installer already reuses runtime validation via `--check`.
- Do not hardcode personal paths, usernames, remote names, or credentials.
- Do not overwrite installed config on reinstall.
- Do not move `OnCalendar` outside `[Timer]`.
- Do not run backups as a non-root user in production: some paths will be
  unreadable and the result will be incomplete.
- Do not commit generated archives, logs, `.env`, or real rclone configs.
