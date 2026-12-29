---
title: Secrets and logins
linkTitle: Secrets
description: Sign in to GitHub and npm with tokens from 1Password and Bitwarden, without writing a secret in the file.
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

- Secrets are fetched only when a step uses one. The first run on a new
  Mac can install the 1Password CLI in an earlier step.
- The token reaches `gh` on its standard input, never on the command line,
  and `skip_if` skips the login when `gh` is already signed in.
- `~/.npmrc` is written with mode `0600`. Its diff in the plan shows
  `••••••` in place of the token.

Before the first apply, check that every secret can be fetched, and plan
without fetching any:

```sh
zprov secrets
zprov plan --secrets skip
```
