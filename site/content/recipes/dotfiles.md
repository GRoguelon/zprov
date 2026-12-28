---
title: Dotfiles
description: Clone your dotfiles, link them into place, and write the small files that differ per machine.
weight: 30
---

```yaml
actions:
  - run: git clone https://github.com/you/dotfiles ~/dotfiles
    creates: ~/dotfiles

  - file: ~/.zshrc
    type: link
    target: ~/dotfiles/zshrc

  - file: ~/.config/starship.toml
    type: link
    target: ~/dotfiles/starship.toml

  - file: ~/.config/git/ignore
    content: |
      .DS_Store
      .env
      node_modules/

  - file: ~/.local/bin
    type: directory
    mode: "0755"

  - file: ~/.bashrc

  - edit: ~/.bashrc
    lines:
      - 'export PATH="$HOME/.local/bin:$PATH"'
```

- The clone runs once: `creates` skips it when `~/dotfiles` exists.
- `type: link` makes `~/.zshrc` a symlink to the file in the repository,
  so editing either one edits both.
- `~/.config/git/ignore` is written from inline content. Its parent
  directories are created.
- The `file` action without content creates `~/.bashrc` empty if it is
  missing, so the `edit` after it always has a file to change. `edit`
  appends the line only if it isn't there yet.

To write a file from the repository instead of linking it, use `source:`,
relative to the `zprov.yaml`, and `template: true` to fill in variables.
