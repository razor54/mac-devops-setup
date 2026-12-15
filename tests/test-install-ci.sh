#!/bin/bash
# Hermetic installer regression tests. No VM, network, real brew/sudo/git/Ansible.
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/mac-devops-ci-tests.XXXXXX")
trap 'rm -rf "$TEST_ROOT"' EXIT
FIXTURES="$TEST_ROOT/fixtures"
mkdir -p "$FIXTURES"

cat >"$FIXTURES/tool" <<'MOCK'
#!/bin/bash
set -eu
tool=${0##*/}
case "$tool" in
brew)
	case "${1:-}" in
	shellenv) exit 0 ;;
	doctor) exit 0 ;;
	install)
		if [[ "$MOCK_MODE" == brew-failure && "${2:-}" == ansible ]]; then exit 23; fi
		exit 0 ;;
	*) echo "Unexpected mock brew arguments" >&2; exit 89 ;;
	esac ;;
xcode-select)
	/usr/bin/touch "$MOCK_CASE_DIR/xcode.checked"
	if [[ "$MOCK_MODE" == no-clt-package ]]; then exit 1; fi
	if [[ "$MOCK_MODE" == clt-password-required ]]; then
		[[ -e "$MOCK_CASE_DIR/authenticated" && -e "$MOCK_CASE_DIR/sudoers.ready" ]] || { echo 'CLT reached before privilege preparation' >&2; exit 93; }
		[[ -e "$MOCK_CASE_DIR/clt.installed" ]] || exit 1
	fi
	printf '/Library/Developer/CommandLineTools\n' ;;
softwareupdate)
	case "${1:-}" in
	-l)
		if [[ "$MOCK_MODE" == clt-password-required ]]; then
			printf '* Label: Command Line Tools for Xcode 27.0-27.0\n'
		else
			printf 'No updates available.\n'
		fi ;;
	-i)
		[[ "${MOCK_SUDO_AUTHORIZED:-}" == true && -e "$MOCK_CASE_DIR/sudoers" && -e "$MOCK_CASE_DIR/sudoers.ready" ]] || { echo 'CLT install was not authenticated through sudo' >&2; exit 94; }
		[[ "${2:-}" == 'Command Line Tools for Xcode 27.0-27.0' && "${3:-}" == --verbose ]] || exit 95
		/usr/bin/touch "$MOCK_CASE_DIR/clt.installed" ;;
	*) echo 'Unexpected mock softwareupdate invocation' >&2; exit 89 ;;
	esac ;;
sudo)
	printf '%s\n' "$*" >>"$MOCK_CASE_DIR/sudo.args"
	password_stdin=false
	validate_only=false
	while [[ $# -gt 0 ]]; do
		case "$1" in
		-n|-k) shift ;;
		-S) password_stdin=true; shift ;;
		-p) shift 2 ;;
		-v) validate_only=true; shift ;;
		*) break ;;
		esac
	done
	if [[ "$password_stdin" == true ]]; then
		IFS= read -r supplied_password
		[[ "$supplied_password" == "${ANSIBLE_BECOME_PASSWORD:-}" ]] || exit 18
		if [[ "$MOCK_MODE" == authentication-failure ]]; then exit 17; fi
		/usr/bin/touch "$MOCK_CASE_DIR/authenticated"
	fi
	if [[ "$validate_only" == true ]]; then
		# This ticket deliberately does NOT authorize a different non-TTY
		# command/pipeline. Modeling it as shared state hid the live failure.
		/usr/bin/touch "$MOCK_CASE_DIR/validation.timestamp"
		exit 0
	fi
	case "$MOCK_MODE" in
	password-required|clt-password-required|existing-brew-password-required|authentication-failure|timestamp-isolated)
		if [[ "$password_stdin" != true && ! -e "$MOCK_CASE_DIR/sudoers.ready" ]]; then exit 1; fi ;;
	esac
	case "${1:-}" in
	true)
		printf '%s\n' "$PPID" >>"$MOCK_CASE_DIR/sudo.parents" ;;
	/bin/sh)
		# Inspect, but NEVER execute a root helper targeting real /etc/sudoers.d.
		[[ "$#" -eq 6 && "$2" == -c && "$4" == mac-devops-ci-sudoers && "$5" == actual-ci-account ]] || exit 99
		[[ "$6" == /etc/sudoers.d/99-mac-devops-setup-ci-* ]] || exit 99
		[[ "$3" == *'"$1" >"$2"'* && "$3" == *'chmod 440 "$2"'* ]] || exit 99
		printf '%s\n' "$6" >"$MOCK_CASE_DIR/sudoers.target"
		if [[ "$MOCK_MODE" == sudoers-write-failure ]]; then
			/usr/bin/touch "$MOCK_CASE_DIR/sudoers.removed"
			exit 29
		fi
		# Execute the actual shell body unprivileged, replacing ONLY its path
		# argument with a fixture path. This also checks its partial-file trap.
		helper_status=0
		/bin/sh -c "$3" "$4" "$5" "$MOCK_CASE_DIR/sudoers" || helper_status=$?
		if [[ "$helper_status" -ne 0 ]]; then
			[[ -e "$MOCK_CASE_DIR/sudoers" ]] || /usr/bin/touch "$MOCK_CASE_DIR/sudoers.removed"
			exit "$helper_status"
		fi
		[[ "$(ls -ld "$MOCK_CASE_DIR/sudoers" | awk '{print substr($1, 1, 10)}')" == -r--r----- ]] || exit 99
		[[ "$password_stdin" != true ]] || /usr/bin/touch "$MOCK_CASE_DIR/password-helper.called"
		/usr/bin/touch "$MOCK_CASE_DIR/sudoers.ready" ;;
	tee)
		printf '%s\n' "$2" >"$MOCK_CASE_DIR/sudoers.target"
		/bin/cat >"$MOCK_CASE_DIR/sudoers" ;;
	softwareupdate)
		MOCK_SUDO_AUTHORIZED=true "$@" ;;
	rm)
		if [[ "$MOCK_MODE" == cleanup-failure ]]; then exit 73; fi
		/bin/rm -f "$MOCK_CASE_DIR/sudoers"
		/usr/bin/touch "$MOCK_CASE_DIR/sudoers.removed" ;;
	*) echo 'Unexpected mock sudo invocation' >&2; exit 89 ;;
	esac ;;
curl)
	if [[ "$MOCK_MODE" == curl-failure ]]; then exit 22; fi
	case "$*" in
	*Homebrew/install*)
		printf 'cp "$MOCK_FIXTURES/brew" "$MOCK_BIN/brew"\nchmod +x "$MOCK_BIN/brew"\n' ;;
	*) echo 'Unexpected download in regression fixture' >&2; exit 89 ;;
	esac ;;
ansible-galaxy) exit 0 ;;
ansible-playbook)
	[[ ! -e "$CI_SUCCESS_FILE" ]] || { echo 'Premature success marker' >&2; exit 90; }
	if [[ "$MOCK_MODE" == existing-brew-password-required ]]; then
		[[ -e "$MOCK_BIN/brew" && -e "$MOCK_CASE_DIR/sudoers" && -e "$MOCK_CASE_DIR/sudoers.ready" ]] || { echo 'Cask retry has no prepared sudoers policy' >&2; exit 96; }
		# Model the separate Homebrew/cask subprocess, not Ansible become.
		/bin/bash -c 'sudo -n true' || exit 97
		/usr/bin/touch "$MOCK_CASE_DIR/cask.sudo.checked"
	fi
	printf '%s\n' "$@" >"$MOCK_CASE_DIR/ansible.args"
	while [[ $# -gt 0 ]]; do
		if [[ "$1" == --become-password-file ]]; then
			shift
			printf '%s\n' "$1" >"$MOCK_CASE_DIR/password.path"
			mode=$(ls -ld "$1" | awk '{ print substr($1, 1, 10) }')
			[[ "$mode" == -rw------- ]] || { echo "Password file mode is not 0600" >&2; exit 91; }
			[[ "$(/bin/cat "$1")" == "$ANSIBLE_BECOME_PASSWORD" ]] || exit 92
			/usr/bin/touch "$MOCK_CASE_DIR/password.checked"
		fi
		shift
	done
	/usr/bin/touch "$MOCK_CASE_DIR/ansible.called"
	if [[ "$MOCK_MODE" == ansible-failure ]]; then exit 42; fi ;;
defaults)
	[[ ! -e "$CI_SUCCESS_FILE" ]] || { echo 'Premature success marker' >&2; exit 90; }
	if [[ "$MOCK_MODE" == existing-brew-password-required ]]; then
		[[ -e "$MOCK_CASE_DIR/sudoers" ]] || { echo 'Privilege policy removed before final installer stage' >&2; exit 98; }
	fi
	/usr/bin/touch "$MOCK_CASE_DIR/final-step.called"
	if [[ "$MOCK_MODE" == late-failure ]]; then exit 37; fi ;;
sleep) /bin/sleep 0.02 ;;
touch)
	if [[ "$*" == /tmp/.com.apple.dt.CommandLineTools.installondemand.in-progress ]]; then
		/usr/bin/touch "$MOCK_CASE_DIR/clt-indicator"
	else
		/usr/bin/touch "$@"
	fi ;;
rm)
	if [[ "$*" == '-f /tmp/.com.apple.dt.CommandLineTools.installondemand.in-progress' ]]; then
		/bin/rm -f "$MOCK_CASE_DIR/clt-indicator"
	else
		/bin/rm "$@"
	fi ;;
chmod)
	case "${1:-}" in
	440)
		[[ "${2:-}" == "$MOCK_CASE_DIR/sudoers" ]] || exit 99
		if [[ "$MOCK_MODE" == sudoers-permissions-failure ]]; then exit 30; fi ;;
	600) [[ "${2:-}" == "$MOCK_CASE_DIR/tmp/"mac-devops-ansible.* ]] || exit 99 ;;
	+x) [[ "${2:-}" == "$MOCK_BIN/brew" ]] || exit 99 ;;
	*) echo 'Unexpected fixture chmod arguments' >&2; exit 99 ;;
	esac
	/bin/chmod "$@" ;;
id)
	[[ "$#" -eq 1 && "$1" == -un ]] || exit 89
	printf 'actual-ci-account\n' ;;
git|vim)
	echo "Unexpected $tool in regression fixture; refusing real execution" >&2
	exit 89 ;;
*) echo "Unknown mock executable: $tool" >&2; exit 89 ;;
esac
MOCK
chmod +x "$FIXTURES/tool"
cp "$FIXTURES/tool" "$FIXTURES/brew"

fail() {
	printf 'FAIL: %s\n' "$*" >&2
	if [[ -f "${CASE_DIR:-}/output.log" ]]; then
		printf 'Installer output:\n' >&2
		# Test credentials are fixture-only, but avoid printing Ansible arguments.
		tail -n 35 "$CASE_DIR/output.log" >&2
	fi
	exit 1
}

new_case() {
	CASE_NAME=$1
	CASE_DIR="$TEST_ROOT/$CASE_NAME"
	mkdir -p "$CASE_DIR/bin" "$CASE_DIR/home/mac-devops-setup" "$CASE_DIR/tmp"
	local tool
	for tool in xcode-select softwareupdate sudo curl ansible-galaxy ansible-playbook defaults sleep touch rm git vim id chmod; do
		cp "$FIXTURES/tool" "$CASE_DIR/bin/$tool"
	done
	cp "$FIXTURES/brew" "$CASE_DIR/bin/brew"
	# Skip unrelated post-install checkouts; any accidental external execution
	# still hits refusing git/vim mocks rather than the real host executables.
	mkdir -p "$CASE_DIR/home/.oh-my-zsh/custom/themes/powerlevel10k" \
		"$CASE_DIR/home/.oh-my-zsh/custom/plugins/zsh-syntax-highlighting" \
		"$CASE_DIR/home/.oh-my-zsh/custom/plugins/zsh-autosuggestions" \
		"$CASE_DIR/home/.vim/pack/vendor/start/nerdtree" "$CASE_DIR/home/maximum-awesome"
	MODE=success
	TEST_TOKEN=""
	TEST_CASKS=""
	TEST_PASSWORD=""
	TEST_USER=ci-fixture
	INSTALLER="$PROJECT_DIR/Install.sh"
	INTERACTIVE=false
}

run_case() {
	if (
		unset GITHUB_ACCESS_TOKEN INSTALL_CASK_APPS ANSIBLE_BECOME_PASSWORD BASH_ENV ENV ZSH_CUSTOM CI_SUCCESS_FILE CI_RUN_ID
		export HOME="$CASE_DIR/home" USER="$TEST_USER"
		export PATH="$CASE_DIR/bin:/usr/bin:/bin"
		export TMPDIR="$CASE_DIR/tmp" MOCK_CASE_DIR="$CASE_DIR" MOCK_FIXTURES="$FIXTURES" MOCK_BIN="$CASE_DIR/bin" MOCK_MODE="$MODE"
		export CI_SUCCESS_FILE="$CASE_DIR/success" CI_RUN_ID="$CASE_NAME"
		[[ -z "$TEST_TOKEN" ]] || export GITHUB_ACCESS_TOKEN="$TEST_TOKEN"
		[[ -z "$TEST_CASKS" ]] || export INSTALL_CASK_APPS="$TEST_CASKS"
		[[ -z "$TEST_PASSWORD" ]] || export ANSIBLE_BECOME_PASSWORD="$TEST_PASSWORD"
		cd "$PROJECT_DIR"
		if [[ "$INTERACTIVE" == true ]]; then
			printf 'n\n' | /bin/bash "$INSTALLER"
		else
			exec /bin/bash "$INSTALLER" --ci
		fi
	) >"$CASE_DIR/output.log" 2>&1; then
		STATUS=0
	else
		STATUS=$?
	fi
	/bin/sleep 0.05
}

assert_clean() {
	[[ ! -e "$CASE_DIR/sudoers" ]] || fail 'Temporary sudoers rule leaked'
	if [[ -e "$CASE_DIR/password.path" ]]; then
		local password_path
		password_path=$(<"$CASE_DIR/password.path")
		[[ "$password_path" == "$CASE_DIR/tmp/"mac-devops-ansible.* ]] || fail 'Password path is not a private mktemp path'
		[[ ! -e "$password_path" ]] || fail 'Become password file leaked'
	fi
	[[ -z "$(find "$CASE_DIR/tmp" -name 'mac-devops-ansible.*' -print)" ]] || fail 'Password temp file leaked before Ansible invocation'
	[[ ! -e "$CASE_DIR/clt-indicator" ]] || fail 'CLT indicator leaked'
	if [[ -f "$CASE_DIR/sudo.parents" ]]; then
		local pid
		while IFS= read -r pid; do
			if /bin/kill -0 "$pid" 2>/dev/null; then fail "Installer/keepalive process $pid remains alive"; fi
		done <"$CASE_DIR/sudo.parents"
	fi
}

assert_success() {
	[[ "$STATUS" -eq 0 ]] || fail "Expected success, got $STATUS"
	[[ -f "$CASE_DIR/success" && "$(<"$CASE_DIR/success")" == "$CASE_NAME" ]] || fail 'Missing or incorrect run-specific marker'
	[[ -f "$CASE_DIR/final-step.called" ]] || fail 'Success before final install step'
	assert_clean
}

assert_failure() {
	[[ "$STATUS" -ne 0 ]] || fail 'Failure was masked as exit 0'
	[[ ! -e "$CASE_DIR/success" ]] || fail 'Failure left a success marker'
	assert_clean
}

new_case unset-optionals
run_case
assert_success
grep -qx 'dotfiles_repo=https://github.com/razor54/dotfiles.git' "$CASE_DIR/ansible.args" || fail 'No-PAT path did not use public HTTPS'
grep -qx 'requires_github_token,cask_apps' "$CASE_DIR/ansible.args" || fail 'Default skip tags incorrect'
[[ ! -e "$CASE_DIR/password.path" ]] || fail 'Password file created without a password'
printf 'PASS: unset optional CI variables, no-PAT HTTPS and default cask skipping\n'

new_case pat-and-casks
TEST_TOKEN=fixture-token-not-a-real-credential
TEST_CASKS=true
run_case
assert_success
grep -qx "GITHUB_ACCESS_TOKEN=$TEST_TOKEN" "$CASE_DIR/ansible.args" || fail 'PAT not forwarded to Ansible'
if grep -q -e requires_github_token -e cask_apps -e dotfiles_repo= "$CASE_DIR/ansible.args"; then fail 'PAT/full-cask path was overridden or skipped'; fi
if grep -q "$TEST_TOKEN" "$CASE_DIR/output.log"; then fail 'PAT printed in installer output'; fi
printf 'PASS: PAT and explicit casks preserve authenticated full-install arguments\n'

new_case bootstrap-and-cleanup
rm "$CASE_DIR/bin/brew"
TEST_PASSWORD=fixture-password-not-a-real-credential
MODE=password-required
run_case
assert_success
[[ -e "$CASE_DIR/password.checked" && -e "$CASE_DIR/authenticated" && -e "$CASE_DIR/sudoers.removed" ]] || fail 'Did not exercise password authentication plus composed cleanup'
if grep -q "$TEST_PASSWORD" "$CASE_DIR/output.log"; then fail 'Become password printed in installer output'; fi
printf 'PASS: mocked Homebrew bootstrap, private password file and composed sudo/keepalive cleanup\n'

new_case isolated-sudo-timestamps
TEST_PASSWORD=fixture-password-not-a-real-credential
MODE=timestamp-isolated
# First reproduce the broken sequence using only the refusing/mock sudo.
# Validation succeeds, but a separate non-TTY invocation still requires a password.
if (
	export MOCK_CASE_DIR="$CASE_DIR" MOCK_MODE="$MODE" ANSIBLE_BECOME_PASSWORD="$TEST_PASSWORD"
	printf '%s\n' "$TEST_PASSWORD" | "$CASE_DIR/bin/sudo" -S -k -p '' -v
	printf 'old-rule\n' | "$CASE_DIR/bin/sudo" -n tee /etc/sudoers.d/fixture-only
) >"$CASE_DIR/timestamp-reproduction.log" 2>&1; then
	fail 'Sudo fixture incorrectly shares a validation timestamp across pipelines'
fi
[[ -e "$CASE_DIR/validation.timestamp" && ! -e "$CASE_DIR/sudoers" ]] || fail 'Isolated-timestamp reproducer did not reject the old sequence'
run_case
assert_success
[[ -e "$CASE_DIR/password-helper.called" ]] || fail 'Rule creation did not authenticate its own privileged invocation'
if grep -q "$TEST_PASSWORD" "$CASE_DIR/sudo.args" "$CASE_DIR/output.log"; then fail 'Password escaped stdin into arguments or logs'; fi
printf 'PASS: isolated sudo validation timestamp cannot authorize a later pipeline; creating helper authenticates itself\n'

new_case untrusted-user-environment
TEST_USER=$'root ALL=(ALL) NOPASSWD:ALL\nmalicious'
TEST_PASSWORD=fixture-password-not-a-real-credential
MODE=password-required
run_case
assert_success
if grep -Fq -- "$TEST_USER" "$CASE_DIR/sudo.args" "$CASE_DIR/output.log"; then fail 'Untrusted USER environment entered the sudoers command or logs'; fi
grep -Fq -- 'actual-ci-account' "$CASE_DIR/sudo.args" || fail 'Sudoers policy did not use id -un'
printf 'PASS: account identity comes from id -un rather than injectable USER environment\n'

new_case authenticated-clt
TEST_PASSWORD=fixture-password-not-a-real-credential
MODE=clt-password-required
run_case
assert_success
[[ -e "$CASE_DIR/authenticated" && -e "$CASE_DIR/clt.installed" && -e "$CASE_DIR/sudoers.removed" ]] || fail 'CLT did not exercise authentication, installation and cleanup'
grep -qx -- '-n softwareupdate -i Command Line Tools for Xcode 27.0-27.0 --verbose' "$CASE_DIR/sudo.args" || fail 'CLT install bypassed noninteractive sudo'
if grep -q "$TEST_PASSWORD" "$CASE_DIR/output.log"; then fail 'CLT authentication printed the password'; fi
printf 'PASS: CI authenticates before absent CLT and installs through noninteractive sudo\n'

new_case existing-brew-casks
TEST_PASSWORD=fixture-password-not-a-real-credential
TEST_CASKS=true
MODE=existing-brew-password-required
run_case
assert_success
[[ -e "$CASE_DIR/authenticated" && -e "$CASE_DIR/cask.sudo.checked" && -e "$CASE_DIR/sudoers.removed" ]] || fail 'Existing Homebrew bypassed full-profile privilege support'
[[ -e "$CASE_DIR/password.checked" ]] || fail 'Ansible password handling was not preserved'
if grep -q cask_apps "$CASE_DIR/ansible.args"; then fail 'Casks were skipped in privilege retry test'; fi
if grep -q "$TEST_PASSWORD" "$CASE_DIR/output.log"; then fail 'Cask privilege preparation printed the password'; fi
printf 'PASS: preexisting Homebrew retries retain sudo through cask subprocess and final steps\n'

new_case ansible-failure
rm "$CASE_DIR/bin/brew"
TEST_PASSWORD=fixture-password-not-a-real-credential
MODE=ansible-failure
printf 'stale-success\n' >"$CASE_DIR/success"
run_case
[[ "$STATUS" -eq 42 ]] || fail "Ansible failure status lost: $STATUS"
assert_failure
[[ -e "$CASE_DIR/password.checked" && -e "$CASE_DIR/sudoers.removed" ]] || fail 'Failure cleanup did not exercise all resources'
printf 'PASS: Ansible error preserves exit 42, clears stale marker and cleans all resources\n'

new_case nounset-failure
rm "$CASE_DIR/bin/brew"
TEST_PASSWORD=fixture-password-not-a-real-credential
# Inject the fault into a temporary copy, after the real password-file setup.
# This tests Apple Bash 3.2 nounset behavior without a production-only test hook.
awk 'index($0, "ansible-playbook setup-my-mac.yml \"${ANSIBLE_ARGS[@]}\"") { print "\t: \"$REGRESSION_DELIBERATELY_UNSET\"" } { print }' "$PROJECT_DIR/Install.sh" >"$CASE_DIR/Install-with-fault.sh"
INSTALLER="$CASE_DIR/Install-with-fault.sh"
run_case
assert_failure
grep -q 'REGRESSION_DELIBERATELY_UNSET: unbound variable' "$CASE_DIR/output.log" || fail 'Nounset fault was not reached'
[[ -e "$CASE_DIR/sudoers.removed" ]] || fail 'Nounset skipped sudo cleanup'
[[ ! -e "$CASE_DIR/ansible.called" ]] || fail 'Nounset injection did not precede Ansible'
printf 'PASS: Bash 3.2 nounset cannot become exit 0 and cleans password/sudo/keepalive\n'

new_case late-failure
MODE=late-failure
run_case
[[ "$STATUS" -eq 37 ]] || fail "Late-stage failure status lost: $STATUS"
assert_failure
[[ -e "$CASE_DIR/ansible.called" ]] || fail 'Late failure was not after Ansible'
printf 'PASS: success marker withheld on a post-Ansible failure\n'

new_case curl-failure
rm "$CASE_DIR/bin/brew"
MODE=curl-failure
run_case
[[ "$STATUS" -eq 22 ]] || fail "Download failure status lost: $STATUS"
assert_failure
[[ ! -e "$CASE_DIR/ansible.called" ]] || fail 'Failed download became a successful empty installer'
printf 'PASS: failed bootstrap download is not hidden and still cleans sudo/keepalive\n'

new_case no-clt-package
MODE=no-clt-package
run_case
assert_failure
grep -q 'no Command Line Tools package available for unattended installation' "$CASE_DIR/output.log" || fail 'Missing unattended CLT diagnostic'
[[ ! -e "$CASE_DIR/ansible.called" ]] || fail 'CLT failure continued into playbook'
printf 'PASS: unavailable CLT fails promptly without GUI fallback or infinite wait\n'

new_case cleanup-failure
# Existing Homebrew must still get a rule, and its failed removal must fail CI.
TEST_CASKS=true
MODE=cleanup-failure
run_case
[[ "$STATUS" -ne 0 && ! -e "$CASE_DIR/success" ]] || fail 'Cleanup failure left false success'
[[ -e "$CASE_DIR/final-step.called" ]] || fail 'Cleanup failure did not occur after completed install'
# The fixture deliberately refuses sudoers deletion, so assert the leftover
# exists rather than pretending cleanup succeeded; TEST_ROOT trap removes it.
[[ -e "$CASE_DIR/sudoers" ]] || fail 'Cleanup-failure fixture not exercised'
printf 'PASS: failed privileged cleanup with existing Homebrew invalidates the completion marker\n'

new_case missing-bootstrap-password
rm "$CASE_DIR/bin/brew"
MODE=password-required
run_case
assert_failure
grep -q 'passwordless sudo or ANSIBLE_BECOME_PASSWORD' "$CASE_DIR/output.log" || fail 'Missing noninteractive sudo diagnostic'
[[ ! -e "$CASE_DIR/authenticated" ]] || fail 'Attempted password prompt without credentials'
printf 'PASS: missing bootstrap sudo credentials fails without prompting\n'

new_case missing-existing-brew-password
MODE=password-required
run_case
assert_failure
grep -q 'passwordless sudo or ANSIBLE_BECOME_PASSWORD' "$CASE_DIR/output.log" || fail 'Existing Homebrew missing noninteractive sudo diagnostic'
[[ ! -e "$CASE_DIR/authenticated" && ! -e "$CASE_DIR/xcode.checked" && ! -e "$CASE_DIR/ansible.called" ]] || fail 'Missing CI credentials reached CLT or playbook'
printf 'PASS: existing Homebrew cannot bypass required CI authorization or cause a prompt\n'

new_case authentication-failure
TEST_PASSWORD=fixture-password-not-a-real-credential
MODE=authentication-failure
run_case
[[ "$STATUS" -eq 17 ]] || fail "Authentication failure status lost: $STATUS"
assert_failure
[[ ! -e "$CASE_DIR/xcode.checked" && ! -e "$CASE_DIR/ansible.called" ]] || fail 'Failed authentication continued to installation'
if grep -q "$TEST_PASSWORD" "$CASE_DIR/output.log"; then fail 'Failed authentication printed the password'; fi
printf 'PASS: rejected sudo authentication stops before CLT without leaking credentials\n'

new_case sudoers-write-failure
MODE=sudoers-write-failure
run_case
[[ "$STATUS" -eq 29 ]] || fail "Sudoers write failure status lost: $STATUS"
assert_failure
[[ ! -e "$CASE_DIR/xcode.checked" && -e "$CASE_DIR/sudoers.removed" ]] || fail 'Failed privilege preparation continued or skipped cleanup'
printf 'PASS: failed sudoers creation aborts before CLT and composes cleanup\n'

new_case sudoers-permissions-failure
MODE=sudoers-permissions-failure
run_case
[[ "$STATUS" -eq 30 ]] || fail "Sudoers permissions failure status lost: $STATUS"
assert_failure
[[ ! -e "$CASE_DIR/xcode.checked" && -e "$CASE_DIR/sudoers.removed" ]] || fail 'Partial sudoers preparation leaked or reached CLT'
printf 'PASS: partial sudoers preparation failure removes its rule and cannot pass\n'

new_case interactive-decline
INTERACTIVE=true
run_case
[[ "$STATUS" -eq 0 && ! -e "$CASE_DIR/ansible.called" && ! -e "$CASE_DIR/success" ]] || fail 'Interactive decline behavior changed'
assert_clean
printf 'PASS: non-CI decline remains interactive and does not emit CI success\n'

printf '\nAll 19 installer CI regression tests passed.\n'
