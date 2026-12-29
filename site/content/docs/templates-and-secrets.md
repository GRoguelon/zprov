---
title: Templates and secrets
description: Variables, facts and templates, and secrets fetched from your password manager.
weight: 60
---

## Templates

String fields (paths, commands, `env:`, `vars` values) are templates.
`file` content and `edit` blocks are templates only with `template: true`.
The syntax is a small Jinja subset:

```
{{ vars.email }}  {{ vars.name | default("me") | upper }}
{% if facts.os == "macos" %}…{% elif … %}…{% else %}…{% endif %}
{% for p in vars.plugins %}{{ loop.index }}. {{ p }}{% endfor %}
{# comment #}
```

Templates can read `vars`, `facts` (see `zprov facts`), `env` and
`secrets`. `zprov validate` reports unknown names with suggestions.

## Variables

A variable can be computed from facts, the environment, secrets or other
variables. A value that is a single `{{ … }}` keeps its type, so it works
in `when:`:

```yaml
vars:
  email: "{{ facts.user }}@example.com"
  work: "{{ facts.hostname == 'mbp-work' }}"   # a boolean, not a string
```

Quote templated values: a plain `{{ ... }}` is read by YAML as a mapping.
`when:` takes a bare expression, without `{{ }}`: `when: vars.work`.

`--var` overrides a variable defined in the file. Its values are taken as
they are, not as templates.

## Secrets

```yaml
secrets:
  github_token:
    1password: op://Personal/GitHub/token
  npm_token:
    bitwarden: { item: npm, field: password }
  work_email:
    keychain: { service: zprov, account: work_email }
  db_password:
    secret-tool: { service: db, user: me }
  other:
    command: pass show other
```

Secrets are fetched only when a step actually uses one, so the first run on
a new machine can install the password manager in an earlier step. `plan`
never prompts; `apply` signs in when a step needs it (`op signin`,
`bw unlock`). Values are masked (`••••••`) in all output, diffs included.

Pass a secret to a command on stdin so it stays out of the process list:

```yaml
- run: gh auth login --with-token
  stdin: "{{ secrets.github_token }}"
  skip_if: gh auth status
```

`zprov secrets` fetches every secret and reports which ones work.
`zprov plan --secrets skip` plans without fetching any, with
`<secret:name>` placeholders.
