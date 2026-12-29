---
title: Profils personnel et professionnel
linkTitle: Profils
description: Un seul fichier pour toutes vos machines, avec des outils et des réglages supplémentaires sur l'ordinateur portable du travail.
weight: 40
---

Chaque document YAML est un profil. Le profil `work` étend `default` :
les actions de son parent s'exécutent en premier, et ses variables
remplacent celles du parent.

```yaml
vars:
  email: ada@example.com
  work: "{{ facts.hostname == 'mbp-work' }}"

actions:
  - install: [git, curl, jq]

  - id: gitconfig
    file: ~/.gitconfig
    template: true
    content: |
      [user]
        email = {{ vars.email }}
      {% if facts.os == "macos" %}
      [credential]
        helper = osxkeychain
      {% endif %}

  - install:
      macos.cask: slack
      default: ~
    when: vars.work

---
profile: work
description: Extra tools for the work laptop
extends: [default]
vars:
  email: ada@work.example

actions:
  - install: [awscli, kubectl]
```

```sh
zprov apply              # le profil par défaut
zprov apply -p work      # default, puis work, avec l'e-mail professionnel
```

- `work` est calculé à partir du nom d'hôte. Comme il s'agit d'un seul
  `{{ … }}`, il conserve son type, un booléen : `when: vars.work` peut
  donc l'utiliser.
- Le `{% if %}` du modèle ajoute l'assistant d'identification du trousseau
  sous macOS uniquement. Une ligne qui ne contient qu'une balise est
  retirée du résultat.
- `zprov render gitconfig` affiche le fichier que le modèle écrirait.

Définissez `ZPROV_PROFILE=work` sur l'ordinateur portable du travail pour
que `-p work` y soit le profil par défaut.
