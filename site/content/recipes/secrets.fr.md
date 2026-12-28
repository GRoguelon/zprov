---
title: Secrets et connexions
linkTitle: Secrets
description: Connectez-vous à GitHub et à npm avec des jetons issus de 1Password et de Bitwarden, sans écrire aucun secret dans le fichier.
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

- Les secrets ne sont récupérés que lorsqu'une étape en utilise un. La
  première exécution sur un nouveau Mac peut installer la CLI 1Password
  dans une étape précédente.
- Le jeton parvient à `gh` par son entrée standard, jamais sur la ligne de
  commande, et `skip_if` ignore la connexion quand `gh` est déjà connecté.
- `~/.npmrc` est écrit avec le mode `0600`. Son diff dans le plan affiche
  `••••••` à la place du jeton.

Avant la première application, vérifiez que chaque secret peut être
récupéré, et établissez le plan sans en récupérer aucun :

```sh
zprov secrets
zprov plan --secrets skip
```
