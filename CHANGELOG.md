# Changelog

All notable changes to zprov are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the project uses
[Semantic Versioning](https://semver.org/).

A release is published from the section whose heading matches the pushed tag
(`v0.1.0` → `## [0.1.0]`).

## [Unreleased]

## [0.5.0] - 2026-12-28

### Added

- Shell completion for fish: `zprov completion fish`. Like bash and zsh, it
  completes commands and options, and profiles, action ids and variable
  names from the configuration.
- The configuration is also looked for in `./.zprov.yaml` (or
  `./.zprov.yml`), between `./zprov.yaml` and `~/.zprov.yaml`.

## [0.4.2] - 2026-12-25

### Added

- Releases include `.deb` packages for Linux x86_64 and arm64, with stable
  names (`zprov_amd64.deb`, `zprov_arm64.deb`) for one-line installs.
- Releases include `install.sh`, which installs the latest binary to
  `~/.local/bin` after checking it against `SHA256SUMS`:
  `curl -fsSL https://github.com/GRoguelon/zprov/releases/latest/download/install.sh | sh`.

## [0.4.1] - 2026-12-10

### Fixed

- `apply` no longer waits for a sudo password when sudo needs none. It used
  `sudo -v`, which prompts unless every sudoers entry for the user is
  `NOPASSWD`; it now checks `sudo -n true` first.

## [0.4.0] - 2026-12-04

### Added

- The configuration is also looked for in `~/.zprov.yaml`, between
  `./zprov.yaml` and `~/.config/zprov/zprov.yaml`, and every default
  location also accepts the `.yml` extension.
- WSL is supported, as Linux with `facts.wsl` set. A `service` action in a
  WSL distro without systemd explains how to enable it.
- `shell:` on `run` picks the shell for the command, `skip_if` and
  `run_if`: `sh`, `bash`, `pwsh`, `powershell` or `cmd`. The new
  `facts.shell` is the default: `sh`, or PowerShell on Windows.
- `install` and `uninstall` work with winget (by package id) and
  Chocolatey on Windows.
- `service` manages Windows services (`sc.exe`, selector `windows.scm`).
  Windows has no sudo: a step that needs administrator rights fails with
  a hint to run zprov from an elevated terminal.
- Windows releases (x86_64 and arm64, as `.zip`), tested in CI. On
  Windows, `mode` is ignored, `owner` and `group` are an error, `~/x`
  paths keep their `/`, colors and the live status line work in the
  console, and Ctrl-C behaves as on Unix.

## [0.3.0] - 2026-12-03

### Added

- `vars` values are templates: a variable can be computed from facts, the
  environment, secrets or other variables. It is computed when first used,
  so a secret is only fetched when a step needs it. A value that is a
  single `{{ … }}` keeps its type, so `work: "{{ facts.hostname == 'x' }}"`
  is a boolean for `when:`. `validate` checks these templates and reports
  a variable that uses itself. `--var` values stay literal.
- Shell completion for bash and zsh: `zprov completion bash|zsh`. It
  completes commands and options, and profiles, action ids and variable
  names from the configuration.

### Changed

- A `vars` value containing `{{`, `{%` or `{#` is now read as a template.

### Fixed

- The live status line counts wide characters (CJK, emoji) as two columns
  and combining marks as none, so it no longer wraps.
- Resizing the terminal while a step runs redraws the status line at the
  new width instead of leaving pieces of the old one.

## [0.2.0] - 2026-12-03

### Added

- Colored output: status marks, diffs, the plan summary, prompts and
  configuration errors. `--color auto|always|never`; `auto` colors only a
  terminal and honours `NO_COLOR` and `TERM=dumb`.
- A live status line while `apply` runs a step on a terminal: a spinner,
  and the last line the step's command printed (masked like the rest).
  Prompts from other programs, such as sudo's within `brew install`, stay
  visible. Piped output is unchanged.
- Ctrl-C during `apply` lets the running step finish or fail, then stops
  before the next one and exits with 130; a second Ctrl-C stops at once.
  A file being written is never left half-written.

## [0.1.1] - 2026-12-03

### Fixed

- A failing package manager (for example Homebrew unable to write its
  cache) made every package look not installed, so `apply` would try to
  reinstall them all. zprov now lists the installed packages once per
  package manager and reports the step as failed when that listing fails.
- Package checks run one command per package manager instead of one per
  package, which makes plans with long package lists much faster.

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
