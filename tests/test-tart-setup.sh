#!/bin/bash
# Host-safe regression tests. No real Tart, SSH, brew, IPSW download or VM is used.
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/tart-setup-tests.XXXXXX")
cleanup_tests() {
	local state pid
	for state in "$TEST_ROOT"/case-*/state/pid; do
		[[ -f "$state" ]] || continue
		read -r pid <"$state" || continue
		# Only bounded launcher PIDs written by this suite's mocks are touched.
		kill "$pid" 2>/dev/null || true
	done
	rm -rf "$TEST_ROOT"
}
trap cleanup_tests EXIT
COUNT=0
FIXTURE=""
STATUS=0

new_fixture() {
	COUNT=$((COUNT + 1))
	FIXTURE="$TEST_ROOT/case-$COUNT"
	mkdir -p "$FIXTURE/bin" "$FIXTURE/home" "$FIXTURE/state"
	cat > "$FIXTURE/bin/uname" <<'MOCK'
#!/bin/bash
if [[ "${1:-}" == -m ]]; then printf '%s\n' "${MOCK_ARCH:-arm64}"; else printf '%s\n' "${MOCK_OS:-Darwin}"; fi
MOCK
	cat > "$FIXTURE/bin/sw_vers" <<'MOCK'
#!/bin/bash
printf '%s\n' "${MOCK_HOST_VERSION:-27.0.1}"
MOCK
	cat > "$FIXTURE/bin/tart" <<'MOCK'
#!/bin/bash
set -eu
printf '%s\n' "$*" >> "$MOCK_LOG"
case "$1" in
--version) echo '2.41.1' ;;
list)
	[[ "${MOCK_LIST_FAIL:-false}" != true ]] || exit 31
	printf '%s\n' "${MOCK_EXISTING:-}"
	;;
run)
	if [[ "${2:-}" == --help ]]; then
		if [[ "${MOCK_CAPABILITY:-true}" == true ]]; then echo 'run [--provisioning-opts <opts>]'; else echo 'run [--no-graphics]'; fi
	else
		attempt=0
		if [[ -f "$MOCK_STATE/run-attempts" ]]; then read -r attempt <"$MOCK_STATE/run-attempts"; fi
		attempt=$((attempt + 1))
		printf '%s\n' "$attempt" >"$MOCK_STATE/run-attempts"
		if [[ "${MOCK_NONLOCK_BOOT_FAILURE:-false}" == true ]]; then
			printf 'Invalid virtual machine configuration: unrelated boot failure.\n' >&2
			exit 34
		fi
		if [[ "$attempt" -le "${MOCK_STORAGE_LOCK_FAILURES:-0}" ]]; then
			printf 'Error Domain=VZErrorDomain Code=2 "Failed to lock auxiliary storage."\n' >&2
			exit 35
		fi
		[[ "${MOCK_RUN_FAIL:-false}" != true ]] || exit 34
		printf '%s\n' "$$" > "$MOCK_STATE/pid"
		exec /bin/sleep 60
	fi
	;;
create) [[ "${MOCK_CREATE_FAIL:-false}" != true ]] || exit 43 ;;
clone|set|delete) ;;
ip)
	[[ -f "$MOCK_STATE/pid" ]] || exit 1
	echo 192.0.2.27
	;;
stop)
	if [[ -f "$MOCK_STATE/pid" ]]; then
		read -r pid < "$MOCK_STATE/pid"
		kill "$pid" 2>/dev/null || true
		[[ "${MOCK_STOP_FAIL:-false}" != true ]] || exit 44
	else
		# Tart exits 2 when asked to stop an already-stopped VM.
		exit 2
	fi
	;;
get) echo 'mock VM details' ;;
*) echo "Unexpected Tart command: $*" >&2; exit 99 ;;
esac
MOCK
	cat > "$FIXTURE/bin/sshpass" <<'MOCK'
#!/bin/bash
set -eu
[[ "$1" == -P && "$2" == "${VM_USER:-admin}@192.0.2.27's password:" && "$3" == -e ]] || exit 82
[[ "${SSHPASS:-}" == "${VM_PASS:-admin}" ]] || exit 83
shift 3
exec "$@"
MOCK
	cat > "$FIXTURE/bin/ssh" <<'MOCK'
#!/bin/bash
set -eu
printf '%s\n' "$*" >> "$MOCK_SSH_LOG"
[[ "$*" == *'-F /dev/null'* && "$*" == *'IdentityAgent=none'* && "$*" == *'ForwardAgent=no'* && "$*" == *'PreferredAuthentications=password'* ]] || exit 84
[[ "${MOCK_SSH_FAIL:-false}" != true ]] || exit 255
for arg in "$@"; do command_arg="$arg"; done
if [[ "$command_arg" == 'sw_vers -productVersion' && "${MOCK_SSH_FLAKE_VERSION:-0}" -gt 0 ]]; then
	if [[ ! -f "$MOCK_STATE/sw_vers-flaked" ]]; then
		touch "$MOCK_STATE/sw_vers-flaked"
		exit 255
	fi
fi
case "$command_arg" in
true) ;;
'sw_vers -productVersion') printf '%s\n' "${MOCK_GUEST_VERSION:-27.0.1}" ;;
'df -h / /System/Volumes/Data') echo 'Filesystem Size Used Avail'; echo '/dev/mock 140Gi 20Gi 120Gi' ;;
*) echo "Unexpected SSH command: $command_arg" >&2; exit 85 ;;
esac
MOCK
	cat > "$FIXTURE/bin/sleep" <<'MOCK'
#!/bin/bash
exec /bin/sleep 0.05
MOCK
	chmod +x "$FIXTURE/bin/"*
}

run_setup() {
	STATUS=0
	env -i HOME="$FIXTURE/home" PATH="$FIXTURE/bin:/usr/bin:/bin" \
		MOCK_STATE="$FIXTURE/state" MOCK_LOG="$FIXTURE/tart.log" MOCK_SSH_LOG="$FIXTURE/ssh.log" \
		TART_BIN="$FIXTURE/bin/tart" TART_LOCK_ROOT="$FIXTURE/locks" VM_BOOT_TIMEOUT=3 VM_POLL_INTERVAL=1 \
		"$@" /bin/bash "$PROJECT_DIR/scripts/tart-setup.sh" > "$FIXTURE/output.log" 2>&1 || STATUS=$?
}

fail() {
	printf 'FAIL: %s\n' "$1" >&2
	if [[ -f "$FIXTURE/output.log" ]]; then while IFS= read -r line; do printf '%s\n' "$line" >&2; done < "$FIXTURE/output.log"; fi
	exit 1
}
assert_success() { [[ "$STATUS" -eq 0 ]] || fail "expected success, got $STATUS"; }
assert_failure() { [[ "$STATUS" -ne 0 ]] || fail 'expected failure, got success'; }
assert_contains() { grep -Fq -- "$2" "$1" || fail "missing '$2' in $1"; }
assert_absent() { if [[ -f "$1" ]] && grep -Fq -- "$2" "$1"; then fail "unexpected '$2' in $1"; fi; }
assert_no_mutation() {
	assert_absent "$FIXTURE/tart.log" 'create '
	assert_absent "$FIXTURE/tart.log" 'clone '
	assert_absent "$FIXTURE/tart.log" 'delete '
	assert_absent "$FIXTURE/tart.log" 'stop '
}
pass() { printf 'PASS: %s\n' "$1"; }

new_fixture
run_setup
assert_success
assert_contains "$FIXTURE/tart.log" 'create macos-test --from-ipsw=https://updates.cdn-apple.com/2026FallFCS/59241290-5d51-4ca8-9df4-31624b9a4eac/UniversalMac_27.0.1_26A434_Restore.ipsw --disk-size=150'
assert_contains "$FIXTURE/tart.log" 'run macos-test --no-graphics --provisioning-opts=fullName=Managed via Tart,username=admin,password=admin,logsInAutomatically=true,enablesRemoteLogin=true'
assert_contains "$FIXTURE/tart.log" 'list --source local --quiet'
assert_contains "$FIXTURE/tart.log" 'stop macos-test'
assert_contains "$FIXTURE/output.log" 'Validated guest macOS 27.0.1'
assert_contains "$FIXTURE/output.log" 'is stopped and ready for testing'
assert_absent "$FIXTURE/output.log" 'password=admin'
pass 'defaults pin macOS 27.0.1, provision first boot, validate SSH/version/capacity, and stop VM'

new_fixture
run_setup MOCK_HOST_VERSION=26.3
assert_failure
assert_contains "$FIXTURE/output.log" 'requires macOS 27 or newer on the host'
assert_no_mutation
pass 'older host fails before downloading or altering any VM'

new_fixture
run_setup MOCK_CAPABILITY=false
assert_failure
assert_contains "$FIXTURE/output.log" 'lacks --provisioning-opts'
assert_no_mutation
pass 'older Tart fails before downloading or altering any VM'

new_fixture
run_setup MOCK_EXISTING=macos-test
assert_failure
assert_contains "$FIXTURE/output.log" 'already exists and was preserved'
assert_no_mutation
pass 'an exact existing VM is preserved without a prompt'

new_fixture
run_setup MOCK_EXISTING=macos-test-backup
assert_success
assert_contains "$FIXTURE/tart.log" 'create macos-test '
assert_absent "$FIXTURE/tart.log" 'delete '
pass 'substring VM names never match'

new_fixture
run_setup MOCK_EXISTING=macos-test RECREATE_VM=true
assert_success
assert_contains "$FIXTURE/tart.log" 'stop macos-test'
assert_contains "$FIXTURE/tart.log" 'delete macos-test'
# The mock's stop exits 2 (already stopped) here, proving recreation tolerates it.
assert_contains "$FIXTURE/tart.log" 'create macos-test '
pass 'recreation requires explicit opt-in and tolerates an already-stopped VM'

new_fixture
run_setup MOCK_GUEST_VERSION=26.3
assert_failure
assert_contains "$FIXTURE/output.log" 'expected major 27; refusing a silent downgrade'
assert_contains "$FIXTURE/tart.log" 'stop macos-test'
assert_absent "$FIXTURE/output.log" 'Setup complete'
pass 'wrong guest major fails and stops only the launched VM'

new_fixture
run_setup MOCK_CREATE_FAIL=true
[[ "$STATUS" -eq 43 ]] || fail "create exit 43 lost: got $STATUS"
assert_absent "$FIXTURE/tart.log" 'run macos-test '
assert_absent "$FIXTURE/tart.log" 'stop '
pass 'failed restore propagates its status and never claims to own a running VM'

new_fixture
run_setup USE_IPSW=false IMAGE=ghcr.io/example/custom@sha256:abc MOCK_GUEST_VERSION=26.3 EXPECTED_MACOS_MAJOR=26 MOCK_HOST_VERSION=26.3 DISK_SIZE=80
assert_success
assert_contains "$FIXTURE/tart.log" 'clone ghcr.io/example/custom@sha256:abc macos-test'
assert_contains "$FIXTURE/tart.log" 'set macos-test --disk-size 80'
assert_contains "$FIXTURE/tart.log" 'run macos-test --no-graphics'
assert_absent "$FIXTURE/tart.log" '--provisioning-opts'
assert_absent "$FIXTURE/tart.log" 'create '
pass 'explicit prebuilt/image override supports older guests without IPSW provisioning'

new_fixture
run_setup USE_IPSW=false MACOS_VERSION=golden-gate
assert_success
assert_contains "$FIXTURE/tart.log" 'clone ghcr.io/cirruslabs/macos-golden-gate-vanilla:latest macos-test'
pass 'prebuilt default selects Golden Gate rather than Tahoe'

new_fixture
run_setup MOCK_SSH_FAIL=true VM_BOOT_TIMEOUT=1
assert_failure
assert_contains "$FIXTURE/output.log" 'Timed out waiting for SSH'
assert_contains "$FIXTURE/tart.log" 'stop macos-test'
pass 'SSH readiness has a bounded timeout and stops the launched VM'

new_fixture
run_setup MOCK_SSH_FLAKE_VERSION=1 SSH_RETRY_DELAY=0
assert_success
assert_contains "$FIXTURE/output.log" 'Validated guest macOS 27.0.1'
pass 'transient post-boot SSH failure is retried instead of aborting setup'

new_fixture
run_setup VM_PASS='do-not-log,this'
assert_failure
assert_no_mutation
assert_absent "$FIXTURE/output.log" 'do-not-log'
pass 'unsupported provisioning delimiters fail without disclosing the password'

new_fixture
run_setup VM_USER=testuser VM_PASS='test-secret' VM_NAME=macos-27-smoke IPSW_URL=https://example.invalid/custom.ipsw DISK_SIZE=160
assert_success
assert_contains "$FIXTURE/tart.log" 'create macos-27-smoke --from-ipsw=https://example.invalid/custom.ipsw --disk-size=160'
assert_contains "$FIXTURE/tart.log" 'username=testuser,password=test-secret'
assert_contains "$FIXTURE/output.log" 'VM_NAME=macos-27-smoke EXPECTED_MACOS_MAJOR=27'
assert_absent "$FIXTURE/output.log" 'test-secret'
pass 'custom executable, VM name, account and restore URL propagate safely'

new_fixture
run_setup MOCK_LIST_FAIL=true
[[ "$STATUS" -eq 31 ]] || fail "list failure exit 31 lost: got $STATUS"
assert_no_mutation
pass 'failed inventory lookup cannot become permission to recreate a VM'

new_fixture
run_setup MOCK_STOP_FAIL=true
assert_failure
assert_absent "$FIXTURE/output.log" 'Setup complete'
pass 'failed VM shutdown invalidates setup success'

new_fixture
run_setup MOCK_STORAGE_LOCK_FAILURES=1
assert_success
[[ "$(<"$FIXTURE/state/run-attempts")" == 2 ]] || fail 'transient storage lock must launch exactly twice'
assert_contains "$FIXTURE/output.log" 'retrying first boot (1/2)'
assert_absent "$FIXTURE/output.log" 'retrying first boot (2/2)'
assert_contains "$FIXTURE/tart.log" 'stop macos-test'
[[ ! -d "$FIXTURE/locks/macos-test.lock" ]] || fail 'successful retry leaked its lock'
pass 'only a transient auxiliary-storage lock retries, then completes first boot'

new_fixture
run_setup MOCK_STORAGE_LOCK_FAILURES=99
assert_failure
[[ "$(<"$FIXTURE/state/run-attempts")" == 3 ]] || fail 'persistent storage lock must stop after initial launch plus two retries'
assert_contains "$FIXTURE/output.log" 'retrying first boot (2/2)'
assert_contains "$FIXTURE/output.log" 'Failed to lock auxiliary storage.'
assert_contains "$FIXTURE/output.log" 'VM launcher exited before SSH became ready'
assert_absent "$FIXTURE/tart.log" 'stop '
[[ ! -d "$FIXTURE/locks/macos-test.lock" ]] || fail 'exhausted retry leaked its lock'
pass 'persistent storage lock exhausts exactly two retries without named-stopping a dead launcher'

new_fixture
run_setup MOCK_NONLOCK_BOOT_FAILURE=true
assert_failure
[[ "$(<"$FIXTURE/state/run-attempts")" == 1 ]] || fail 'unrelated boot errors must not be retried'
assert_contains "$FIXTURE/output.log" 'unrelated boot failure'
assert_absent "$FIXTURE/output.log" 'retrying first boot'
assert_absent "$FIXTURE/tart.log" 'stop '
pass 'non-lock boot failure is not retried and never named-stops an unowned VM'

new_fixture
mkdir -p "$FIXTURE/locks/macos-test.lock"
printf 'other harness owns this lock\n' >"$FIXTURE/locks/macos-test.lock/owner"
run_setup
assert_failure
assert_contains "$FIXTURE/output.log" 'Another setup/test owns'
assert_no_mutation
[[ -f "$FIXTURE/locks/macos-test.lock/owner" ]] || fail 'contended lock was removed or altered'
assert_contains "$FIXTURE/locks/macos-test.lock/owner" 'other harness owns this lock'
pass 'lock contention preserves another owner and prevents all VM mutation'

new_fixture
run_setup
assert_success
[[ ! -d "$FIXTURE/locks/macos-test.lock" ]] || fail 'successful setup leaked its lock'
pass 'successful setup releases its fixture-specific per-VM lock'

new_fixture
run_setup MOCK_CREATE_FAIL=true
assert_failure
[[ ! -d "$FIXTURE/locks/macos-test.lock" ]] || fail 'failed setup leaked its lock'
pass 'failed setup releases its fixture-specific per-VM lock'

printf '\nAll %s Tart setup regression tests passed.\n' "$COUNT"
