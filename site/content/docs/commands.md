---
title: Commands
description: Every command and option, and where zprov looks for its configuration.
weight: 40
---

## Commands

| Command | What it does |
|---|---|
| `zprov apply` | Show the plan, ask for confirmation, apply it. |
| `zprov plan` | Show what `apply` would change (same as `apply --dry-run`). |
| `zprov validate` | Check syntax, schema, profiles, templates and secret references. Never touches the machine or a password manager. |
| `zprov list` | List profiles and their ordered actions, and which apply here. |
| `zprov facts` | Print what zprov detected about this machine (`--json` for JSON). |
| `zprov render <id>` | Print the rendered content of one `file` action. |
| `zprov secrets` | Fetch every secret and report which work (masked; `--reveal` shows values). |
| `zprov completion <shell>` | Print the completion script for `bash`, `zsh` or `fish`. |
| `zprov version` | Print the version. |

## Options

| Option | |
|---|---|
| `-f, --file <path>` | Configuration file (`-` reads stdin). |
| `-p, --profile <name>` | Profile to apply; repeatable. Default: `default`. |
| `--var key=value` | Override a variable defined in the file; repeatable. |
| `--color <when>` | `auto` (default: only on a terminal, off with `NO_COLOR` or `TERM=dumb`), `always` or `never`. |
| `--only <id>` / `--skip <id>` | Run only, or skip, these actions; repeatable. |
| `--from <id>` | Start at this action (resume after a failure). |
| `--keep-going` | Continue after a failure instead of stopping. |
| `--no-diff` | Hide file diffs. |
| `--platform <selector>` | Plan as if on another platform, e.g. `linux.apt` (`plan`, `list`, `render`). |
| `--secrets skip` | Don't fetch secrets; use `<secret:name>` placeholders. |
| `--sudo never` | Never use `sudo`; steps that need root fail. |

Action ids are the `id:` you give an action, or `<profile>#<n>` (shown by
`zprov list`).

## Where the configuration is found

1. `-f <path>`
2. `$ZPROV_FILE`
3. `./zprov.yaml`
4. `./.zprov.yaml`
5. `~/.zprov.yaml`
6. `$XDG_CONFIG_HOME/zprov/zprov.yaml` (default `~/.config/zprov/zprov.yaml`)

Each of 3–6 is also tried with the `.yml` extension, right after `.yaml`.

`$ZPROV_PROFILE` selects profiles (comma-separated) when `-p` isn't given.
