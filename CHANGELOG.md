# Changelog

All notable changes to zprov are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the project uses
[Semantic Versioning](https://semver.org/).

A release is published from the section whose heading matches the pushed tag
(`v0.1.0` → `## [0.1.0]`).

## [Unreleased]

## [0.1.0] - 2026-12-03

First release.

### Added

- Commands: `apply`, `plan`, `validate`, `list`, `facts`, `render`, `secrets`.
- `apply` shows the plan and asks once; `-i` asks per step, `-y` does not ask.
- Actions: `install`, `uninstall`, `file`, `edit`, `delete`, `run`, `service`.
- Package managers: Homebrew (formulae and casks), apt, dnf, pacman.
- Services: launchd, systemd and `brew services`.
- Profiles with `extends`, variables, and platform selectors such as
  `linux.apt` or `macos` for per-platform packages and steps.
- Templates with conditions, loops and filters, checked by `validate`.
- Secrets from 1Password, Bitwarden, the macOS Keychain, libsecret or a
  command, fetched only when a step needs them and masked in all output.
- File diffs in the plan, `--only`/`--skip`/`--from`, `--keep-going`,
  `--platform` to preview another platform, `--var` to override variables.
- `facts --json`.
- An example configuration (`examples/zprov.yaml`) and a configuration guide
  for LLMs (`llms.txt`).
