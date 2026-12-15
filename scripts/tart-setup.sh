#!/bin/bash
# Create and validate a disposable macOS VM without interactive Setup Assistant.
set -euo pipefail

TART_BIN="${TART_BIN:-tart}"
VM_NAME="${VM_NAME:-macos-test}"
VM_USER="${VM_USER:-admin}"
VM_PASS="${VM_PASS:-admin}"
DISK_SIZE="${DISK_SIZE:-150}"
USE_IPSW="${USE_IPSW:-true}"
EXPECTED_MACOS_MAJOR="${EXPECTED_MACOS_MAJOR:-27}"
MACOS_VERSION="${MACOS_VERSION:-golden-gate}"
IMAGE="${IMAGE:-ghcr.io/cirruslabs/macos-${MACOS_VERSION}-vanilla:latest}"
# Pin the restore instead of silently installing whatever Apple's `latest` means.
IPSW_URL="${IPSW_URL:-https://updates.cdn-apple.com/2026FallFCS/59241290-5d51-4ca8-9df4-31624b9a4eac/UniversalMac_27.0.1_26A434_Restore.ipsw}"
RECREATE_VM="${RECREATE_VM:-false}"
VM_BOOT_TIMEOUT="${VM_BOOT_TIMEOUT:-600}"
VM_POLL_INTERVAL="${VM_POLL_INTERVAL:-2}"
SSH_RETRY_ATTEMPTS="${SSH_RETRY_ATTEMPTS:-10}"
SSH_RETRY_DELAY="${SSH_RETRY_DELAY:-2}"
VM_PID=""
VM_IP=""
SETUP_COMPLETE=false
VM_LOCK_DIR=""
VM_LAUNCH_LOG=""

log_info() { printf '[INFO] %s\n' "$1"; }
fail() { printf '[ERROR] %s\n' "$1" >&2; exit 1; }

stop_launched_vm() {
	[[ -n "$VM_PID" ]] || return 0
	local failed=0
	if kill -0 "$VM_PID" 2>/dev/null; then
		if ! "$TART_BIN" stop "$VM_NAME" >/dev/null 2>&1; then
			printf '[ERROR] Could not gracefully stop setup VM; terminating its launcher.\n' >&2
			failed=1
		fi
		kill "$VM_PID" 2>/dev/null || true
	fi
	wait "$VM_PID" 2>/dev/null || true
	VM_PID=""
	return "$failed"
}

cleanup() {
	local status=$?
	trap - EXIT
	# Apple Bash 3.2 may supply status 0 for nounset errors in an EXIT trap.
	if [[ "$SETUP_COMPLETE" != true && "$status" -eq 0 ]]; then status=1; fi
	if ! stop_launched_vm; then status=1; fi
	if [[ -n "$VM_LAUNCH_LOG" ]]; then rm -f "$VM_LAUNCH_LOG" || status=1; fi
	if [[ -n "$VM_LOCK_DIR" ]]; then rmdir "$VM_LOCK_DIR" || status=1; fi
	exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

ssh_cmd() {
	LC_ALL=C SSHPASS="$VM_PASS" sshpass -P "${VM_USER}@${VM_IP}'s password:" -e \
		ssh -F /dev/null -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
		-o LogLevel=ERROR -o PreferredAuthentications=password -o PubkeyAuthentication=no \
		-o IdentityAgent=none -o ForwardAgent=no -o NumberOfPasswordPrompts=1 \
		-o ConnectTimeout=5 "${VM_USER}@${VM_IP}" "$@"
}

# Retry a guest SSH command until it succeeds, returning its output.
# Early first-boot SSH password auth can fail transiently; the single-shot
# post-boot validation below must not die on a flake the loop already survived.
ssh_cmd_retry() {
	local i out
	for ((i = 1; i <= SSH_RETRY_ATTEMPTS; i++)); do
		if out=$(ssh_cmd "$@" 2>/dev/null); then
			printf '%s\n' "$out"
			return 0
		fi
		sleep "$SSH_RETRY_DELAY"
	done
	return 1
}

launch_guest() {
	if [[ "$USE_IPSW" == true ]]; then
		"$TART_BIN" run "$VM_NAME" --no-graphics \
			"--provisioning-opts=fullName=Managed via Tart,username=${VM_USER},password=${VM_PASS},logsInAutomatically=true,enablesRemoteLogin=true" >"$VM_LAUNCH_LOG" 2>&1 &
	else
		"$TART_BIN" run "$VM_NAME" --no-graphics >"$VM_LAUNCH_LOG" 2>&1 &
	fi
	VM_PID=$!
}

wait_for_guest() {
	local deadline=$((SECONDS + VM_BOOT_TIMEOUT)) retries=0
	log_info "Waiting up to ${VM_BOOT_TIMEOUT}s for the VM and password SSH..."
	while [[ "$SECONDS" -lt "$deadline" ]]; do
		if ! kill -0 "$VM_PID" 2>/dev/null; then
			wait "$VM_PID" 2>/dev/null || true
			VM_PID=""
			# Observed after a successful Apple restore: the framework briefly
			# retained its auxiliary-storage lock. Retry only this exact failure,
			# never arbitrary boot/authentication failures or a live launcher.
			if [[ "$retries" -lt 2 ]] && grep -Fq 'Failed to lock auxiliary storage.' "$VM_LAUNCH_LOG"; then
				retries=$((retries + 1))
				log_info "Restore storage lock has not released; retrying first boot (${retries}/2)..."
				sleep 2
				launch_guest
				continue
			fi
			cat "$VM_LAUNCH_LOG" >&2
			fail 'VM launcher exited before SSH became ready.'
		fi
		VM_IP=$("$TART_BIN" ip "$VM_NAME" 2>/dev/null || true)
		if [[ -n "$VM_IP" ]] && ssh_cmd 'true' >/dev/null 2>&1; then return 0; fi
		sleep "$VM_POLL_INTERVAL"
	done
	fail "Timed out waiting for SSH to '${VM_NAME}'. VM will be stopped, not deleted."
}

[[ "$(uname)" == Darwin ]] || fail 'Tart requires macOS.'
[[ "$(uname -m)" == arm64 ]] || fail 'Tart requires an Apple Silicon Mac.'
[[ "$VM_NAME" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] || fail 'VM_NAME must be a simple local VM name (letters, digits, dot, underscore or hyphen).'
[[ "$VM_USER" =~ ^[A-Za-z_][A-Za-z0-9_-]*$ ]] || fail 'VM_USER must be a simple macOS account name.'
case "$VM_PASS" in
*','* | *'='* | *$'\n'* | *$'\r'*) fail 'VM_PASS cannot contain commas, equals signs or newlines in Tart provisioning options.' ;;
esac
[[ "$DISK_SIZE" =~ ^[1-9][0-9]*$ ]] || fail 'DISK_SIZE must be a positive integer (GB).'
[[ "$EXPECTED_MACOS_MAJOR" =~ ^[1-9][0-9]*$ ]] || fail 'EXPECTED_MACOS_MAJOR must be a positive integer.'
[[ "$VM_BOOT_TIMEOUT" =~ ^[1-9][0-9]*$ ]] || fail 'VM_BOOT_TIMEOUT must be a positive integer (seconds).'
[[ "$VM_POLL_INTERVAL" =~ ^[1-9][0-9]*$ ]] || fail 'VM_POLL_INTERVAL must be a positive integer (seconds).'
[[ "$SSH_RETRY_ATTEMPTS" =~ ^[1-9][0-9]*$ ]] || fail 'SSH_RETRY_ATTEMPTS must be a positive integer.'
[[ "$SSH_RETRY_DELAY" =~ ^[0-9]+$ ]] || fail 'SSH_RETRY_DELAY must be a non-negative integer.'
case "$USE_IPSW" in true | false) ;; *) fail 'USE_IPSW must be true or false.' ;; esac
case "$RECREATE_VM" in true | false) ;; *) fail 'RECREATE_VM must be true or false.' ;; esac
command -v "$TART_BIN" >/dev/null 2>&1 || fail 'Tart not found. Install a current release (brew install openai/tools/tart), or set TART_BIN to its app executable.'
command -v sshpass >/dev/null 2>&1 || fail 'sshpass is required for unattended guest setup; install it before running setup.'

if [[ "$USE_IPSW" == true ]]; then
	host_version=$(sw_vers -productVersion)
	host_major=${host_version%%.*}
	[[ "$host_major" =~ ^[0-9]+$ && "$host_major" -ge 27 ]] || fail 'Unattended IPSW provisioning requires macOS 27 or newer on the host. No download started.'
	[[ "$EXPECTED_MACOS_MAJOR" -ge 27 ]] || fail 'Unattended IPSW provisioning requires a macOS 27+ guest; use a prebuilt image explicitly for older guests.'
	run_help=$("$TART_BIN" run --help)
	[[ "$run_help" == *'--provisioning-opts'* ]] || fail 'This Tart lacks --provisioning-opts (requires Tart >=2.33). Select a current TART_BIN. No download started.'
fi

log_info "Tart: $("$TART_BIN" --version)"
lock_root="${TART_LOCK_ROOT:-${TMPDIR:-/tmp}/mac-devops-tart-$UID}"
(umask 077; mkdir -p "$lock_root")
mkdir "$lock_root/$VM_NAME.lock" 2>/dev/null || fail "Another setup/test owns '${VM_NAME}' (lock: $lock_root/$VM_NAME.lock)."
VM_LOCK_DIR="$lock_root/$VM_NAME.lock"
# Exact local names only: never confuse macos-test with macos-test-backup or OCI names.
vm_list=$("$TART_BIN" list --source local --quiet)
if printf '%s\n' "$vm_list" | grep -Fxq -- "$VM_NAME"; then
	[[ "$RECREATE_VM" == true ]] || fail "VM '${VM_NAME}' already exists and was preserved. Choose a new VM_NAME, or explicitly set RECREATE_VM=true."
	log_info "Explicitly recreating VM '${VM_NAME}'..."
	# A failed stop/delete must abort rather than continuing with an existing disk.
	# Tart exits 2 when the VM is already stopped; that is the desired end state, not a failure.
	"$TART_BIN" stop "$VM_NAME" || { rc=$?; [[ "$rc" -eq 2 ]] || exit "$rc"; }
	"$TART_BIN" delete "$VM_NAME"
fi

if [[ "$USE_IPSW" == true ]]; then
	log_info "Restoring '${VM_NAME}' from the configured IPSW (${DISK_SIZE}GB virtual disk)..."
	"$TART_BIN" create "$VM_NAME" "--from-ipsw=${IPSW_URL}" "--disk-size=${DISK_SIZE}"
	log_info 'Starting the first boot with automatic account setup and Remote Login...'
else
	log_info "Cloning the explicitly selected macOS ${MACOS_VERSION} prebuilt image..."
	"$TART_BIN" clone "$IMAGE" "$VM_NAME"
	"$TART_BIN" set "$VM_NAME" --disk-size "$DISK_SIZE"
	log_info 'Prebuilt recovery layout may prevent filesystem growth; actual capacity will be measured.'
fi
VM_LAUNCH_LOG=$(mktemp "${TMPDIR:-/tmp}/tart-firstboot.XXXXXX")
launch_guest
wait_for_guest

guest_version=$(ssh_cmd_retry 'sw_vers -productVersion') || fail 'Could not read the guest macOS version over SSH.'
guest_major=${guest_version%%.*}
[[ "$guest_major" == "$EXPECTED_MACOS_MAJOR" ]] || fail "Guest is macOS ${guest_version}, expected major ${EXPECTED_MACOS_MAJOR}; refusing a silent downgrade."
log_info "Validated guest macOS ${guest_version}; SSH is ready."
log_info 'Actual guest filesystem space (virtual disk size is not usable free space):'
ssh_cmd_retry 'df -h / /System/Volumes/Data' || fail 'Could not read guest filesystem space over SSH.'
stop_launched_vm || fail 'VM validation passed, but stopping the setup VM failed.'
"$TART_BIN" get "$VM_NAME"
SETUP_COMPLETE=true
log_info "Setup complete. VM '${VM_NAME}' is stopped and ready for testing."
printf 'Run: VM_NAME=%q EXPECTED_MACOS_MAJOR=%q TART_BIN=%q ./scripts/tart-test.sh run\n' \
	"$VM_NAME" "$EXPECTED_MACOS_MAJOR" "$TART_BIN"
