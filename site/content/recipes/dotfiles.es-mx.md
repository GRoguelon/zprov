---
title: Dotfiles
description: Clona tus dotfiles, enlázalos en su lugar y escribe los archivos pequeños que cambian de una máquina a otra.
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

- La clonación se ejecuta una sola vez: `creates` la omite cuando
  `~/dotfiles` existe.
- `type: link` hace que `~/.zshrc` sea un enlace simbólico al archivo del
  repositorio, así que editar cualquiera de los dos edita ambos.
- `~/.config/git/ignore` se escribe a partir de contenido en línea. Sus
  directorios padre se crean.
- La acción `file` sin contenido crea `~/.bashrc` vacío si no existe, para
  que el `edit` que sigue siempre tenga un archivo que cambiar. `edit`
  agrega la línea al final solo si todavía no está.

Para escribir un archivo del repositorio en vez de enlazarlo, usa `source:`,
relativo al `zprov.yaml`, y `template: true` para completar las variables.
