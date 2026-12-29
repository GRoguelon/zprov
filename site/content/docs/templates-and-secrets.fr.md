---
title: Modèles et secrets
description: Variables, facts et modèles, et secrets récupérés depuis votre gestionnaire de mots de passe.
weight: 60
---

## Modèles

Les champs de type chaîne (chemins, commandes, `env:`, valeurs de `vars`)
sont des modèles. Le contenu de `file` et les blocs d'`edit` ne sont des
modèles qu'avec `template: true`. La syntaxe est un petit sous-ensemble de
Jinja :

```
{{ vars.email }}  {{ vars.name | default("me") | upper }}
{% if facts.os == "macos" %}…{% elif … %}…{% else %}…{% endif %}
{% for p in vars.plugins %}{{ loop.index }}. {{ p }}{% endfor %}
{# comment #}
```

Les modèles peuvent lire `vars`, `facts` (voir `zprov facts`), `env` et
`secrets`. `zprov validate` signale les noms inconnus avec des
suggestions.

## Variables

Une variable peut être calculée à partir des facts, de l'environnement,
des secrets ou d'autres variables. Une valeur composée d'un seul
`{{ … }}` conserve son type ; elle fonctionne donc dans `when:` :

```yaml
vars:
  email: "{{ facts.user }}@example.com"
  work: "{{ facts.hostname == 'mbp-work' }}"   # a boolean, not a string
```

Mettez les valeurs avec modèle entre guillemets : YAML lit un `{{ ... }}`
sans guillemets comme un mapping. `when:` prend une expression nue, sans
`{{ }}` : `when: vars.work`.

`--var` remplace une variable définie dans le fichier. Ses valeurs sont
prises telles quelles, pas comme des modèles.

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

Les secrets ne sont récupérés que lorsqu'une étape en utilise réellement
un : la première exécution sur une nouvelle machine peut donc installer le
gestionnaire de mots de passe dans une étape précédente. `plan` ne pose
jamais de question ; `apply` se connecte quand une étape en a besoin
(`op signin`, `bw unlock`). Les valeurs sont masquées (`••••••`) dans
toute la sortie, diffs compris.

Transmettez un secret à une commande sur son entrée standard pour qu'il
n'apparaisse pas dans la liste des processus :

```yaml
- run: gh auth login --with-token
  stdin: "{{ secrets.github_token }}"
  skip_if: gh auth status
```

`zprov secrets` récupère tous les secrets et indique lesquels
fonctionnent. `zprov plan --secrets skip` établit le plan sans en
récupérer aucun, avec des marqueurs `<secret:name>`.
