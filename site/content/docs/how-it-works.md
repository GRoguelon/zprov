---
title: How it works
description: Every action is checked first, and only what is out of sync changes.
weight: 30
---

zprov runs the actions of the selected profiles in order. For each one it
first **checks** the machine: is the package installed, does the file have
the right content and mode, is the service running? Only actions that are
out of sync are **changed**.

- `plan` runs every check and shows the result. It never changes anything
  and never prompts.
- `apply` shows the same plan, asks once, then applies. Each action is
  checked again right before it runs, since earlier ones change the
  machine.

## Reading a plan

```
$ zprov apply
zprov · profile default · macos arm64, brew

    1 ~ cli-tools  install   git, curl  — install curl (brew)
    2 ✓ default#2  install   podman (macos.brew)  — up to date
    3 ~ gitconfig  file      ~/.gitconfig  — update content +1 -1
    4 ~ default#4  run       curl -fsSL https://mise.run | sh  — will run
    5 ○ default#5  service   linux.systemd: docker  — skipped: not for this platform

Plan: 3 to change, 0 unknown, 1 up to date, 1 skipped
```

| Symbol | Meaning |
|---|---|
| `✓` | in sync, nothing to do |
| `+` | will be created |
| `~` | will change |
| `?` | cannot tell in advance (a `run` without a check, a secret not yet available) |
| `○` | skipped (other platform, `when:` is false, `--skip`) |
| `✗` | failed |

## Confirmation

| Invocation | Behaviour |
|---|---|
| `zprov apply` | Show the plan, ask once: `Apply N changes? [y/N]` |
| `zprov apply -i` | Show the plan, ask before each changing step: **y**es, **n**o, **a**ll remaining, **d**iff, **q**uit |
| `zprov apply -y` | Show the plan and apply without asking |

Without a terminal (CI, scripts), `apply` needs `-y`.

## Interrupting

Ctrl-C before or between steps stops zprov at once. While a step runs,
zprov lets it finish or fail (the step's command gets the Ctrl-C too), then
stops before the next step; steps already applied stay applied. Press
Ctrl-C again to stop at once.

## Exit codes

| Code | Meaning |
|---|---|
| 0 | Nothing to change |
| 1 | An action failed |
| 2 | `plan`: changes pending · `apply`: changes applied |
| 3 | Usage or configuration error |
| 4 | A secret could not be fetched (`zprov secrets`) |
| 5 | Aborted at the prompt |
| 130 | Interrupted with Ctrl-C |

Because `plan` exits with 2 when something would change, it doubles as a
drift check in scripts.
