---
title: Quick start
description: Write a first zprov.yaml, check it, preview it and apply it.
weight: 20
---

## Write a configuration

Create `zprov.yaml`:

```yaml
vars:
  email: ada@example.com

actions:
  - install: [git, curl, jq]

  - file: ~/.gitconfig
    template: true
    content: |
      [user]
        email = {{ vars.email }}

  - run: curl -fsSL https://mise.run | sh
    creates: ~/.local/bin/mise
```

Three actions: install packages with your package manager, write a file
from a template, and run a command unless `~/.local/bin/mise` already
exists.

## Check, preview, apply

```sh
zprov validate     # check the file; touches nothing
zprov plan         # show what would change; changes nothing
zprov apply        # show the plan, ask, then apply it
```

Run `zprov apply` again: every action is now up to date, and nothing
changes.

Without a terminal, in CI or a script, `apply` needs `-y` to apply without
asking.

## Explore a bigger example

[`examples/zprov.yaml`](https://github.com/GRoguelon/zprov/blob/main/examples/zprov.yaml)
has two profiles, every action type and secrets. Explore it safely, without
fetching any secret:

```sh
zprov -f examples/zprov.yaml list
zprov -f examples/zprov.yaml plan --secrets skip
zprov -f examples/zprov.yaml plan --platform linux.apt --secrets skip
```

## Next

- [How it works](../how-it-works/): checks, plans and what the symbols mean.
- [Configuration](../configuration/): profiles, actions and platforms.
- [Recipes](../../recipes/): ready-made configurations.
