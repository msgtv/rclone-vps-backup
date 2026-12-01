SHELL := /bin/sh

SCRIPTS := backup.sh install.sh tests/run.sh tests/stubs/rclone tests/stubs/flock
CONFIG ?= config.conf
PATHS ?= paths.txt

.PHONY: help check lint test ci install uninstall dry-run

help: ## Show available targets
	@awk 'BEGIN {FS = ":.*?## "} /^[a-zA-Z_-]+:.*?## / {printf "  %-12s %s\n", $$1, $$2}' $(MAKEFILE_LIST)

check: ## Bash syntax check for all scripts
	@for file in $(SCRIPTS); do bash -n "$$file" || exit 1; done
	@echo "syntax OK"

lint: ## Run shellcheck (must be installed)
	@command -v shellcheck >/dev/null 2>&1 || { echo "shellcheck is not installed"; exit 1; }
	shellcheck -x $(SCRIPTS)

test: ## Run the test suite (no root, rclone, or systemd required)
	bash tests/run.sh

ci: check lint test ## Run all checks (used by CI)

install: ## Install the systemd service and timer (requires root)
	bash install.sh

uninstall: ## Remove the systemd units (requires root)
	bash install.sh --uninstall

dry-run: ## Show what would be backed up (offline)
	bash backup.sh --dry-run --config "$(CONFIG)" --paths "$(PATHS)"
