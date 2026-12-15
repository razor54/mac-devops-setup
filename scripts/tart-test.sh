#!/bin/bash
# Run the real installer in a disposable macOS guest; never infer success from SSH alone.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
TART_BIN="${TART_BIN:-tart}"
VM_NAME="${VM_NAME:-macos-test}"
VM_USER="${VM_USER:-admin}"
VM_PASS="${VM_PASS:-admin}"
EXPECTED_MACOS_MAJOR="${EXPECTED_MACOS_MAJOR:-27}"
EXPECTED_MACOS_BUILD="${EXPECTED_MACOS_BUILD:-}"
INSTALL_CASK_APPS="${INSTALL_CASK_APPS:-false}"
GITHUB_ACCESS_TOKEN="${GITHUB_ACCESS_TOKEN:-}"
VM_BOOT_TIMEOUT="${VM_BOOT_TIMEOUT:-600}"
VM_POLL_INTERVAL="${VM_POLL_INTERVAL:-2}"
if [[ "$INSTALL_CASK_APPS" == true ]]; then
	MIN_FREE_GB="${MIN_FREE_GB:-80}"
else
	MIN_FREE_GB="${MIN_FREE_GB:-30}"
fi
VM_IP=""
VM_PID=""
SHOW_GUI=false
RUN_COMPLETE=false
RESULTS_DIR=""
GUEST_PROJECT=""
CI_RUN_ID=""
CI_SUCCESS_FILE=""
VM_LOCK_DIR=""
SSH_KEY_DIR=""
SSH_PRIVATE_KEY=""
SSH_PUBLIC_KEY=""
SSH_KEY_READY=false

log_info() { printf '[INFO] %s\n' "$1"; }
log_warn() { printf '[WARN] %s\n' "$1" >&2; }
fail() { printf '[ERROR] %s\n' "$1" >&2; exit 1; }

stop_launched_vm() {
	[[ -n "$VM_PID" ]] || return 0
	local status=0
	# A failed acquisition is not ownership: never named-stop another launcher.
	if kill -0 "$VM_PID" 2>/dev/null; then
		if ! "$TART_BIN" stop "$VM_NAME" >/dev/null 2>&1; then
			log_warn 'Graceful VM shutdown failed; terminating its launcher.'
			status=1
		fi
		kill "$VM_PID" 2>/dev/null || true
	fi
	wait "$VM_PID" 2>/dev/null || true
	VM_PID=""
	return "$status"
}

remove_guest_key() {
	[[ -n "$SSH_KEY_DIR" ]] || return 0
	if [[ -n "$SSH_PRIVATE_KEY" ]]; then rm -f "$SSH_PRIVATE_KEY" "$SSH_PRIVATE_KEY.pub" || return 1; fi
	rmdir "$SSH_KEY_DIR" || return 1
	SSH_KEY_DIR=""
	SSH_PRIVATE_KEY=""
	SSH_PUBLIC_KEY=""
	SSH_KEY_READY=false
}

cleanup() {
	local status=$?
	trap - EXIT
	if [[ "$RUN_COMPLETE" != true && "$status" -eq 0 ]]; then status=1; fi
	# A successful GUI run is deliberately left open; a failed run always cleans up.
	if [[ "$SHOW_GUI" != true || "$status" -ne 0 ]]; then
		if ! stop_launched_vm; then status=1; fi
	fi
	# The disposable guest may retain the public key, but its private half must
	# never survive a completed or failed run (including --gui success).
	if ! remove_guest_key; then status=1; fi
	if [[ -n "$VM_LOCK_DIR" ]]; then rmdir "$VM_LOCK_DIR" || status=1; fi
	if [[ -n "$RESULTS_DIR" ]]; then
		if [[ "$status" -ne 0 ]]; then rm -f "$RESULTS_DIR/PASS"; fi
		printf '%s\n' "$status" >"$RESULTS_DIR/exit-status"
	fi
	exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

check_dependencies() {
	command -v "$TART_BIN" >/dev/null 2>&1 || fail 'Tart not found. Run scripts/tart-setup.sh with a supported TART_BIN.'
	command -v sshpass >/dev/null 2>&1 || fail 'sshpass is required; install it before running the tests.'
	[[ "$VM_NAME" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] || fail 'VM_NAME must be a simple local VM name.'
	[[ "$VM_USER" =~ ^[A-Za-z_][A-Za-z0-9_-]*$ ]] || fail 'VM_USER must be a simple macOS account name.'
}

acquire_vm_lock() {
	local root="${TART_LOCK_ROOT:-${TMPDIR:-/tmp}/mac-devops-tart-$UID}"
	(umask 077; mkdir -p "$root")
	mkdir "$root/$VM_NAME.lock" 2>/dev/null || fail "Another setup/test owns '${VM_NAME}' (lock: $root/$VM_NAME.lock)."
	VM_LOCK_DIR="$root/$VM_NAME.lock"
}

check_vm_exists() {
	local names
	names=$("$TART_BIN" list --source local --quiet)
	printf '%s\n' "$names" | grep -Fxq -- "$VM_NAME" || fail "VM '${VM_NAME}' not found. Run scripts/tart-setup.sh with that VM_NAME."
}

# Ignore personal SSH configuration, keys and agents. Password authentication
# is used only to bootstrap the guest key during run (and by manual ssh/logs).
ssh_cmd() {
	local tty_args=(-T)
	if [[ "${REQUEST_TTY:-false}" == true ]]; then tty_args=(-t); fi
	if [[ "$SSH_KEY_READY" == true ]]; then
		LC_ALL=C ssh -F /dev/null -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
			-o LogLevel=ERROR -o PreferredAuthentications=publickey -o PubkeyAuthentication=yes \
			-o PasswordAuthentication=no -o KbdInteractiveAuthentication=no -o BatchMode=yes \
			-o IdentitiesOnly=yes -i "$SSH_PRIVATE_KEY" -o IdentityAgent=none -o ForwardAgent=no \
			-o ConnectTimeout=10 -o ServerAliveInterval=30 -o ServerAliveCountMax=4 \
			"${tty_args[@]}" "${VM_USER}@${VM_IP}" "$@"
	else
		LC_ALL=C SSHPASS="$VM_PASS" sshpass -P "${VM_USER}@${VM_IP}'s password:" -e \
			ssh -F /dev/null -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
			-o LogLevel=ERROR -o PreferredAuthentications=password -o PubkeyAuthentication=no \
			-o IdentityAgent=none -o ForwardAgent=no -o NumberOfPasswordPrompts=1 \
			-o ConnectTimeout=10 -o ServerAliveInterval=30 -o ServerAliveCountMax=4 \
			"${tty_args[@]}" "${VM_USER}@${VM_IP}" "$@"
	fi
}

scp_to_vm() {
	[[ "$SSH_KEY_READY" == true ]] || fail 'Guest key authentication must be verified before copying.'
	LC_ALL=C scp -F /dev/null -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
		-o LogLevel=ERROR -o PreferredAuthentications=publickey -o PubkeyAuthentication=yes \
		-o PasswordAuthentication=no -o KbdInteractiveAuthentication=no -o BatchMode=yes \
		-o IdentitiesOnly=yes -i "$SSH_PRIVATE_KEY" -o IdentityAgent=none -o ForwardAgent=no \
		-o ConnectTimeout=10 "$1" "${VM_USER}@${VM_IP}:$2"
}

generate_guest_key() {
	command -v ssh-keygen >/dev/null 2>&1 || fail 'ssh-keygen is required to generate a disposable guest credential.'
	SSH_KEY_DIR=$(mktemp -d "$RESULTS_DIR/.ssh-key.XXXXXX")
	SSH_PRIVATE_KEY="$SSH_KEY_DIR/id_ed25519"
	chmod 700 "$SSH_KEY_DIR"
	ssh-keygen -q -t ed25519 -N '' -C "mac-devops-ci-$CI_RUN_ID" -f "$SSH_PRIVATE_KEY"
	chmod 600 "$SSH_PRIVATE_KEY"
	IFS= read -r SSH_PUBLIC_KEY <"$SSH_PRIVATE_KEY.pub"
	[[ "$SSH_PUBLIC_KEY" == 'ssh-ed25519 '* ]] || fail 'Generated guest key is not Ed25519.'
}

wait_for_guest() {
	local deadline=$((SECONDS + VM_BOOT_TIMEOUT)) quoted bootstrap_command
	printf -v quoted '%q' "$SSH_PUBLIC_KEY"
	# Only the disposable VM's own authorized_keys is touched. Preserve existing
	# entries and make a retried readiness handshake idempotent.
	bootstrap_command="umask 077; mkdir -p \"\$HOME/.ssh\" && chmod 700 \"\$HOME/.ssh\" && touch \"\$HOME/.ssh/authorized_keys\" && chmod 600 \"\$HOME/.ssh/authorized_keys\" && { grep -Fqx -- $quoted \"\$HOME/.ssh/authorized_keys\" || printf '%s\\n' $quoted >>\"\$HOME/.ssh/authorized_keys\"; }"
	log_info "Waiting up to ${VM_BOOT_TIMEOUT}s for IP and SSH..."
	while [[ "$SECONDS" -lt "$deadline" ]]; do
		kill -0 "$VM_PID" 2>/dev/null || fail 'VM launcher exited before SSH became ready.'
		VM_IP=$("$TART_BIN" ip "$VM_NAME" 2>/dev/null || true)
		if [[ -n "$VM_IP" ]] && ssh_cmd "$bootstrap_command" >/dev/null 2>&1; then
			SSH_KEY_READY=true
			# No password fallback after bootstrap: verify the exact ephemeral key
			# before preflight, transfers, installation, logs or marker checks.
			ssh_cmd true >/dev/null || fail 'Guest rejected its per-run SSH key; installation was not started.'
			log_info "SSH key verified: ${VM_USER}@${VM_IP}"
			return 0
		fi
		sleep "$VM_POLL_INTERVAL"
	done
	fail "Timed out waiting for SSH to '${VM_NAME}'."
}

check_guest() {
	local version build available_kb available_gb
	version=$(ssh_cmd 'sw_vers -productVersion')
	build=$(ssh_cmd 'sw_vers -buildVersion')
	[[ "${version%%.*}" == "$EXPECTED_MACOS_MAJOR" ]] || fail "Guest is macOS ${version}; expected major ${EXPECTED_MACOS_MAJOR}."
	[[ -z "$EXPECTED_MACOS_BUILD" || "$build" == "$EXPECTED_MACOS_BUILD" ]] || fail "Guest build is ${build}; expected ${EXPECTED_MACOS_BUILD}."
	log_info "Guest: macOS ${version} (${build})"
	ssh_cmd 'df -h / /System/Volumes/Data'
	available_kb=$(ssh_cmd "LC_ALL=C df -Pk / | awk 'NR==2 {print \$4}'")
	[[ "$available_kb" =~ ^[0-9]+$ ]] || fail 'Could not measure guest free space.'
	available_gb=$((available_kb / 1048576))
	log_info "Guest has ${available_gb} GiB free; required preflight reserve: ${MIN_FREE_GB} GiB."
	[[ "$available_gb" -ge "$MIN_FREE_GB" ]] || fail 'Insufficient guest space. Use a fresh larger IPSW VM; resizing a prebuilt virtual disk may not grow its filesystem.'
	printf 'vm=%s\nmacos=%s\nbuild=%s\nfree_gib=%s\ncasks=%s\n' \
		"$VM_NAME" "$version" "$build" "$available_gb" "$INSTALL_CASK_APPS" >"$RESULTS_DIR/guest.txt"
}

collect_logs() {
	[[ -n "$GUEST_PROJECT" ]] || return 0
	local file quoted
	for file in install.log ansible.log; do
		printf -v quoted '%q' "$GUEST_PROJECT/$file"
		if ! ssh_cmd "cat $quoted" >"$RESULTS_DIR/$file" 2>"$RESULTS_DIR/$file.copy-errors"; then
			log_warn "Could not collect guest ${file}; see ${RESULTS_DIR}/${file}.copy-errors."
		fi
	done
}

run_test() {
	local archive remote_archive env_command name quoted marker install_status inventory vm_state
	check_dependencies
	acquire_vm_lock
	check_vm_exists
	[[ "$EXPECTED_MACOS_MAJOR" =~ ^[1-9][0-9]*$ ]] || fail 'EXPECTED_MACOS_MAJOR must be a positive integer.'
	[[ "$MIN_FREE_GB" =~ ^[0-9]+$ ]] || fail 'MIN_FREE_GB must be a nonnegative integer.'
	[[ "$VM_BOOT_TIMEOUT" =~ ^[1-9][0-9]*$ && "$VM_POLL_INTERVAL" =~ ^[1-9][0-9]*$ ]] || fail 'VM timeouts must be positive integers.'
	case "$INSTALL_CASK_APPS" in true | false) ;; *) fail 'INSTALL_CASK_APPS must be true or false.' ;; esac
	CI_RUN_ID="$(date -u +%Y%m%dT%H%M%SZ)-$$"
	RESULTS_DIR="${TEST_RESULTS_DIR:-$PROJECT_DIR/.test-results/$CI_RUN_ID}"
	mkdir -p "$RESULTS_DIR"
	log_info "Results: ${RESULTS_DIR}"
	# Lifecycle state, not an IP (which can be stale or absent), governs ownership.
	inventory=$("$TART_BIN" list --source local)
	vm_state=$(printf '%s\n' "$inventory" | awk -v name="$VM_NAME" '$1=="local" && $2==name {print $NF}')
	[[ "$vm_state" != running ]] || fail "VM '${VM_NAME}' is already running. Stop it explicitly before testing."
	[[ "$vm_state" == stopped ]] || fail "VM '${VM_NAME}' is not stopped (state: ${vm_state:-unknown}). Stop it explicitly before testing."
	generate_guest_key
	if [[ "$SHOW_GUI" == true ]]; then
		"$TART_BIN" run "$VM_NAME" &
	else
		"$TART_BIN" run "$VM_NAME" --no-graphics &
	fi
	VM_PID=$!
	wait_for_guest
	check_guest
	GUEST_PROJECT="/Users/$VM_USER/mac-devops-setup"
	CI_SUCCESS_FILE="$GUEST_PROJECT/.ci-success-$CI_RUN_ID"
	archive="$RESULTS_DIR/project.tar.gz"
	# Never copy .git, old logs, unrelated local state or credentials into a guest.
	COPYFILE_DISABLE=1 tar -czf "$archive" -C "$PROJECT_DIR" \
		Install.sh ansible.cfg inventory requirements.yml default.config.yml setup-my-mac.yml roles
	remote_archive="/Users/$VM_USER/mac-devops-$CI_RUN_ID.tar.gz"
	log_info 'Copying the installer and Ansible inputs to the guest...'
	scp_to_vm "$archive" "$remote_archive"
	printf -v quoted '%q' "$GUEST_PROJECT"
	printf -v remote_archive '%q' "$remote_archive"
	ssh_cmd "rm -rf $quoted && mkdir -p $quoted && tar -xzf $remote_archive -C $quoted && rm -f $remote_archive"

	# Bash %q prevents quotes/spaces in values from becoming remote shell syntax.
	# Do not enable shell tracing here: credentials are intentionally not logged.
	env_command="cd $quoted && env"
	for name in GITHUB_ACCESS_TOKEN INSTALL_CASK_APPS CI_RUN_ID CI_SUCCESS_FILE; do
		printf -v quoted '%q' "${!name}"
		env_command+=" $name=$quoted"
	done
	printf -v quoted '%q' "$VM_PASS"
	env_command+=" ANSIBLE_BECOME_PASSWORD=$quoted /bin/bash ./Install.sh --ci"
	log_info 'Running Install.sh --ci (no GitHub account changes without a PAT)...'
	# A pipeline in an `if` would disable errexit in functions; run SSH directly.
	install_status=0
	ssh_cmd "$env_command" >"$RESULTS_DIR/console.log" 2>&1 || install_status=$?
	collect_logs
	if [[ "$install_status" -ne 0 ]]; then
		tail -n 60 "$RESULTS_DIR/console.log" >&2
		printf '[ERROR] Guest installation exited %s; results: %s\n' "$install_status" "$RESULTS_DIR" >&2
		exit "$install_status"
	fi
	printf -v quoted '%q' "$CI_SUCCESS_FILE"
	marker=$(ssh_cmd "cat $quoted") || fail 'Installer returned zero but did not produce its completion marker.'
	[[ "$marker" == "$CI_RUN_ID" ]] || fail 'Installer completion marker does not match this run; refusing false success.'
	# Completion includes Ansible and all subsequent shell extras. Keep diagnostics local.
	if [[ "$SHOW_GUI" == true ]]; then
		log_info "VM left open. Stop with: VM_NAME=$VM_NAME TART_BIN=$TART_BIN ./scripts/tart-test.sh stop"
	else
		stop_launched_vm || fail 'Installation passed, but the VM could not be stopped cleanly.'
	fi
	remove_guest_key || fail 'Installation finished, but the disposable SSH private key could not be removed.'
	cp "$RESULTS_DIR/guest.txt" "$RESULTS_DIR/PASS"
	RUN_COMPLETE=true
	log_info "PASS: installer completed and its unique marker was verified. Logs: ${RESULTS_DIR}"
}

show_help() {
	cat <<'EOF'
Tart macOS installer validation
Usage: scripts/tart-test.sh [run|ssh|logs|start|stop|reset|help] [--gui]

run    Boot a stopped VM, validate guest version/space, run CI and verify completion.
ssh    Connect to a running VM (password SSH, no host agent forwarding).
logs   Tail the running guest's installer log.
start  Start an existing VM with a GUI for manual debugging.
stop   Stop the exact named VM using Tart's lifecycle API.
reset  Recreate only with RECREATE_VM=true (delegates to tart-setup.sh).

Environment:
  TART_BIN                  Tart command or full app executable path.
  VM_NAME/VM_USER/VM_PASS    Defaults: macos-test / admin / admin (test VMs only).
  EXPECTED_MACOS_MAJOR      Default 27; mismatches fail, never silently downgrade.
  EXPECTED_MACOS_BUILD      Optional exact build assertion.
  INSTALL_CASK_APPS         true for the full app profile (default false).
  MIN_FREE_GB               Guest GiB reserve: 80 with casks, otherwise 30.
  GITHUB_ACCESS_TOKEN       Optional. Unset CI skips GitHub key upload, clones public HTTPS.
  TEST_RESULTS_DIR          Local results directory (default .test-results/<run-id>).
  VM_BOOT_TIMEOUT           SSH boot timeout seconds (default 600).

run uses a new Ed25519 key after a password-only readiness bootstrap. Local key files
are deleted on success/failure; the disposable guest may retain the unused public key.
No Docker daemon is required. A PASS covers installation, not nested Docker/VM engines.
EOF
}

command="${1:-run}"
case "$command" in
run)
	shift || true
	for arg in "$@"; do
		case "$arg" in --gui) SHOW_GUI=true ;; *) fail "Unknown option: $arg" ;; esac
	done
	run_test
	;;
ssh | logs)
	check_dependencies
	VM_IP=$("$TART_BIN" ip "$VM_NAME" 2>/dev/null || true)
	[[ -n "$VM_IP" ]] || fail 'VM has no IP; start it first.'
	if [[ "$command" == ssh ]]; then REQUEST_TTY=true ssh_cmd /bin/zsh; else ssh_cmd "tail -f /Users/$VM_USER/mac-devops-setup/install.log"; fi
	RUN_COMPLETE=true
	;;
start)
	check_dependencies
	check_vm_exists
	"$TART_BIN" run "$VM_NAME"
	RUN_COMPLETE=true
	;;
stop)
	check_dependencies
	"$TART_BIN" stop "$VM_NAME"
	RUN_COMPLETE=true
	;;
reset)
	[[ "${RECREATE_VM:-false}" == true ]] || fail 'Reset deletes a VM. Set RECREATE_VM=true explicitly, or choose a new VM_NAME.'
	TART_BIN="$TART_BIN" VM_NAME="$VM_NAME" VM_USER="$VM_USER" VM_PASS="$VM_PASS" "$SCRIPT_DIR/tart-setup.sh"
	RUN_COMPLETE=true
	;;
help | --help | -h)
	show_help
	RUN_COMPLETE=true
	;;
*) fail "Unknown command: $command (see --help)" ;;
esac
