---
title: Dotfiles
description: Clonez vos dotfiles, liez-les à leur place et écrivez les petits fichiers qui diffèrent d'une machine à l'autre.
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

- Le clonage ne s'exécute qu'une fois : `creates` l'ignore quand
  `~/dotfiles` existe.
- `type: link` fait de `~/.zshrc` un lien symbolique vers le fichier du
  dépôt : modifier l'un modifie donc l'autre.
- `~/.config/git/ignore` est écrit à partir d'un contenu en ligne. Ses
  répertoires parents sont créés.
- L'action `file` sans contenu crée `~/.bashrc` vide s'il n'existe pas :
  l'`edit` qui suit a donc toujours un fichier à modifier. `edit` n'ajoute
  la ligne que si elle n'est pas encore présente.

Pour écrire un fichier à partir du dépôt au lieu de le lier, utilisez
`source:`, relatif au `zprov.yaml`, et `template: true` pour compléter les
variables.
