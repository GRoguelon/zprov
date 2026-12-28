---
title: Configuration
description: Profiles, actions and per-platform names.
weight: 50
---

## Profiles

Each YAML document (separated by `---`) is a **profile**. A document
without `profile:` is the `default` profile.

```yaml
profile: work
description: Extra tools for the work laptop
extends: [default]       # their actions run first; vars and secrets merge
vars: { email: ada@work.example }
secrets: {}
actions: []
```

With `-p work`, zprov runs the actions of `work`'s parents first, then
`work`'s own. Without `-p`, it uses the profile named `default`.

## Actions

Every action has one type key, plus optional common fields:

```yaml
- install: git
  id: git                   # name for --only / --skip / --from / render
  name: Install git         # label in the output
  platforms: [macos, linux.apt]   # skipped elsewhere
  when: vars.work and facts.arch == "arm64"
  sudo: auto                # auto | true | false
```

| Action | Ensures |
|---|---|
| `install` / `uninstall` | Packages are present / absent (brew, casks, apt, dnf, pacman, winget, choco). |
| `file` | A file has this content, mode and owner; or is a link or a directory. |
| `edit` | Lines exist or are absent, lines are replaced, or a managed block is present in a file. |
| `delete` | A file or directory is gone. |
| `run` | A command has run, guarded by `creates`, `skip_if` or `run_if`. Strings run with `/bin/sh`, or PowerShell on Windows; `shell:` picks another (`bash`, `pwsh`, `powershell`, `cmd`). |
| `service` | A service is running or stopped, and enabled or not (systemd, launchd, brew, Windows services). |

A `run` without `creates`, `skip_if` or `run_if` runs on every apply, and
the plan shows `?`. Add a check unless that is what you want.

## Per-platform names

```yaml
- install:
    macos.brew: podman
    macos.cask: firefox
    linux.apt: docker.io
    linux.dnf: [docker, docker-compose]
    default: docker          # anywhere else; `~` means nothing
```

The most specific selector wins: `linux.ubuntu` > `linux.apt` > `linux` >
`default`. Package mappings select package managers (`brew`, `cask`,
`apt`, `dnf`, `pacman`, `winget`, `choco`) or distros; service mappings
select service managers (`linux.systemd`, `macos.launchd`, `macos.brew`,
`windows.scm`).

WSL runs the Linux binary and is Linux to zprov, with `facts.wsl` set:
`linux` selectors match it, and `wsl` (or `wsl.apt`, `wsl.ubuntu`, …)
matches only WSL. Services need systemd, which a WSL distro runs only with
`[boot] systemd=true` in `/etc/wsl.conf`.

Windows support is experimental. There, strings run with PowerShell,
packages come from winget or Chocolatey, and services use `sc.exe`; see
[Install](../install/#windows-experimental) for its limits.

## Every field

The [full reference](../../llms.txt) lists every field of every action, with
its rules and the common mistakes. It's written so an LLM can produce a
valid `zprov.yaml`, and it's just as useful for people.
