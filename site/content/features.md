---
title: Features
description: What zprov does, and what it deliberately leaves out.
---

## Checks before it changes

zprov runs the actions of your file in order. For each one it first
**checks** the machine: is the package installed, does the file have the
right content and mode, is the service running? Only actions that are out
of sync are changed, so applying the same file twice changes nothing the
second time. That makes it safe to run on every new sandbox, every boot, or
from a cron job.

A `run` action is guarded by `creates`, `skip_if` or `run_if`, so even a
shell command knows when it has nothing to do.

## A plan you can read

`zprov plan` runs every check and shows the result, with a diff for every
file it would write or edit. It never changes anything and never prompts.
`zprov apply` shows the same plan and asks once before applying, or asks
for each step with `-i`.

```
    3 ~ gitconfig  file      ~/.gitconfig  — update content +1 -1
        @@ -1,3 +1,3 @@
         [user]
           name = Ada Lovelace
        -  email = ada@old.example
        +  email = ada@example.com
```

`plan` exits with code 2 when something would change, so it doubles as a
drift check in scripts.

## Six actions cover a machine

| Action | Ensures |
|---|---|
| `install` / `uninstall` | Packages are present or absent. |
| `file` | A file has this content, mode and owner; or is a link or a directory. |
| `edit` | Lines exist or are absent, lines are replaced, or a managed block is present. |
| `delete` | A file or directory is gone. |
| `run` | A command has run, guarded by `creates`, `skip_if` or `run_if`. |
| `service` | A service is running or stopped, and enabled or not. |

## One file, every platform

zprov runs on **macOS**, **Linux** (any distribution) and **WSL**.
**Windows** support is experimental.

Package and service names can differ per platform, in the same action. The
most specific selector wins: `linux.ubuntu` before `linux.apt` before
`linux` before `default`.

```yaml
- install:
    macos.brew: podman
    linux.apt: docker.io
    linux.dnf: [docker, docker-compose]
    default: docker
```

- **Packages:** Homebrew (formulae and casks), apt, dnf, pacman, winget
  and Chocolatey.
- **Services:** systemd, launchd, `brew services` and Windows services.
- **WSL** is Linux to zprov, with `facts.wsl` set and its own `wsl`
  selectors.
- **Windows** support is experimental: winget, Chocolatey, PowerShell
  and Windows services work, with the limits listed below.
- `zprov plan --platform linux.apt` previews the plan for another platform
  from your own machine.

## Profiles, variables and templates

Each YAML document is a profile. A profile can `extend` others: their
actions run first, and variables and secrets merge. `zprov apply -p work`
sets up the work laptop on top of the default profile.

String fields are templates in a small Jinja subset, with `vars`, `facts`
(`zprov facts` lists them), `env` and `secrets`. `when:` skips an action
based on an expression, and `zprov validate` reports unknown names with
suggestions.

## Secrets from your password manager

Secrets come from 1Password, Bitwarden, the macOS Keychain, libsecret or
any command. They are fetched only when a step actually uses one, so the
first run on a new machine can install the password manager in an earlier
step. Values are masked as `••••••` in all output, diffs included.

## Built for humans and agents

- `zprov validate` checks syntax, schema, profiles, templates and secret
  references without touching the machine or a password manager. Unknown
  keys are errors, with a "did you mean" suggestion.
- [`llms.txt`](../llms.txt) describes every field with its rules and
  pitfalls, so an LLM can write a valid configuration. See
  [Use with LLMs](../docs/llms/).
- A [Docker Sandboxes kit](../recipes/ai-sandbox/) provisions AI sandboxes
  before the agent starts.
- Shell completion for bash, zsh and fish completes profiles, action ids
  and variable names from your file.

## One static binary

zprov is written in [Zig](https://ziglang.org) and ships as one binary,
with no runtime, no agent and no server. The Linux binaries are statically
linked and run on any distribution.

## What it doesn't do

- No package upgrades or version pinning, no `include:`, no tags, no
  change handlers (restart a service when a file changes).
- `edit` matches globs, not regular expressions.
- Removing an action from the file doesn't undo it: use `uninstall` or
  `delete`.
- On Windows, which is experimental: no file modes or owners, no per-user
  services.
