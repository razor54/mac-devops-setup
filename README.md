<p align="center"><img src="mac-devops-setup.png" width="200" alt="Mac DevOps setup" /></p>

# 💻 DevOps Mac OS automated setup

This Ansible playbook installs and sets up most of the software and utilities for my DevOps environment.

## 🚥 Installation

First of all clone or download this repository on your mac.

After that, you need to do some things to install prerequisites.
You can simply run the [install.sh](install.sh) script which includes all commands for the installation prerequisites.

_Note: If some Homebrew commands fail, you might need to agree to XCode's license or fix some other Brew issue. Run brew doctor to see if this is the case._

I clone my **dotfiles** repo (`.zshrc`, `.aliases`, `.gitignore_global`, etc.) to enable some options and set up aliases, etc.

Of course, you can use yours by changing the `dotfiles_repo` variable in `default.config.yml` file.

## 🚀 Usage

Create a PAT on github. `GITHUB_ACCESS_TOKEN`: The personal access token associated with the GitHub account being used. The token should have the following scopes:
repo
admin:public_key
user
admin:gpg_ley

Edit `default.config.yml` to customize the list of software to install
and just run the following command at the root of this project and enter your account password when prompted.

```sh
ansible-playbook setup-my-mac.yml -i inventory -K
```

## ✨What does this playbook do?

The complete list of software that the playbook is going to install is in `default.config.yml` , but in summary, here is what the playbook does.

- Install homebrew and cask and install applications, utilities and QuickLook plugins.
  (e.g. Docker, Terraform, Kubectl, slack, 1password, postman,...)
- Clone [dotfile](https://github.com/razor54/dotfiles.git) from the Github repository.
- Install mas (Mac App Store command line interface)
- Configure terminal
  - Install [iTerm2](https://iterm2.com/) and [powerlevel10k](https://github.com/romkatv/powerlevel10k)
  - Install Zsh and configure options with [oh-my-zsh](https://ohmyz.sh/)
- Configure Mac OS
  - Show icons for hard drives, servers, and removable media on the desktop
  - Avoid creating `.DS_Store` files on network volumes
  - Finder: show status bar
  - Save screenshots in PNG format
  - Save screenshots to the Desktop/Screenshots folder

## Testing the Playbook

Use [Tart](https://github.com/openai/tart) on an Apple Silicon Mac. **Docker does not need to be running.** The full unattended path requires a **macOS 27+ host** and Tart **2.33+** with `--provisioning-opts` support. The guest defaults to pinned **macOS 27.0.1 (26A434)**, not an ambiguous `latest` restore.

### Quick Start

```sh
# Install prerequisites separately; scripts never silently change host packages.
brew install openai/tools/tart
# Also install sshpass from your chosen Homebrew tap if not already available.

# Create a NEW VM: ~26.6 GB IPSW download, 150 GB virtual disk.
# First-boot provisioning creates admin/admin and enables SSH automatically.
VM_NAME=macos27-test ./scripts/tart-setup.sh

# Full configured formula + cask profile, credential-free CI.
VM_NAME=macos27-test INSTALL_CASK_APPS=true ./scripts/tart-test.sh run
```

Existing VMs are preserved. Choose a fresh `VM_NAME`; only `RECREATE_VM=true` authorizes deleting/recreating the named VM. `admin/admin` is for isolated, disposable test VMs only.

If you use a standalone Tart release, keep the full `tart.app` bundle and set `TART_BIN=/path/to/tart.app/Contents/MacOS/tart` for **both** commands. The script checks provisioning capability before downloading. An older Tart can remain installed alongside this version.

### CI Guarantees and Results

- CI uses `Install.sh --ci` without interactive prompts. Without a PAT it skips GitHub key upload and clones the public dotfiles over HTTPS; it does not create/register GitHub SSH keys.
- The runner verifies the guest's actual major version and measured free space **before installation**. Cask runs require an 80 GiB free-space reserve; formula-only runs require 30 GiB. These are preflight budgets, not guarantees every future package set fits.
- A pass requires the installer exit status **and** a unique end-of-install completion marker. Bash 3.2 errors, stale/missing markers, and failed shutdown cannot produce a valid pass.
- Local `.test-results/<run-id>/` contains guest identity, installer console, `install.log`, `ansible.log` when available, final `exit-status`, and a `PASS` file only on success. Console output during the long installation is written to `console.log`.
- Host SSH configuration/keys/agents are not forwarded. One password bootstrap installs a per-run public key into the disposable guest; subsequent SSH/SCP uses that key only. The private key is deleted before a pass or during failure cleanup. Only the installer and Ansible inputs are copied, not `.git` or unrelated local files.
- Installation validation does **not** certify launching Docker/Podman/OrbStack engines inside the macOS guest. Tart's current nested-virtualization support is for supported Linux guests, not macOS guests. SDKMAN is explicitly skipped in CI; existing optional plugin tasks can ignore failures.

### Available Commands

```sh
VM_NAME=macos27-test ./scripts/tart-test.sh run          # Headless, formula-only
VM_NAME=macos27-test ./scripts/tart-test.sh run --gui    # Keep GUI open after a pass
VM_NAME=macos27-test ./scripts/tart-test.sh ssh
VM_NAME=macos27-test ./scripts/tart-test.sh logs
VM_NAME=macos27-test ./scripts/tart-test.sh start
VM_NAME=macos27-test ./scripts/tart-test.sh stop
RECREATE_VM=true VM_NAME=macos27-test ./scripts/tart-test.sh reset

# Host-safe regression tests: mocked tools, no VM/download/host installation.
/bin/bash tests/test-install-ci.sh
/bin/bash tests/test-tart-setup.sh
/bin/bash tests/test-tart-runner.sh
```

### Configuration and Other Versions

```sh
# Enforce the exact expected guest build as well as major 27.
EXPECTED_MACOS_BUILD=26A434 VM_NAME=macos27-test INSTALL_CASK_APPS=true ./scripts/tart-test.sh run

# Optional authenticated test. Set GITHUB_ACCESS_TOKEN locally, never paste it in chat.
# A PAT run can register the guest SSH key on your GitHub account.
GITHUB_ACCESS_TOKEN=... VM_NAME=macos27-test ./scripts/tart-test.sh run

# Explicit prebuilt image alternative (fast; space is usually insufficient for all apps).
USE_IPSW=false MACOS_VERSION=golden-gate VM_NAME=macos27-prebuilt ./scripts/tart-setup.sh

# Older prebuilt guest: opt into the older expected major, never silently downgrade.
USE_IPSW=false MACOS_VERSION=tahoe EXPECTED_MACOS_MAJOR=26 VM_NAME=tahoe-test ./scripts/tart-setup.sh
EXPECTED_MACOS_MAJOR=26 VM_NAME=tahoe-test ./scripts/tart-test.sh run
```

Setup accepts `IPSW_URL`, `IMAGE`, `DISK_SIZE`, `VM_NAME`, `VM_USER`, `VM_PASS`, `VM_BOOT_TIMEOUT`, and `TART_BIN`. `MACOS_VERSION` selects the prebuilt image lineage; it does **not** change the IPSW URL. Change `IPSW_URL` and `EXPECTED_MACOS_MAJOR` together for a different restore. Boot and verify every new image; tags alone do not prove its guest version.

### Package Maintenance

The active defaults use `tlrc` instead of retired `tldr` and install TFLint from its official `terraform-linters/tap`. Required cask-packaged CLIs have a separate always-installed list; `INSTALL_CASK_APPS` controls the optional app profile, not those CLIs. Retired/disabled OpenSCAD stable, Alacritty, Disk Inventory X, Smooze and four old QuickLook plugins remain as commented entries with reasons. No Gatekeeper bypass, paid-product substitution or beta channel was enabled.

For exact validation results and remaining gaps, see [the validation record](docs/tart-validation-2026-10-16.md).

### Disk Space and Platform Choice

The default fresh IPSW VM has a **150 GB virtual disk**. Check actual free space after restore; OS/recovery/updates consume part of it. Keep host space for the IPSW cache plus written guest data. Do not assume the entire virtual disk is available to applications.

Prebuilt Cirrus images retain a recovery partition that can strand space added by `tart set --disk-size`. Increasing virtual disk size alone may not expand the system APFS container. Prefer the fresh IPSW path for full-profile tests rather than disabling capacity checks or deleting recovery partitions.

**Tart remains the recommended backend for this local workflow** (medium-high confidence): native headless CLI, APFS copy-on-write clones, OCI image distribution, and automated macOS 27 provisioning fit the existing harness. UTM has CLI/AppleScript automation; Parallels and Anka are viable alternatives, particularly for existing commercial/fleet deployments, but replacing the hypervisor does not fix installer shell bugs. Current Tart uses FSL-1.1-ALv2; internal testing is a permitted category, but review licensing before offering competing hosted services.

Sources: [Tart provisioning release](https://github.com/openai/tart/releases/tag/2.33.0), [Apple provisioning API](https://developer.apple.com/documentation/virtualization/vzmacguestprovisioningoptions), [Cirrus macOS images](https://github.com/cirruslabs/macos-image-templates), [Tart disk/nesting FAQ](https://tart.run/faq/), [Tart license](https://github.com/openai/tart/blob/main/LICENSE).

## Similar projects and inspirations

- https://blog.vandenbrand.org/2016/01/04/how-to-automate-your-mac-os-x-setup-with-ansible/
- http://www.nickhammond.com/automating-development-environment-ansible/
- https://github.com/simplycycling/ansible-mac-dev-setup/blob/master/main.yml
- https://github.com/mas-cli/mas
- https://github.com/geerlingguy/mac-dev-playbook
- https://github.com/osxc
- https://github.com/MWGriffin/ansible-playbooks/blob/master/sourcetree/sourcetree.yaml
- https://github.com/sindresorhus/quick-look-plugins
