#!/bin/bash

CI_MODE=false
CI_COMPLETE=false
CI_SUDOERS_FILE=""
SUDO_KEEPALIVE_PID=""
CI_PASSWORD_FILE=""
CLT_INDICATOR_CREATED=false
LOG_FILE=""
for arg in "$@"; do
	case $arg in
	--ci) CI_MODE=true ;;
	esac
done

# Keep one cleanup handler: replacing EXIT traps leaks earlier resources.
cleanup_ci() {
	local status=$?
	trap - EXIT
	# Apple Bash 3.2 can report 0 to EXIT after a nounset error. Completion,
	# not just $?, determines whether a CI installation actually succeeded.
	if [[ "$CI_COMPLETE" != true && "$status" -eq 0 ]]; then
		status=1
	fi
	if [[ -n "$SUDO_KEEPALIVE_PID" ]]; then
		kill "$SUDO_KEEPALIVE_PID" 2>/dev/null || true
		wait "$SUDO_KEEPALIVE_PID" 2>/dev/null || true
	fi
	if [[ -n "$CI_PASSWORD_FILE" ]]; then
		rm -f "$CI_PASSWORD_FILE" || status=1
	fi
	if [[ -n "$CI_SUDOERS_FILE" ]]; then
		sudo -n rm -f "$CI_SUDOERS_FILE" || status=1
	fi
	if [[ "$CLT_INDICATOR_CREATED" == true ]]; then
		rm -f /tmp/.com.apple.dt.CommandLineTools.installondemand.in-progress || status=1
	fi
	if [[ "$status" -ne 0 ]]; then
		rm -f "$CI_SUCCESS_FILE" || true
	fi
	exit "$status"
}

# Download separately so a failed curl cannot become a successful empty shell.
run_remote_script() {
	local url=$1 script
	shift
	script=$(curl -fsSL "$url") || return $?
	"$@" -c "$script"
}

if [[ "$CI_MODE" == true ]]; then
	set -euo pipefail
	GITHUB_ACCESS_TOKEN="${GITHUB_ACCESS_TOKEN:-}"
	INSTALL_CASK_APPS="${INSTALL_CASK_APPS:-false}"
	ANSIBLE_BECOME_PASSWORD="${ANSIBLE_BECOME_PASSWORD:-}"
	CI_SUCCESS_FILE="${CI_SUCCESS_FILE:-$HOME/mac-devops-setup/.ci-success}"
	CI_RUN_ID="${CI_RUN_ID:-$(date +%s)-$$}"
	trap cleanup_ci EXIT
	trap 'exit 130' INT
	trap 'exit 143' TERM
	mkdir -p "$HOME/mac-devops-setup"
	rm -f "$CI_SUCCESS_FILE"
	LOG_FILE="$HOME/mac-devops-setup/install.log"
	exec > >(tee -a "$LOG_FILE") 2>&1
	echo "=== Install started at $(date) ==="
fi

# CLT and later Homebrew casks both need unattended administrative access.
# Keep this independent of Homebrew's presence so retries have the same policy.
if [[ "$CI_MODE" == true ]]; then
	# Do not validate with sudo -v and assume a later non-TTY pipeline shares
	# its timestamp. Authenticate the invocation that actually creates the rule.
	ci_user=$(id -un)
	[[ "$ci_user" =~ ^[A-Za-z_][A-Za-z0-9_.-]*$ ]] || {
		echo 'Cannot safely construct CI sudoers policy for this account name' >&2
		exit 1
	}
	ci_sudoers_target="/etc/sudoers.d/99-mac-devops-setup-ci-$$"
	ci_sudoers_script='set -eu
umask 077
trap '\''status=$?; trap - 0; if [ "$status" -ne 0 ]; then rm -f "$2" || :; fi; exit "$status"'\'' 0
printf '\''%s ALL=(ALL) NOPASSWD:ALL\n'\'' "$1" >"$2"
chmod 440 "$2"'
	if sudo -n true 2>/dev/null; then
		sudo -n /bin/sh -c "$ci_sudoers_script" mac-devops-ci-sudoers "$ci_user" "$ci_sudoers_target"
	else
		if [[ -z "$ANSIBLE_BECOME_PASSWORD" ]]; then
			echo "CI mode requires passwordless sudo or ANSIBLE_BECOME_PASSWORD for privileged installation" >&2
			exit 1
		fi
		printf '%s\n' "$ANSIBLE_BECOME_PASSWORD" | sudo -S -k -p '' \
			/bin/sh -c "$ci_sudoers_script" mac-devops-ci-sudoers "$ci_user" "$ci_sudoers_target"
	fi
	# The privileged helper cleans partial files itself. Track only a complete rule.
	CI_SUDOERS_FILE=$ci_sudoers_target
	while true; do
		sudo -n true
		sleep 20
		kill -0 "$$" || exit
	done 2>/dev/null &
	SUDO_KEEPALIVE_PID=$!
fi

printf "# Step 1 : Installing Xcode Command Line Tools\n"
if ! xcode-select -p &>/dev/null; then
	if [[ "$CI_MODE" == true ]]; then
		if [[ ! -e /tmp/.com.apple.dt.CommandLineTools.installondemand.in-progress ]]; then
			touch /tmp/.com.apple.dt.CommandLineTools.installondemand.in-progress
			CLT_INDICATOR_CREATED=true
		fi
		CLT_UPDATES=$(softwareupdate -l)
		CLT_PKG=$(printf '%s\n' "$CLT_UPDATES" | awk '/Label:.*Command Line Tools/ { sub(/^.*Label: */, ""); print; exit }')
		if [[ -z "$CLT_PKG" ]]; then
			echo "Error: no Command Line Tools package available for unattended installation" >&2
			exit 1
		fi
		echo "Installing: $CLT_PKG"
		sudo -n softwareupdate -i "$CLT_PKG" --verbose
		xcode-select -p >/dev/null
		if [[ "$CLT_INDICATOR_CREATED" == true ]]; then
			rm -f /tmp/.com.apple.dt.CommandLineTools.installondemand.in-progress
			CLT_INDICATOR_CREATED=false
		fi
	else
		xcode-select --install
	fi
else
	echo "Xcode Command Line Tools already installed"
fi

echo "# Step 2 : Installing Homebrew"
if ! command -v brew &>/dev/null; then
	if [[ "$CI_MODE" == true ]]; then
		NONINTERACTIVE=1 run_remote_script https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh /bin/bash
	else
		run_remote_script https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh /bin/bash
	fi
fi

# Prefer PATH (including an isolated test toolchain), then account for a fresh
# Homebrew install whose standard prefix is not in this shell's PATH yet.
if ! BREW_BIN=$(command -v brew); then
	for brew_candidate in /opt/homebrew/bin/brew /usr/local/bin/brew; do
		if [[ -x "$brew_candidate" ]]; then
			BREW_BIN=$brew_candidate
			break
		fi
	done
fi
if [[ -z "$BREW_BIN" ]]; then
	echo "Error: Homebrew installation did not provide a brew executable" >&2
	exit 1
fi
BREW_ENV=$("$BREW_BIN" shellenv)
eval "$BREW_ENV"
if ! grep -q 'brew shellenv' ~/.zprofile 2>/dev/null; then
	printf 'eval "$(%s shellenv)"\n' "$BREW_BIN" >>~/.zprofile
fi

brew doctor || true

echo "# Step 3 : Installing Python3"
brew install python
if ! grep -q '/usr/local/opt/python/libexec/bin' ~/.zshrc 2>/dev/null; then
	echo 'export PATH="/usr/local/opt/python/libexec/bin:$PATH"' >>~/.zshrc
fi
export PATH="/usr/local/opt/python/libexec/bin:$PATH"

echo "# Step 4 : Installing Ansible"
brew install ansible

echo "# Step 5 : Installing Git"
brew install git

echo "# Step 6 : Installing Ansible dependency collections"
ansible-galaxy install -r requirements.yml

if [[ "$CI_MODE" == true ]]; then
	echo "# Running ansible setup (CI mode)"
	ANSIBLE_ARGS=(-i inventory -e "ansible_become_password=")
	SKIP_TAGS=""

	export ANSIBLE_LOG_PATH="$HOME/mac-devops-setup/ansible.log"

	if [[ -n "$GITHUB_ACCESS_TOKEN" ]]; then
		ANSIBLE_ARGS+=(-e "GITHUB_ACCESS_TOKEN=${GITHUB_ACCESS_TOKEN}")
	else
		ANSIBLE_ARGS+=(-e "GITHUB_ACCESS_TOKEN=dummy-token-for-ci")
		ANSIBLE_ARGS+=(-e "dotfiles_repo=https://github.com/razor54/dotfiles.git")
		SKIP_TAGS="requires_github_token"
	fi

	if [[ "$INSTALL_CASK_APPS" != "true" ]]; then
		echo "# Skipping cask apps (set INSTALL_CASK_APPS=true to include)"
		SKIP_TAGS="${SKIP_TAGS:+$SKIP_TAGS,}cask_apps"
	fi

	if [[ -n "$SKIP_TAGS" ]]; then
		ANSIBLE_ARGS+=(--skip-tags "$SKIP_TAGS")
	fi

	if [[ -n "$ANSIBLE_BECOME_PASSWORD" ]]; then
		CI_PASSWORD_FILE=$(mktemp "${TMPDIR:-/tmp}/mac-devops-ansible.XXXXXX")
		chmod 600 "$CI_PASSWORD_FILE"
		printf '%s\n' "$ANSIBLE_BECOME_PASSWORD" >"$CI_PASSWORD_FILE"
		ANSIBLE_ARGS+=(--become-password-file "$CI_PASSWORD_FILE")
	fi

	ansible-playbook setup-my-mac.yml "${ANSIBLE_ARGS[@]}"
else
	while true; do
		read -p "Would you like execute the playbook now? (y/n) " yn
		case $yn in
		[Yy]*) break ;;
		[Nn]*)
			printf "\n Execute this command when you are ready:\n  ansible-playbook setup-my-mac.yml -i inventory \n"
			exit
			;;
		*) echo "Please answer yes or no." ;;
		esac
	done

	echo "# Running ansible setup"
	ansible-playbook setup-my-mac.yml -i inventory
fi

echo "# Step 7: install other tools"

if [[ ! -d ~/.oh-my-zsh ]]; then
	RUNZSH=no CHSH=no KEEP_ZSHRC=yes run_remote_script https://raw.githubusercontent.com/ohmyzsh/ohmyzsh/master/tools/install.sh sh
fi

ZSH_CUSTOM="${ZSH_CUSTOM:-$HOME/.oh-my-zsh/custom}"

if [[ ! -d "$ZSH_CUSTOM/themes/powerlevel10k" ]]; then
	git clone --depth=1 https://github.com/romkatv/powerlevel10k "$ZSH_CUSTOM/themes/powerlevel10k"
fi

if [[ ! -d ~/maximum-awesome ]]; then
	git clone --depth=1 https://github.com/flazz/vim-colorschemes /tmp/vim-colorschemes
	mkdir -p ~/maximum-awesome
	mv /tmp/vim-colorschemes/colors ~/maximum-awesome/
	rm -rf /tmp/vim-colorschemes
fi

if [[ ! -d "$ZSH_CUSTOM/plugins/zsh-syntax-highlighting" ]]; then
	git clone https://github.com/zsh-users/zsh-syntax-highlighting.git "$ZSH_CUSTOM/plugins/zsh-syntax-highlighting"
fi

if [[ ! -d "$ZSH_CUSTOM/plugins/zsh-autosuggestions" ]]; then
	git clone https://github.com/zsh-users/zsh-autosuggestions "$ZSH_CUSTOM/plugins/zsh-autosuggestions"
fi

if [[ ! -d ~/.vim/pack/vendor/start/nerdtree ]]; then
	git clone https://github.com/preservim/nerdtree.git ~/.vim/pack/vendor/start/nerdtree
	vim -u NONE -c "helptags ~/.vim/pack/vendor/start/nerdtree/doc" -c q
fi

# Restore dotfiles symlinks that oh-my-zsh may have overwritten
if [[ -d ~/dotfiles ]]; then
	echo "# Restoring dotfiles symlinks..."
	for dotfile in .zshrc .aliases .functions; do
		if [[ -f ~/dotfiles/$dotfile && ! -L ~/$dotfile ]]; then
			echo "  Restoring $dotfile symlink"
			rm -f ~/$dotfile
			ln -s ~/dotfiles/$dotfile ~/$dotfile
		fi
	done
fi

defaults write .GlobalPreferences com.apple.mouse.scaling -1

if [[ ! -d ~/.sdkman ]]; then
	if [[ "$CI_MODE" == true ]]; then
		echo "# Skipping SDKMAN in CI mode (requires Bash 4+)"
	else
		run_remote_script https://get.sdkman.io bash
	fi
fi

echo "# Setup complete!"
if [[ -n "$LOG_FILE" ]]; then
	echo "=== Install finished at $(date) ==="
	echo "Full log saved to: $LOG_FILE"
fi
if [[ "$CI_MODE" == true ]]; then
	printf '%s\n' "$CI_RUN_ID" >"$CI_SUCCESS_FILE"
	CI_COMPLETE=true
fi
