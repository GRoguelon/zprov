---
title: Plantillas y secretos
description: Variables, facts y plantillas, y secretos obtenidos de tu gestor de contraseñas.
weight: 60
---

## Plantillas

Los campos de texto (rutas, comandos, `env:`, valores de `vars`) son
plantillas. El contenido de `file` y los bloques de `edit` son plantillas
solo con `template: true`. La sintaxis es un pequeño subconjunto de Jinja:

```
{{ vars.email }}  {{ vars.name | default("me") | upper }}
{% if facts.os == "macos" %}…{% elif … %}…{% else %}…{% endif %}
{% for p in vars.plugins %}{{ loop.index }}. {{ p }}{% endfor %}
{# comment #}
```

Las plantillas pueden leer `vars`, `facts` (consulta `zprov facts`), `env` y
`secrets`. `zprov validate` reporta los nombres desconocidos con
sugerencias.

## Variables

Una variable se puede calcular a partir de facts, del entorno, de secretos o
de otras variables. Un valor que es un solo `{{ … }}` conserva su tipo, así
que funciona en `when:`:

```yaml
vars:
  email: "{{ facts.user }}@example.com"
  work: "{{ facts.hostname == 'mbp-work' }}"   # a boolean, not a string
```

Pon entre comillas los valores con plantillas: YAML lee un `{{ ... }}` sin
comillas como un mapeo. `when:` recibe una expresión sola, sin `{{ }}`:
`when: vars.work`.

`--var` sobrescribe una variable definida en el archivo. Sus valores se toman
tal cual, no como plantillas.

## Secretos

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

Los secretos se obtienen solo cuando un paso realmente usa uno, así que la
primera ejecución en una máquina nueva puede instalar el gestor de
contraseñas en un paso anterior. `plan` nunca pregunta; `apply` inicia
sesión cuando un paso lo necesita (`op signin`, `bw unlock`). Los valores se
ocultan (`••••••`) en toda la salida, incluidos los diffs.

Pasa un secreto a un comando por stdin para que no aparezca en la lista de
procesos:

```yaml
- run: gh auth login --with-token
  stdin: "{{ secrets.github_token }}"
  skip_if: gh auth status
```

`zprov secrets` obtiene cada secreto y reporta cuáles funcionan.
`zprov plan --secrets skip` planea sin obtener ninguno, con marcadores
`<secret:name>`.
