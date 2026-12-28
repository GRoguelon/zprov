---
title: Perfiles personal y de trabajo
linkTitle: Perfiles
description: Un solo archivo para todas tus máquinas, con herramientas y ajustes extra en la laptop del trabajo.
weight: 40
---

Cada documento YAML es un perfil. El perfil `work` extiende `default`:
las acciones de su padre se ejecutan primero, y sus variables sobrescriben
las del padre.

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
zprov apply              # el perfil default
zprov apply -p work      # default y luego work, con el correo del trabajo
```

- `work` se calcula a partir del hostname. Como es un solo `{{ … }}`,
  conserva su tipo, un booleano, así que `when: vars.work` puede usarlo.
- El `{% if %}` de la plantilla agrega el helper de credenciales del Llavero
  solo en macOS. Una línea que solo contiene una etiqueta se quita de la
  salida.
- `zprov render gitconfig` imprime el archivo que escribiría la plantilla.

Define `ZPROV_PROFILE=work` en la laptop del trabajo para que `-p work` sea
el valor predeterminado ahí.
