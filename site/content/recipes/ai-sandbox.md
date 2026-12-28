---
title: Provision an AI sandbox
linkTitle: AI sandbox
description: Give every new agent sandbox your tools and settings before the agent starts.
weight: 10
---

AI agents work best in a sandbox: a short-lived machine created for one
task and thrown away after it. Every new sandbox starts empty, so the agent
spends its first minutes installing tools, or works without them. With
zprov, the setup lives in the repository and runs when the sandbox is
created.

## Docker Sandboxes

zprov is published as a
[Docker Sandboxes](https://docs.docker.com/ai/sandboxes/) kit that adds
`zprov` to a sandbox:

```sh
sbx run claude --kit ghcr.io/groguelon/sbx-kit-zprov:latest
```

Each kit tag installs its own zprov version; `latest` follows the newest
release. When the sandbox is created, before the agent starts, the kit runs
`zprov apply --yes` on `zprov.yaml` (or `zprov.yml`) at the root of the
workspace. The kit also tells the agent that zprov is installed, and to run
`zprov validate`, `zprov plan` and `zprov apply -y` after changing the
file.

## The configuration

Put this `zprov.yaml` at the root of the repository the agent works on:

```yaml
vars:
  git_name: Ada Lovelace
  git_email: ada@example.com

actions:
  - id: tools
    install: [git, curl, jq, ripgrep]

  - id: gitconfig
    file: ~/.gitconfig
    template: true
    content: |
      [user]
        name = {{ vars.git_name }}
        email = {{ vars.git_email }}

  - id: mise
    run: curl -fsSL https://mise.run | sh
    creates: ~/.local/bin/mise

  - id: project-tools
    run: ~/.local/bin/mise install
    skip_if: ~/.local/bin/mise ls --missing --quiet
```

- `tools` installs the command-line tools with the sandbox's package
  manager.
- `gitconfig` gives the agent's commits a name and an email.
- `mise` installs [mise](https://mise.jdx.dev), unless it's already there.
- `project-tools` installs the tools pinned in the repository's mise
  configuration, and is skipped when none is missing.

Because each action checks first, applying the file again after the agent
changes it only does what is new.

## Other sandboxes

Anywhere you can run a command when the environment is created, install
zprov and apply the file. In a dev container's `postCreateCommand`, a CI
job or a cloud VM's startup script:

```sh
curl -fsSL https://github.com/GRoguelon/zprov/releases/latest/download/install.sh | sh
~/.local/bin/zprov apply -y || [ $? -eq 2 ]
```

Without a terminal, `apply` needs `-y`. It exits with 2 when it applied
changes and 0 when there was nothing to do; `|| [ $? -eq 2 ]` treats both
as success, so the setup step doesn't fail on a fresh machine.

## Let the agent write it

Point the agent at the [full reference](../../llms.txt): it describes every
field with its rules and pitfalls, so an LLM can write a valid file. Have it
run `zprov validate` and `zprov plan` before `zprov apply`. See
[Use with LLMs](../../docs/llms/) for a prompt and agent instructions.
