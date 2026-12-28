---
title: Developer tools on every platform
linkTitle: Developer tools
description: One list of packages for macOS, Debian, Fedora, Arch and Windows, with the right name on each.
weight: 20
---

Most tools have the same name everywhere. When they don't, give each
platform its own name in the same action; the most specific selector wins.

```yaml
actions:
  - install: [git, curl, jq, ripgrep, fzf]

  - install:
      macos.brew: podman
      linux.apt: podman
      linux.dnf: podman
      linux.pacman: podman
      windows.winget: RedHat.Podman

  - install:
      macos.cask: [ghostty, visual-studio-code]
      default: ~

  - install:
      linux.apt: fd-find
      default: fd
```

- The first action installs the same five packages everywhere.
- Podman has its own name on Windows (a winget id; Windows support is
  experimental), and comes from each
  package manager elsewhere.
- The casks are for macOS only; `default: ~` means nothing elsewhere, so
  Linux skips the action instead of failing.
- `fd` is called `fd-find` on Debian and Ubuntu.

Preview what another platform would get, from your own machine:

```sh
zprov list --platform linux.apt
zprov plan --platform macos
```
