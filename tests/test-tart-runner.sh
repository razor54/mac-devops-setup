#!/bin/bash
# Host-safe runner regression suite: no live SSH, Tart, downloads or installer.
# RUNNER_TEST_REQUEST_TTY=true is a diagnostic-only way to exercise downstream
# paths if a headless-only bug blocks them. It is never enabled by default.
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/tart-runner-tests.XXXXXX")
COUNT=0
PASSED=0
FAILED=0
FIXTURE=""
STATUS=0

cleanup_tests() {
	local state pid
	for state in "$TEST_ROOT"/case-*/state/vm.pid; do
		[[ -f "$state" ]] || continue
		read -r pid <"$state" || continue
		# Only PIDs written by our own bounded mock Tart launchers are touched.
		kill "$pid" 2>/dev/null || true
	done
	if [[ "${KEEP_RUNNER_TEST_ARTIFACTS:-false}" == true ]]; then
		printf 'Test fixtures retained: %s\n' "$TEST_ROOT"
	else
		rm -rf "$TEST_ROOT"
	fi
}
trap cleanup_tests EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

new_fixture() {
	COUNT=$((COUNT + 1))
	FIXTURE="$TEST_ROOT/case-$COUNT"
	mkdir -p "$FIXTURE/bin" "$FIXTURE/home" "$FIXTURE/state"
	cat >"$FIXTURE/bin/tart" <<'MOCK'
#!/bin/bash
set -eu
printf '%s\n' "$*" >>"$MOCK_STATE/tart.log"
case "$1" in
list)
	[[ "${MOCK_LIST_FAILURE:-false}" != true ]] || exit 31
	if [[ "$*" == *'--quiet'* ]]; then
		printf '%s\n' "${VM_NAME:-macos-test}"
	else
		[[ "${MOCK_INVENTORY_FAILURE:-false}" != true ]] || exit 32
		printf 'Source Name CPU State\nlocal %s 4 %s\n' "${VM_NAME:-macos-test}" "${MOCK_VM_STATE:-stopped}"
	fi
	;;
ip)
	if [[ "${MOCK_IP_ONLY_AFTER_LAUNCH:-false}" == true && ! -f "$MOCK_STATE/vm.pid" ]]; then exit 1; fi
	printf '192.0.2.27\n'
	;;
run)
	[[ "${MOCK_VM_STATE:-stopped}" != running ]] || exit 73
	if [[ "${MOCK_COMPETING_ACQUISITION:-false}" == true ]]; then
		printf 'VM acquired by another launcher after inventory.\n' >&2
		exit 73
	fi
	printf '%s\n' "$$" >"$MOCK_STATE/vm.pid"
	exec /bin/sleep 20
	;;
stop)
	if [[ -f "$MOCK_STATE/vm.pid" ]]; then
		read -r pid <"$MOCK_STATE/vm.pid"
		kill "$pid" 2>/dev/null || true
	fi
	[[ "${MOCK_STOP_FAILURE:-false}" != true ]] || exit 44
	;;
*) printf 'Unexpected mock Tart command\n' >&2; exit 99 ;;
esac
MOCK
	cat >"$FIXTURE/bin/ssh-keygen" <<'MOCK'
#!/bin/bash
set -eu
key="" comment="" kind="" passphrase=unset
while [[ "$#" -gt 0 ]]; do
	case "$1" in
	-q) shift ;;
	-t) kind=$2; shift 2 ;;
	-N) passphrase=$2; shift 2 ;;
	-C) comment=$2; shift 2 ;;
	-f) key=$2; shift 2 ;;
	*) exit 93 ;;
	esac
 done
[[ "$kind" == ed25519 && -z "$passphrase" && "$key" == "$TEST_RESULTS_DIR"/.ssh-key.*/id_ed25519 ]] || exit 94
printf '%s\n' "$key" >"$MOCK_STATE/key-path"
umask 077
printf 'PRIVATE-KEY-FIXTURE-ONLY\n' >"$key"
printf 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFixtureOnly %s\n' "$comment" >"$key.pub"
[[ "${MOCK_KEYGEN_FAILURE:-false}" != true ]] || exit 35
MOCK
	cat >"$FIXTURE/bin/check-key-auth" <<'MOCK'
#!/bin/bash
set -eu
[[ "$*" == *'-F /dev/null'* && "$*" == *'IdentityAgent=none'* && "$*" == *'ForwardAgent=no'* && "$*" == *'PreferredAuthentications=publickey'* && "$*" == *'PubkeyAuthentication=yes'* && "$*" == *'PasswordAuthentication=no'* && "$*" == *'KbdInteractiveAuthentication=no'* && "$*" == *'IdentitiesOnly=yes'* && "$*" == *'BatchMode=yes'* ]] || exit 95
[[ "${MOCK_PASSWORD_AUTH:-false}" != true ]] || exit 96
key="" previous=""
for arg in "$@"; do
	if [[ "$previous" == -i ]]; then key=$arg; fi
	previous=$arg
 done
[[ -f "$key" && "$key" == "$(<"$MOCK_STATE/key-path")" ]] || exit 97
mode=$(ls -ld "$key" | awk '{print substr($1,1,10)}')
[[ "$mode" == -rw------- ]] || exit 98
printf '%s\n' "$mode" >"$MOCK_STATE/key-mode"
IFS= read -r pub <"$key.pub"
grep -Fxq -- "$pub" "$MOCK_STATE/guest/.ssh/authorized_keys" || exit 99
[[ "${MOCK_KEY_AUTH_FAILURE:-false}" != true ]] || exit 255
MOCK
	cat >"$FIXTURE/bin/sshpass" <<'MOCK'
#!/bin/bash
set -eu
[[ "${1:-}" == -P && "${2:-}" == "${VM_USER:-admin}@192.0.2.27's password:" && "${3:-}" == -e ]] || exit 82
[[ "${SSHPASS:-}" == "${VM_PASS:-admin}" ]] || exit 83
shift 3
[[ "$1" == ssh ]] || exit 81
printf 'password ssh\n' >>"$MOCK_STATE/sshpass.log"
MOCK_PASSWORD_AUTH=true exec "$@"
MOCK
	cat >"$FIXTURE/bin/ssh" <<'MOCK'
#!/bin/bash
set -eu
[[ "$*" == *'-F /dev/null'* && "$*" == *'IdentityAgent=none'* && "$*" == *'ForwardAgent=no'* ]] || exit 84
for arg in "$@"; do remote_command=$arg; done
printf '%s\n' "$remote_command" >>"$MOCK_STATE/ssh.log"
if [[ "${MOCK_PASSWORD_AUTH:-false}" == true ]]; then
	[[ "$*" == *'PreferredAuthentications=password'* && "$*" == *'PubkeyAuthentication=no'* ]] || exit 80
	[[ "$remote_command" == 'umask 077;'* && "$remote_command" == *'grep -Fqx -- '* && "$remote_command" == *'authorized_keys'* ]] || exit 79
	printf 'password bootstrap\n' >>"$MOCK_STATE/auth.log"
	[[ -f "$MOCK_STATE/vm.pid" && "${MOCK_SSH_FAILURE:-false}" != true ]] || exit 255
	# Execute ONLY the generated key-setup snippet, with HOME forced to this
	# fixture's mock guest. No real SSH or host account files are involved.
	mkdir -p "$MOCK_STATE/guest"
	HOME="$MOCK_STATE/guest" /bin/bash -c "$remote_command"
	if [[ "${MOCK_BOOTSTRAP_RETRY_AFTER_WRITE:-false}" == true && ! -f "$MOCK_STATE/bootstrap-retried" ]]; then
		touch "$MOCK_STATE/bootstrap-retried"
		exit 255
	fi
	exit 0
fi
printf 'key ssh\n' >>"$MOCK_STATE/auth.log"
check-key-auth "$@"
case "$remote_command" in
true)
	[[ -f "$MOCK_STATE/vm.pid" ]] || exit 255
	printf 'verified\n' >"$MOCK_STATE/key-verified"
	;;
'sw_vers -productVersion') printf '%s\n' "${MOCK_GUEST_VERSION:-27.0.1}" ;;
'sw_vers -buildVersion') printf '%s\n' "${MOCK_GUEST_BUILD:-26A434}" ;;
'df -h / /System/Volumes/Data') printf 'Filesystem Size Used Avail\n/dev/mock 140Gi 20Gi 120Gi\n' ;;
'LC_ALL=C df -Pk / '* ) printf '%s\n' "${MOCK_FREE_KB:-125829120}" ;;
'rm -rf '* ) printf 'prepared\n' >"$MOCK_STATE/prepared" ;;
*' && env '*'/bin/bash ./Install.sh --ci')
	# These words are generated solely by the runner's Bash %q construction and
	# our test inputs. Parse words, but NEVER execute the remote command/installer.
	env_words=${remote_command#* && env }
	eval "set -- $env_words"
	found_ci=false
	for arg in "$@"; do
		case "$arg" in
		GITHUB_ACCESS_TOKEN=*) printf '%s' "${arg#*=}" >"$MOCK_STATE/received-token" ;;
		INSTALL_CASK_APPS=*) printf '%s' "${arg#*=}" >"$MOCK_STATE/received-casks" ;;
		CI_RUN_ID=*) printf '%s\n' "${arg#*=}" >"$MOCK_STATE/run-id" ;;
		CI_SUCCESS_FILE=*) printf '%s\n' "${arg#*=}" >"$MOCK_STATE/success-path" ;;
		ANSIBLE_BECOME_PASSWORD=*) printf '%s' "${arg#*=}" >"$MOCK_STATE/received-password" ;;
		--ci) found_ci=true ;;
		esac
	done
	[[ "$found_ci" == true && -s "$MOCK_STATE/run-id" && -s "$MOCK_STATE/success-path" ]] || exit 85
	[[ "$(<"$MOCK_STATE/received-password")" == "${VM_PASS:-admin}" ]] || exit 86
	printf 'mock installer invoked in CI mode\n'
	exit "${MOCK_INSTALL_STATUS:-0}"
	;;
'cat '*'/install.log') printf 'mock installer log\n' ;;
'cat '*'/ansible.log') printf 'mock ansible recap\n' ;;
'cat '*'.ci-success-'*)
	case "${MOCK_MARKER:-valid}" in
	missing) exit 1 ;;
	wrong) printf 'stale-other-run\n' ;;
	valid) [[ -s "$MOCK_STATE/run-id" ]] || exit 1; read -r run_id <"$MOCK_STATE/run-id"; printf '%s\n' "$run_id" ;;
	*) exit 87 ;;
	esac
	;;
*) printf 'Unexpected mock SSH command\n' >&2; exit 88 ;;
esac
MOCK
	cat >"$FIXTURE/bin/scp" <<'MOCK'
#!/bin/bash
set -eu
check-key-auth "$@"
[[ -f "$MOCK_STATE/key-verified" ]] || exit 89
printf 'key scp\n' >>"$MOCK_STATE/auth.log"
printf 'copy\n' >>"$MOCK_STATE/scp.log"
[[ "${MOCK_SCP_FAILURE:-false}" != true ]] || exit 255
MOCK
	cat >"$FIXTURE/bin/rm" <<'MOCK'
#!/bin/bash
set -eu
if [[ "${MOCK_KEY_CLEANUP_FAILURE:-false}" == true && "$*" == *'.ssh-key.'*'/id_ed25519'* && ! -f "$MOCK_STATE/key-cleanup-retried" ]]; then
	touch "$MOCK_STATE/key-cleanup-retried"
	exit 39
fi
exec /bin/rm "$@"
MOCK
	cat >"$FIXTURE/bin/pkill" <<'MOCK'
#!/bin/bash
printf 'forbidden broad process termination\n' >>"$MOCK_STATE/pkill.log"
exit 91
MOCK
	cat >"$FIXTURE/bin/sleep" <<'MOCK'
#!/bin/bash
exec /bin/sleep 0.05
MOCK
	chmod +x "$FIXTURE/bin/"*
}

run_runner() {
	local command=$1
	local runner_args=("$command")
	if [[ "$command" == run-gui ]]; then runner_args=(run --gui); fi
	shift
	STATUS=0
	# env -i prevents real host PATs, SSH configuration variables, agents and
	# inherited VM selectors from entering the fixture.
	env -i HOME="$FIXTURE/home" PATH="$FIXTURE/bin:/usr/bin:/bin" \
		MOCK_STATE="$FIXTURE/state" TART_BIN="$FIXTURE/bin/tart" TART_LOCK_ROOT="$FIXTURE/locks" \
		TEST_RESULTS_DIR="$FIXTURE/results" VM_BOOT_TIMEOUT=2 VM_POLL_INTERVAL=1 \
		REQUEST_TTY="${RUNNER_TEST_REQUEST_TTY:-false}" \
		"$@" /bin/bash "$PROJECT_DIR/scripts/tart-test.sh" "${runner_args[@]}" \
		>"$FIXTURE/output.log" 2>&1 || STATUS=$?
}

assert() { if ! "$@"; then printf 'Assertion failed: %s\n' "$*" >&2; exit 1; fi; }
assert_status() { if [[ "$STATUS" -ne "$1" ]]; then printf 'Expected status %s, got %s\n' "$1" "$STATUS" >&2; exit 1; fi; }
assert_failed() { if [[ "$STATUS" -eq 0 ]]; then printf 'Expected nonzero status\n' >&2; exit 1; fi; }
assert_contains() { assert grep -Fq -- "$2" "$1"; }
assert_absent() { if [[ -f "$1" ]] && grep -Fq -- "$2" "$1"; then printf 'Unexpected text %s in %s\n' "$2" "$1" >&2; exit 1; fi; }
assert_no_install() {
	assert test ! -f "$FIXTURE/state/scp.log"
	assert test ! -f "$FIXTURE/state/run-id"
}
assert_keys_removed() {
	local key
	if [[ -f "$FIXTURE/state/key-path" ]]; then
		IFS= read -r key <"$FIXTURE/state/key-path"
		assert test ! -e "$key"
		assert test ! -e "$key.pub"
		assert test ! -d "$(dirname "$key")"
	fi
}
assert_clean_vm() {
	local pid
	assert_keys_removed
	if [[ -f "$FIXTURE/state/vm.pid" ]]; then
		read -r pid <"$FIXTURE/state/vm.pid"
		if kill -0 "$pid" 2>/dev/null; then printf 'Mock VM launcher is still running\n' >&2; exit 1; fi
	fi
	assert test ! -f "$FIXTURE/state/pkill.log"
}
assert_lifecycle() {
	assert_contains "$FIXTURE/state/tart.log" 'run macos-test --no-graphics'
	assert_contains "$FIXTURE/state/tart.log" 'stop macos-test'
	assert_clean_vm
}

case_defaults() {
	run_runner run REQUEST_TTY=false
	assert_status 0
	assert_contains "$FIXTURE/results/guest.txt" 'macos=27.0.1'
	assert_contains "$FIXTURE/output.log" 'required preflight reserve: 30 GiB'
	assert test -f "$FIXTURE/results/PASS"
	assert_lifecycle
}
case_wrong_major() {
	run_runner run MOCK_GUEST_VERSION=26.3
	assert_failed
	assert_contains "$FIXTURE/output.log" 'expected major 27'
	assert_no_install
	assert_clean_vm
}
case_wrong_build() {
	run_runner run EXPECTED_MACOS_BUILD=26A999
	assert_failed
	assert_contains "$FIXTURE/output.log" 'expected 26A999'
	assert_no_install
	assert_clean_vm
}
case_low_space() {
	run_runner run INSTALL_CASK_APPS=true MOCK_FREE_KB=73400320
	assert_failed
	assert_contains "$FIXTURE/output.log" 'Insufficient guest space'
	assert_no_install
	assert_clean_vm
}
case_cask_default_reserve() {
	run_runner run INSTALL_CASK_APPS=true MOCK_FREE_KB=94371840
	assert_status 0
	assert_contains "$FIXTURE/output.log" 'required preflight reserve: 80 GiB'
	assert_contains "$FIXTURE/state/received-casks" true
	assert_clean_vm
}
case_running_preserved() {
	run_runner run MOCK_VM_STATE=running
	assert_failed
	assert_contains "$FIXTURE/output.log" 'already running'
	assert_absent "$FIXTURE/state/tart.log" 'run macos-test'
	assert_absent "$FIXTURE/state/tart.log" 'stop macos-test'
	assert_no_install
}
case_running_no_ip_preserved() {
	run_runner run MOCK_VM_STATE=running MOCK_IP_ONLY_AFTER_LAUNCH=true
	assert_failed
	assert_contains "$FIXTURE/output.log" 'already running'
	assert_absent "$FIXTURE/state/tart.log" 'run macos-test'
	assert_absent "$FIXTURE/state/tart.log" 'stop macos-test'
	assert_no_install
}
case_missing_marker() {
	run_runner run MOCK_MARKER=missing
	assert_failed
	assert_contains "$FIXTURE/output.log" 'did not produce its completion marker'
	assert test ! -f "$FIXTURE/results/PASS"
	assert_contains "$FIXTURE/results/install.log" 'mock installer log'
	assert_contains "$FIXTURE/results/ansible.log" 'mock ansible recap'
	assert_lifecycle
}
case_wrong_marker() {
	run_runner run MOCK_MARKER=wrong
	assert_failed
	assert_contains "$FIXTURE/output.log" 'does not match this run'
	assert test ! -f "$FIXTURE/results/PASS"
	assert_clean_vm
}
case_valid_marker() {
	run_runner run
	assert_status 0
	assert_contains "$FIXTURE/results/exit-status" 0
	assert test -f "$FIXTURE/results/PASS"
	assert_contains "$FIXTURE/output.log" 'unique marker was verified'
	assert_contains "$FIXTURE/state/success-path" '/Users/admin/mac-devops-setup/.ci-success-'
	assert_lifecycle
}
case_install_failure() {
	run_runner run MOCK_INSTALL_STATUS=42 MOCK_MARKER=valid
	assert_status 42
	assert test ! -f "$FIXTURE/results/PASS"
	assert_contains "$FIXTURE/output.log" 'Guest installation exited 42'
	assert_contains "$FIXTURE/results/install.log" 'mock installer log'
	assert_contains "$FIXTURE/results/ansible.log" 'mock ansible recap'
	assert_contains "$FIXTURE/results/exit-status" 42
	assert_clean_vm
}
case_no_pat() {
	run_runner run
	assert_status 0
	assert test -f "$FIXTURE/state/received-token"
	assert test ! -s "$FIXTURE/state/received-token"
	assert_contains "$FIXTURE/state/ssh.log" "GITHUB_ACCESS_TOKEN=''"
	assert_absent "$FIXTURE/output.log" 'ANSIBLE_BECOME_PASSWORD='
	assert_absent "$FIXTURE/results/console.log" 'ANSIBLE_BECOME_PASSWORD='
	assert_clean_vm
}
case_quoting() {
	local password="ad'min space \\\ \$"
	local token="fake'pat space"
	run_runner run "VM_PASS=$password" "GITHUB_ACCESS_TOKEN=$token"
	assert_status 0
	assert test "$(<"$FIXTURE/state/received-password")" = "$password"
	assert test "$(<"$FIXTURE/state/received-token")" = "$token"
	assert_absent "$FIXTURE/output.log" "$password"
	assert_absent "$FIXTURE/output.log" "$token"
	assert_absent "$FIXTURE/results/console.log" "$password"
	assert_absent "$FIXTURE/results/console.log" "$token"
	assert_clean_vm
}
case_stop_failure() {
	run_runner run MOCK_STOP_FAILURE=true
	assert_failed
	assert test ! -f "$FIXTURE/results/PASS"
	assert_contains "$FIXTURE/output.log" 'could not be stopped cleanly'
	assert_contains "$FIXTURE/results/exit-status" 1
	assert_clean_vm
}
case_scp_failure() {
	run_runner run MOCK_SCP_FAILURE=true
	assert_status 255
	assert test ! -f "$FIXTURE/state/run-id"
	assert test ! -f "$FIXTURE/results/PASS"
	assert_clean_vm
}
case_ssh_timeout() {
	run_runner run MOCK_SSH_FAILURE=true
	assert_failed
	assert_contains "$FIXTURE/output.log" 'Timed out waiting for SSH'
	assert_no_install
	assert_clean_vm
}
case_exact_stop() {
	run_runner stop VM_NAME=macos-test-backup
	assert_status 0
	assert_contains "$FIXTURE/state/tart.log" 'stop macos-test-backup'
	assert_absent "$FIXTURE/state/tart.log" 'stop macos-test '
	assert test ! -f "$FIXTURE/state/pkill.log"
}
case_failed_competing_acquisition() {
	run_runner run MOCK_COMPETING_ACQUISITION=true
	assert_failed
	assert_contains "$FIXTURE/state/tart.log" 'run macos-test --no-graphics'
	assert_contains "$FIXTURE/output.log" 'VM launcher exited before SSH became ready'
	assert_absent "$FIXTURE/state/tart.log" 'stop '
	assert test ! -f "$FIXTURE/state/vm.pid"
	assert test ! -d "$FIXTURE/locks/macos-test.lock"
	assert_no_install
}
case_inventory_failure() {
	run_runner run MOCK_INVENTORY_FAILURE=true
	assert_status 32
	assert_contains "$FIXTURE/state/tart.log" 'list --source local'
	assert_absent "$FIXTURE/state/tart.log" 'run macos-test'
	assert_absent "$FIXTURE/state/tart.log" 'stop '
	assert test ! -d "$FIXTURE/locks/macos-test.lock"
	assert_no_install
}
case_name_inventory_failure() {
	run_runner run MOCK_LIST_FAILURE=true
	assert_status 31
	assert_contains "$FIXTURE/state/tart.log" 'list --source local --quiet'
	assert_absent "$FIXTURE/state/tart.log" 'run macos-test'
	assert_absent "$FIXTURE/state/tart.log" 'stop '
	assert test ! -d "$FIXTURE/locks/macos-test.lock"
	assert_no_install
}
case_lock_contention() {
	mkdir -p "$FIXTURE/locks/macos-test.lock"
	printf 'other harness owns this lock\n' >"$FIXTURE/locks/macos-test.lock/owner"
	run_runner run
	assert_failed
	assert_contains "$FIXTURE/output.log" 'Another setup/test owns'
	assert_contains "$FIXTURE/locks/macos-test.lock/owner" 'other harness owns this lock'
	assert test ! -f "$FIXTURE/state/tart.log"
	assert_no_install
}
case_lock_release_success() {
	run_runner run
	assert_status 0
	assert test -f "$FIXTURE/results/PASS"
	assert test ! -d "$FIXTURE/locks/macos-test.lock"
	assert_lifecycle
}
case_lock_release_failure() {
	run_runner run MOCK_INSTALL_STATUS=42
	assert_status 42
	assert test ! -d "$FIXTURE/locks/macos-test.lock"
	assert test ! -f "$FIXTURE/results/PASS"
	assert_clean_vm
}
case_key_transport() {
	run_runner run
	assert_status 0
	assert test "$(grep -c '^password ssh$' "$FIXTURE/state/sshpass.log")" -eq 1
	assert test "$(grep -c '^password bootstrap$' "$FIXTURE/state/auth.log")" -eq 1
	assert test "$(head -n 1 "$FIXTURE/state/auth.log")" = 'password bootstrap'
	assert test "$(head -n 2 "$FIXTURE/state/auth.log" | tail -n 1)" = 'key ssh'
	assert_contains "$FIXTURE/state/auth.log" 'key scp'
	assert test "$(grep -c '^key ssh$' "$FIXTURE/state/auth.log")" -ge 9
	assert test "$(grep -c '/bin/bash ./Install.sh --ci' "$FIXTURE/state/ssh.log")" -eq 1
	assert_contains "$FIXTURE/state/key-mode" '-rw-------'
	assert_contains "$FIXTURE/output.log" 'SSH key verified:'
	assert_absent "$FIXTURE/output.log" 'PRIVATE-KEY-FIXTURE-ONLY'
	assert_absent "$FIXTURE/results/console.log" 'PRIVATE-KEY-FIXTURE-ONLY'
	assert test -f "$FIXTURE/state/key-verified"
	assert test ! -d "$FIXTURE/home/.ssh"
	assert_clean_vm
}
case_key_bootstrap_idempotent() {
	mkdir -p "$FIXTURE/state/guest/.ssh"
	printf 'ssh-ed25519 AAAAPreexistingFixture existing-key\n' >"$FIXTURE/state/guest/.ssh/authorized_keys"
	run_runner run MOCK_BOOTSTRAP_RETRY_AFTER_WRITE=true
	assert_status 0
	assert test "$(grep -c '^password ssh$' "$FIXTURE/state/sshpass.log")" -eq 2
	assert test "$(wc -l <"$FIXTURE/state/guest/.ssh/authorized_keys" | tr -d ' ')" -eq 2
	assert_contains "$FIXTURE/state/guest/.ssh/authorized_keys" 'ssh-ed25519 AAAAPreexistingFixture existing-key'
	assert test "$(grep -c 'mac-devops-ci-' "$FIXTURE/state/guest/.ssh/authorized_keys")" -eq 1
	assert test "$(grep -c '/bin/bash ./Install.sh --ci' "$FIXTURE/state/ssh.log")" -eq 1
	assert test "$(ls -ld "$FIXTURE/state/guest/.ssh" | awk '{print substr($1,1,10)}')" = drwx------
	assert test "$(ls -ld "$FIXTURE/state/guest/.ssh/authorized_keys" | awk '{print substr($1,1,10)}')" = -rw-------
	assert test -f "$FIXTURE/results/PASS"
	assert_clean_vm
}
case_key_verification_failure() {
	run_runner run MOCK_KEY_AUTH_FAILURE=true
	assert_failed
	assert_contains "$FIXTURE/output.log" 'Guest rejected its per-run SSH key'
	assert test "$(grep -c '^password ssh$' "$FIXTURE/state/sshpass.log")" -eq 1
	assert test ! -f "$FIXTURE/state/key-verified"
	assert test ! -f "$FIXTURE/results/PASS"
	assert_no_install
	assert_clean_vm
}
case_key_generation_failure() {
	run_runner run MOCK_KEYGEN_FAILURE=true
	assert_status 35
	assert_absent "$FIXTURE/state/tart.log" 'run macos-test'
	assert_absent "$FIXTURE/state/tart.log" 'stop '
	assert test ! -f "$FIXTURE/state/auth.log"
	assert test ! -f "$FIXTURE/results/PASS"
	assert_no_install
	assert_keys_removed
}
case_key_failure_cleanup() {
	run_runner run MOCK_INSTALL_STATUS=42
	assert_status 42
	assert_contains "$FIXTURE/state/key-mode" '-rw-------'
	assert test ! -f "$FIXTURE/results/PASS"
	assert_keys_removed
	assert_clean_vm
}
case_key_gui_cleanup() {
	local pid
	run_runner run-gui
	assert_status 0
	assert test -f "$FIXTURE/results/PASS"
	assert_contains "$FIXTURE/output.log" 'VM left open'
	assert_absent "$FIXTURE/state/tart.log" 'stop '
	assert_keys_removed
	IFS= read -r pid <"$FIXTURE/state/vm.pid"
	assert kill -0 "$pid"
	kill "$pid" 2>/dev/null || true
}
case_key_cleanup_failure() {
	run_runner run MOCK_KEY_CLEANUP_FAILURE=true
	assert_failed
	assert_contains "$FIXTURE/output.log" 'disposable SSH private key could not be removed'
	assert_absent "$FIXTURE/output.log" 'PASS:'
	assert test ! -f "$FIXTURE/results/PASS"
	assert_contains "$FIXTURE/results/exit-status" 1
	# EXIT gets a second cleanup attempt after the injected one-shot error.
	assert_keys_removed
	assert_clean_vm
}
case_help() {
	run_runner help
	assert_status 0
	assert_contains "$FIXTURE/output.log" 'No Docker daemon is required'
	assert test ! -f "$FIXTURE/state/tart.log"
}
case_unknown_command() {
	run_runner nonsense
	assert_failed
	assert_contains "$FIXTURE/output.log" 'Unknown command: nonsense'
	assert test ! -f "$FIXTURE/state/tart.log"
}
case_unknown_option() {
	# Argument layout allows command arguments after /bin/bash; use an isolated
	# invocation to ensure --unknown is not interpreted as an env assignment.
	STATUS=0
	env -i HOME="$FIXTURE/home" PATH="$FIXTURE/bin:/usr/bin:/bin" MOCK_STATE="$FIXTURE/state" \
		TART_BIN="$FIXTURE/bin/tart" TART_LOCK_ROOT="$FIXTURE/locks" /bin/bash "$PROJECT_DIR/scripts/tart-test.sh" run --unknown \
		>"$FIXTURE/output.log" 2>&1 || STATUS=$?
	assert_failed
	assert_contains "$FIXTURE/output.log" 'Unknown option: --unknown'
	assert test ! -f "$FIXTURE/state/tart.log"
}

run_case() {
	local description=$1 fn=$2
	new_fixture
	if ( "$fn" ) >"$FIXTURE/assertions.log" 2>&1; then
		PASSED=$((PASSED + 1))
		printf 'PASS: %s\n' "$description"
	else
		FAILED=$((FAILED + 1))
		printf 'FAIL: %s\n' "$description" >&2
		while IFS= read -r line; do printf '  %s\n' "$line" >&2; done <"$FIXTURE/assertions.log"
		if [[ -f "$FIXTURE/output.log" ]]; then
			while IFS= read -r line; do printf '  runner: %s\n' "$line" >&2; done <"$FIXTURE/output.log"
		fi
	fi
}

printf 'Runner regression shell: %s\n' "$BASH_VERSION"
run_case 'headless defaults expect macOS 27 and clean up exact VM' case_defaults
run_case 'wrong guest major fails before copy/install' case_wrong_major
run_case 'wrong exact guest build fails before copy/install' case_wrong_build
run_case 'full cask profile rejects insufficient free space before copying' case_low_space
run_case 'full cask profile defaults to an 80 GiB reserve' case_cask_default_reserve
run_case 'already-running guest with an IP is neither started nor stopped' case_running_preserved
run_case 'already-running guest without an IP is neither started nor stopped' case_running_no_ip_preserved
run_case 'zero SSH status without marker cannot pass; logs are collected' case_missing_marker
run_case 'a stale or wrong-run marker cannot pass' case_wrong_marker
run_case 'valid unique marker plus successful installer passes' case_valid_marker
run_case 'installer failure preserves exit 42 despite a potentially valid marker' case_install_failure
run_case 'unset PAT is forwarded as an explicitly empty safely quoted value' case_no_pat
run_case 'password/token single quotes and spaces round-trip without log exposure' case_quoting
run_case 'failed shutdown returns failure and removes PASS artifact' case_stop_failure
run_case 'SCP failure preserves exit 255 and cleans only launched VM' case_scp_failure
run_case 'SSH readiness failure times out and cleans launched VM' case_ssh_timeout
run_case 'stop uses exact Tart lifecycle API rather than broad pkill' case_exact_stop
run_case 'failed competing acquisition never named-stops another launcher' case_failed_competing_acquisition
run_case 'authoritative state inventory failure prevents launching or stopping' case_inventory_failure
run_case 'name inventory failure prevents launching or stopping' case_name_inventory_failure
run_case 'per-VM lock contention preserves its owner without invoking Tart' case_lock_contention
run_case 'successful runner releases its fixture-specific per-VM lock' case_lock_release_success
run_case 'failed runner releases its fixture-specific per-VM lock' case_lock_release_failure
run_case 'password bootstraps once, then verified private key protects every SSH/SCP phase' case_key_transport
run_case 'password readiness retry preserves existing keys without duplicate run-key entries' case_key_bootstrap_idempotent
run_case 'rejected key fails before preflight/copy/install without password fallback' case_key_verification_failure
run_case 'key generation failure preserves exit 35 and removes partial private/public files' case_key_generation_failure
run_case 'installer failure still deletes both ephemeral key files and their private directory' case_key_failure_cleanup
run_case 'successful GUI run leaves VM open but deletes its local SSH key files' case_key_gui_cleanup
run_case 'key cleanup failure cannot publish PASS and EXIT retries cleanup' case_key_cleanup_failure
run_case 'help does not touch VM tooling' case_help
run_case 'unknown command fails without VM mutation' case_unknown_command
run_case 'unknown run option fails without VM mutation' case_unknown_option
printf '\nResults: %s passed, %s failed, %s total\n' "$PASSED" "$FAILED" "$COUNT"
[[ "$FAILED" -eq 0 ]]
