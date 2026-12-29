---
title: Secretos e inicios de sesión
linkTitle: Secretos
description: Inicia sesión en GitHub y npm con tokens de 1Password y Bitwarden, sin escribir ningún secreto en el archivo.
weight: 50
---

```yaml
secrets:
  github_token:
    1password: op://Personal/GitHub/token
  npm_token:
    bitwarden: { item: npm, field: password }

actions:
  - install:
      macos.cask: 1password-cli
      default: ~

  - install: gh

  - run: gh auth login --with-token
    stdin: "{{ secrets.github_token }}"
    skip_if: gh auth status

  - file: ~/.npmrc
    template: true
    mode: "0600"
    content: |
      //registry.npmjs.org/:_authToken={{ secrets.npm_token }}
```

- Los secretos se obtienen solo cuando un paso usa uno. La primera ejecución
  en una Mac nueva puede instalar la CLI de 1Password en un paso anterior.
- El token llega a `gh` por su entrada estándar, nunca por la línea de
  comandos, y `skip_if` omite el inicio de sesión cuando `gh` ya tiene la
  sesión iniciada.
- `~/.npmrc` se escribe con el modo `0600`. Su diff en el plan muestra
  `••••••` en lugar del token.

Antes del primer apply, revisa que se pueda obtener cada secreto, y planea
sin obtener ninguno:

```sh
zprov secrets
zprov plan --secrets skip
```
