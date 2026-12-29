---
title: zprov
description: Provision a macOS, Linux or WSL machine from one YAML file. zprov checks every step first, shows a plan with file diffs, and changes only what is out of sync, so every fresh AI sandbox, dev container or laptop comes up ready.

# The home page's text, rendered by layouts/home.html. Text fields are
# Markdown. Links to pages are relative (docs/install/); links to files
# that exist in one language only start with / (/llms.txt).
hero:
  title: Every fresh machine, ready in one command.
  lead: >-
    zprov provisions a macOS, Linux or WSL machine from a single YAML file.
    It checks every step first, shows you a plan with file diffs, and
    changes only what is out of sync, so you can run it on every new AI
    sandbox, dev container, CI runner or laptop.
  note: >-
    macOS, any Linux distribution and WSL; Windows is
    [experimental](docs/install/#supported-platforms). Checks the download
    against `SHA256SUMS` and installs to `~/.local/bin`.
    [Other ways to install](docs/install/).
  start: Get started
  recipes: Browse recipes

problem:
  title: New environments are created all the time. They all start empty.
  text: |-
    An AI agent works in a sandbox created for one task and thrown away
    after it. So does a dev container, a CI runner, a cloud VM. Before
    anyone can do real work in it, it needs the same tools, dotfiles,
    services and credentials as the last one.

    The usual answer is a setup script. It grows, breaks the second time it
    runs, and nobody can tell what it will do before it does it.
    Configuration management tools solve that, but they are built for
    fleets: an interpreter, modules and an inventory, to set up one
    machine.
  intro: "With zprov, the setup is one `zprov.yaml` kept next to your code:"
  points:
    - title: Safe to run on every start.
      text: Each action checks the machine first; applying the same file twice changes nothing the second time.
    - title: No surprises.
      text: "`zprov plan` shows every change, file diffs included, and never touches the machine."
    - title: Nothing to install first.
      text: One static binary, no runtime, no agent, no server.
    - title: Written by agents too.
      text: "[`llms.txt`](/llms.txt) describes every field, so an LLM can write a valid file, and `zprov validate` catches what it gets wrong. See [Use with LLMs](docs/llms/)."

sandbox:
  title: Made for AI sandboxes
  text: |-
    zprov is published as a
    [Docker Sandboxes](https://docs.docker.com/ai/sandboxes/) kit. When the
    sandbox is created, before the agent starts, the kit runs
    `zprov apply --yes` on the workspace's `zprov.yaml` (or `zprov.yml`),
    so the agent starts in a provisioned machine.

    The agent is told zprov is there: after editing the file, it runs
    `zprov validate`, `zprov plan`, then `zprov apply -y` again.

    [Set up an AI sandbox →](recipes/ai-sandbox/)
  # The comment is translated; the YAML is not.
  config: |-
    # zprov.yaml, at the root of the workspace
    actions:
      - install: [git, jq, ripgrep]

      - run: curl -fsSL https://mise.run | sh
        creates: ~/.local/bin/mise

      - run: ~/.local/bin/mise install
        skip_if: ~/.local/bin/mise ls --missing --quiet

features:
  title: Features
  more: "[All features →](features/)"
  items:
    - title: Checks before it changes
      text: Every action checks the machine first. Only what is out of sync changes, so applying twice is safe.
    - title: A plan with diffs
      text: "`zprov plan` shows each step and every file diff, like OpenTofu, and never touches the machine."
    - title: One file, every platform
      text: Per-platform package names and steps for Homebrew, apt, dnf, pacman, winget and Chocolatey. macOS, Linux and WSL are supported; Windows is experimental.
    - title: Profiles and templates
      text: Profiles extend each other; variables, facts and a small Jinja-like syntax fill in files and commands.
    - title: Secrets from your password manager
      text: 1Password, Bitwarden, the macOS Keychain, libsecret or any command, fetched only when needed and masked everywhere.
    - title: One static binary
      text: No runtime, no agent, no server. Install it with one command and it runs on any Linux distribution.

quickstart:
  title: Quick start
  intro: "Write a `zprov.yaml`, then:"
  # The comments are translated; the commands are not.
  commands: |-
    zprov validate     # check the file; touches nothing
    zprov plan         # show what would change; changes nothing
    zprov apply        # show the plan, ask, then apply it
  docs: Read the docs
---
