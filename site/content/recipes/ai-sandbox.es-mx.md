---
title: Aprovisiona una sandbox de IA
linkTitle: Sandbox de IA
description: Dale a cada nueva sandbox de agente tus herramientas y tu configuración antes de que arranque el agente.
weight: 10
---

Los agentes de IA funcionan mejor en una sandbox: una máquina de corta
duración creada para una sola tarea y desechada al terminar. Cada sandbox
nueva empieza vacía, así que el agente pasa sus primeros minutos instalando
herramientas, o trabaja sin ellas. Con zprov, la configuración vive en el
repositorio y se ejecuta cuando se crea la sandbox.

## Docker Sandboxes

zprov se publica como un kit de
[Docker Sandboxes](https://docs.docker.com/ai/sandboxes/) que agrega
`zprov` a una sandbox:

```sh
sbx run claude --kit ghcr.io/groguelon/sbx-kit-zprov:latest
```

Cada etiqueta del kit instala su propia versión de zprov; `latest` sigue la
release más reciente. Cuando se crea la sandbox, antes de que arranque el
agente, el kit ejecuta `zprov apply --yes` sobre el `zprov.yaml` (o
`zprov.yml`) de la raíz del espacio de trabajo. El kit también le avisa al
agente que zprov está instalado, y que ejecute `zprov validate`,
`zprov plan` y `zprov apply -y` después de cambiar el archivo.

## La configuración

Pon este `zprov.yaml` en la raíz del repositorio en el que trabaja el agente:

```yaml
vars:
  git_name: Ada Lovelace
  git_email: ada@example.com

actions:
  - id: tools
    install: [git, curl, jq, ripgrep]

  - id: gitconfig
    file: ~/.gitconfig
    template: true
    content: |
      [user]
        name = {{ vars.git_name }}
        email = {{ vars.git_email }}

  - id: mise
    run: curl -fsSL https://mise.run | sh
    creates: ~/.local/bin/mise

  - id: project-tools
    run: ~/.local/bin/mise install
    skip_if: ~/.local/bin/mise ls --missing --quiet
```

- `tools` instala las herramientas de línea de comandos con el gestor de
  paquetes de la sandbox.
- `gitconfig` les da un nombre y un correo a los commits del agente.
- `mise` instala [mise](https://mise.jdx.dev), a menos que ya esté ahí.
- `project-tools` instala las herramientas fijadas en la configuración de
  mise del repositorio, y se omite cuando no falta ninguna.

Como cada acción revisa primero, volver a aplicar el archivo después de que
el agente lo cambia solo hace lo nuevo.

## Otras sandboxes

En cualquier lugar donde puedas ejecutar un comando cuando se crea el
entorno, instala zprov y aplica el archivo. En el `postCreateCommand` de un
contenedor de desarrollo, en un job de CI o en el script de arranque de una
VM en la nube:

```sh
curl -fsSL https://github.com/GRoguelon/zprov/releases/latest/download/install.sh | sh
~/.local/bin/zprov apply -y || [ $? -eq 2 ]
```

Sin una terminal, `apply` necesita `-y`. Sale con 2 cuando aplicó cambios y
con 0 cuando no había nada que hacer; `|| [ $? -eq 2 ]` trata ambos casos
como éxito, para que el paso de configuración no falle en una máquina nueva.

## Deja que el agente lo escriba

Indícale al agente la [referencia completa](/llms.txt): describe cada campo
con sus reglas y trampas comunes, para que un LLM pueda escribir un archivo
válido. Haz que ejecute `zprov validate` y `zprov plan` antes de
`zprov apply`. Consulta [Uso con LLMs](../../docs/llms/) para ver un prompt
e instrucciones para el agente.
