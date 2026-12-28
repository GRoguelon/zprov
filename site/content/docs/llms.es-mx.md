---
title: Uso con LLMs
description: llms.txt describe todo el formato de configuración, para que un asistente o agente de IA pueda escribir un zprov.yaml válido por ti.
weight: 70
---

## Qué es llms.txt

[`llms.txt`](/llms.txt) es la referencia completa de `zprov.yaml`, en un
solo archivo de texto plano escrito para modelos de lenguaje. Describe cada
clave de nivel superior, cada acción y sus campos, los selectores de
plataforma, las variables, los secretos y las plantillas, con las reglas que
zprov aplica, el subconjunto de YAML que acepta, una lista de errores
comunes y un ejemplo completo.

zprov rechaza las claves desconocidas y usa un subconjunto estricto de YAML,
así que un modelo que adivina a partir de otras herramientas (Ansible, Salt,
cloud-init) se equivoca. `llms.txt` le da el formato exacto. Es igual de
útil como referencia para las personas.

## Dónde encontrarlo

- En este sitio: <https://groguelon.github.io/zprov/llms.txt>
- En el repositorio: [`llms.txt`](https://github.com/GRoguelon/zprov/blob/main/llms.txt)
- En cada archivo de release, junto al binario `zprov`.

El archivo de este sitio y el del repositorio describen la versión más
reciente. La copia de un archivo de release corresponde a esa release.

## Pídele a un asistente que escriba tu configuración

Dale el archivo al asistente, adjuntándolo, pegándolo o dándole la URL si
puede leer la web, y luego describe la máquina que quieres:

```text
Read https://groguelon.github.io/zprov/llms.txt, then write a zprov.yaml
that installs git, jq and ripgrep, writes my ~/.gitconfig with my name and
email as variables, and installs mise unless it's already there. It must
work on macOS with Homebrew and on Ubuntu.
```

Luego revisa lo que escribió antes de ejecutarlo:

```sh
zprov validate     # detecta claves desconocidas y valores no válidos, con sugerencias
zprov plan         # muestra qué cambiaría, sin cambiar nada
zprov apply        # solo cuando el plan se vea bien
```

`validate` reporta los errores con la línea y la columna, y una sugerencia
"did you mean" para las claves mal escritas. Pégaselos al asistente, con
`llms.txt` a la mano, para que los corrija.

## Deja que un agente lo mantenga

Un agente de programación que trabaja en tu repositorio puede mantener
`zprov.yaml` al día a medida que cambian las herramientas del proyecto.
Indícale `llms.txt` en las instrucciones de tu agente (`AGENTS.md`,
`CLAUDE.md` o similar) y pídele que ejecute `zprov validate` y `zprov plan`
después de cada cambio:

```markdown
## Machine setup
The environment is described in zprov.yaml (reference:
https://groguelon.github.io/zprov/llms.txt). After changing it, run
`zprov validate`, then `zprov plan`, then `zprov apply -y`.
```

En una Docker Sandbox, el kit de zprov ya le indica esto al agente.
Consulta [Aprovisiona una sandbox de IA](../../recipes/ai-sandbox/).

## Buenos hábitos

- Nunca apliques un archivo que escribió un asistente sin ejecutar
  `zprov plan` primero.
- Mantén los valores de los secretos fuera de la conversación. `zprov.yaml`
  hace referencia a ellos en tu gestor de contraseñas (`1password: op://…`),
  así que el asistente nunca necesita el valor.
- Usa `zprov plan --secrets skip` para planear sin iniciar sesión en un
  gestor de contraseñas, y `--platform linux.apt` para revisar otra
  plataforma.
