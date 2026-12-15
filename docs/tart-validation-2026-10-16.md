# Tart installer repair and macOS 27 validation — 2026-10-16

## Current outcome

- **PASS:** clean automatic macOS **27.0.1 (26A434)** VM restore, account provisioning, SSH, version/capacity validation, and shutdown.
- **PASS:** **73 host-safe mocked regression tests** on Apple Bash 3.2.57: installer **19**, setup **21**, runner **33**.
- **PASS:** shell syntax, ShellCheck warnings gate, Ansible playbook syntax and `git diff --check`.
- **IN PROGRESS as of 13:17 WEST:** real credential-free CI with the full active formula/cask profile. Bootstrap completed; Ansible gathered facts, configured all **11 taps**, and started formula installation.
- **NOT YET CLAIMED:** successful complete formula/cask installation, dotfiles/terminal/macOS roles, post-install tools, or final installer completion marker. Check the live result before interpreting this record as a full install pass.

## What was broken and repaired

1. **No-PAT CI aborted:** strict Bash expanded an unset token before the skip logic. Optional inputs now have safe defaults; no-PAT CI uses public HTTPS dotfiles and skips SSH-key/GitHub-account preparation.
2. **False green on Bash 3.2:** an EXIT trap could turn an unset-variable failure into status zero. Explicit completion tracking prevents incomplete CI passing; the runner also requires an exact per-run completion marker and successful cleanup/shutdown.
3. **Privilege setup was incomplete:** CLT needed administrative authorization before Homebrew bootstrap, and existing-Homebrew retries still needed cask privileges. CI now prepares temporary privilege support for the entire installer lifecycle.
4. **Non-TTY sudo timestamps did not transfer:** live macOS 27 rejected a separate sudo invocation after `sudo -v`. Authentication now occurs on the same invocation that creates/permissions the temporary policy; the password stays on stdin.
5. **Temporary resources leaked/collided:** cleanup is composed; password files use `mktemp` and mode 0600; temporary sudoers policy names are per-run.
6. **Repeated password SSH/SCP was unreliable:** the live test reproduced occasional authentication rejection. The runner now bootstraps a disposable per-run Ed25519 public key and verifies key-only transport before other operations. It deletes the private key on success/failure. The original password-authentication root cause remains OPEN; it was not proven to be macOS 27 or sshpass.
7. **macOS version selection was misleading:** setup defaulted to Tahoe and its IPSW path ignored the requested version by using `latest`. The default now pins Apple's 27.0.1 restore and verifies the actual guest major; the runner can additionally assert the exact build.
8. **Fresh restore briefly retained auxiliary storage:** immediate first boot returned `Failed to lock auxiliary storage.`. Setup now retries only this exact acquisition failure, at most twice. The clean live retest exercised one retry and completed successfully; unrelated failures are not retried.
9. **VM ownership was unsafe:** exact local names, authoritative stopped state, per-VM locks and launcher-liveness checks prevent normal contention/failed acquisitions from stopping a VM this invocation did not launch. Broad `pkill` patterns were removed.
10. **Package selections had retired entries:** a live catalog audit found eight disabled selections and two unresolved names. The user explicitly approved direct supported replacements and commenting out unavailable legacy apps, with no paid/beta substitutions or Gatekeeper bypass.

## Approved package changes

- Replace `tldr` with official replacement `tlrc`.
- Install TFLint from official `terraform-linters/tap` as a cask-packaged CLI.
- Comment out unavailable OpenSCAD stable, Alacritty, Disk Inventory X, Smooze, qlcolorcode, qlstephen, quicklook-json and quicklook-csv; keep reasons beside each entry.
- Keep existing Ghostty/WezTerm; do not silently select OpenSCAD snapshot, Smooze Pro or unrelated substitute products.
- Separate required cask-packaged CLIs (TFLint, Copilot CLI, Codex, Azure CLI) from optional GUI casks. Move graphical/font casks out of the formula list.
- Leave merely deprecated, not currently disabled, versions unchanged. In particular PostgreSQL 14 is not silently upgraded.

## Live environment and evidence

- Host: macOS 27.0.1 / 26A434, Apple Silicon.
- Selected test executable: official **Tart 2.41.1 app**, downloaded separately and verified against GitHub SHA256 plus Apple code signature. System Tart **2.31.0 remains unchanged**.
- Archive SHA256: `e680a734febccfce7d4e910c1f7f13fc3b00f19a181c945e2d746de3214c32c2`.
- New VM: `macos27-validation-20261016`, 150 GB nominal disk, **109 GiB available** after clean provisioning. Test run uses four CPUs / 8192 MB RAM.
- Apple's pinned IPSW: `UniversalMac_27.0.1_26A434_Restore.ipsw`, 26,637,307,067 bytes; SHA256 `2f016638293c3e641b8b25391a76fbc16563b3711915a5551cf8aa0f5598a5c1`.
- The prior existing `macos-test` VM was preserved. The separate Tahoe validation VM was also preserved.
- No PAT supplied, no host SSH-agent forwarding, no GitHub account changes, no Docker prerequisite.
- Fresh no-PAT full run reached real Ansible execution; this directly validates that the original unset-token failure was removed.

Persistent local evidence root:

```text
~/.local/state/mac-devops-setup/tart-validation-20261016-1154/
```

Important files:

- `macos27-setup.log` / `.exit`: clean automatic setup, exit **0**.
- `macos27-setup-attempt1.log` / `.exit`: first observed storage-lock failure, correctly exit **1**.
- `full-run-launch.log`: current runner lifecycle and preflight.
- `full-run/console.log`: live installer output.
- `full-run.exit`, `full-run/exit-status`, `full-run/PASS`: terminal outcome; absent while running. A PASS file is valid only with final zero status.
- `full-run-attempt1/`: real sudo bootstrap failure, correctly reported nonzero.
- `full-run-attempt2/`: real password-SCP failure, correctly reported 255.
- `PLATFORM-RESEARCH.md`, `PACKAGE-AUDIT.md`: upstream/catalog evidence and exact sources.
- `final-local-checks.txt`, `final-test-*.log`: local regression/static-check evidence.
- `HANDOFF.md`: exact continuation instructions and open items.

## Why retain Tart?

**Recommendation: retain Tart; medium-high confidence for this local installer-test workflow.** It already provides headless lifecycle control, disposable APFS clones, OCI artifact distribution, and current macOS 27 first-boot provisioning. Replacing the hypervisor does not repair shell/privilege/selection bugs. No head-to-head performance benchmark was performed.

- UTM supports CLI/AppleScript automation; it is not GUI-only, but changes this workflow substantially.
- Parallels is a viable commercial automation stack, especially when already standardized/licensed.
- Anka is worth reconsidering for a supported multi-Mac fleet/controller requirement; its local developer offering also exists.
- Docker cannot replace a macOS guest for macOS settings/cask tests. No Docker daemon is required for Tart or GHCR artifacts.
- Current Tart licensing is FSL-1.1-ALv2, permitting internal use; review separately before embedding/reselling competing services.

Sources: [Tart 2.33 provisioning release](https://github.com/openai/tart/releases/tag/2.33.0), [Apple guest provisioning](https://developer.apple.com/documentation/virtualization/vzmacguestprovisioningoptions), [Tart](https://github.com/openai/tart), [Cirrus images](https://github.com/cirruslabs/macos-image-templates), [Tart FAQ](https://tart.run/faq/), [license](https://github.com/openai/tart/blob/main/LICENSE).

## Remaining acceptance boundaries

1. Wait for and inspect the real full-run outcome; do not equate bootstrap or mocked success with a full pass.
2. If a real package/Ansible role fails, retain logs, diagnose, and retest transparently. Do not silently exclude more packages or weaken required assertions.
3. Validate final marker, installer exit, log collection, private-key cleanup and VM shutdown together.
4. Installing Docker/Podman/OrbStack does not certify their VM engines inside a macOS guest: current Tart nested-virtualization support is for supported Linux guests, not macOS guests.
5. Existing optional plugin tasks may ignore errors and SDKMAN is explicitly skipped in CI; a full required-install pass does not certify these optional integrations or account logins.
6. First-boot and manual diagnostic subcommands retain password SSH; the earlier password-authentication root cause is unresolved even though sustained installer transport now uses verified keys.
