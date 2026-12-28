---
title: Use with LLMs
description: llms.txt describes the whole configuration format, so an AI assistant or agent can write a valid zprov.yaml for you.
weight: 70
---

## What llms.txt is

[`llms.txt`](../../llms.txt) is the complete reference for `zprov.yaml`, in
one plain-text file written for language models. It describes every
top-level key, every action and its fields, platform selectors, variables,
secrets and templates, with the rules zprov enforces, the YAML subset it
accepts, a list of common mistakes and a complete example.

zprov rejects unknown keys and uses a strict subset of YAML, so a model
guessing from other tools (Ansible, Salt, cloud-init) gets it wrong.
`llms.txt` gives it the exact format instead. It's just as useful as a
reference for people.

## Where to find it

- On this site: <https://groguelon.github.io/zprov/llms.txt>
- In the repository: [`llms.txt`](https://github.com/GRoguelon/zprov/blob/main/llms.txt)
- In every release archive, next to the `zprov` binary.

The file on this site and in the repository describes the latest version.
The copy in a release archive matches that release.

## Ask an assistant to write your configuration

Give the assistant the file, by attaching it, pasting it, or giving the URL
to an assistant that can read the web, then describe the machine you want:

```text
Read https://groguelon.github.io/zprov/llms.txt, then write a zprov.yaml
that installs git, jq and ripgrep, writes my ~/.gitconfig with my name and
email as variables, and installs mise unless it's already there. It must
work on macOS with Homebrew and on Ubuntu.
```

Then check what it wrote before running it:

```sh
zprov validate     # catches unknown keys and invalid values, with suggestions
zprov plan         # shows what would change, without changing anything
zprov apply        # only once the plan looks right
```

`validate` reports errors with the line and column, and a "did you mean"
suggestion for misspelled keys. Paste them back to the assistant, with
`llms.txt` at hand, to have it fix them.

## Let an agent maintain it

A coding agent working in your repository can keep `zprov.yaml` up to date
as the project's tools change. Point it at `llms.txt` in your agent
instructions (`AGENTS.md`, `CLAUDE.md` or similar), and ask it to run
`zprov validate` and `zprov plan` after every change:

```markdown
## Machine setup
The environment is described in zprov.yaml (reference:
https://groguelon.github.io/zprov/llms.txt). After changing it, run
`zprov validate`, then `zprov plan`, then `zprov apply -y`.
```

In a Docker Sandbox, the zprov kit already tells the agent this. See
[Provision an AI sandbox](../../recipes/ai-sandbox/).

## Good habits

- Never apply a file an assistant wrote without running `zprov plan`
  first.
- Keep secret values out of the conversation. `zprov.yaml` refers to them
  in your password manager (`1password: op://…`), so the assistant never
  needs the value.
- Use `zprov plan --secrets skip` to plan without signing in to a password
  manager, and `--platform linux.apt` to check another platform.
