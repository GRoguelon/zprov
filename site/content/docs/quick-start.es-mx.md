---
title: Inicio rápido
description: Escribe un primer zprov.yaml, revísalo, previsualízalo y aplícalo.
weight: 20
---

## Escribe una configuración

Crea `zprov.yaml`:

```yaml
vars:
  email: ada@example.com

actions:
  - install: [git, curl, jq]

  - file: ~/.gitconfig
    template: true
    content: |
      [user]
        email = {{ vars.email }}

  - run: curl -fsSL https://mise.run | sh
    creates: ~/.local/bin/mise
```

Tres acciones: instalar paquetes con tu gestor de paquetes, escribir un
archivo a partir de una plantilla y ejecutar un comando, a menos que
`~/.local/bin/mise` ya exista.

## Revisa, previsualiza, aplica

```sh
zprov validate     # revisa el archivo; no toca nada
zprov plan         # muestra qué cambiaría; no cambia nada
zprov apply        # muestra el plan, pregunta y luego lo aplica
```

Ejecuta `zprov apply` otra vez: ahora todas las acciones están al día y
nada cambia.

Sin una terminal, en CI o en un script, `apply` necesita `-y` para aplicar
sin preguntar.

## Explora un ejemplo más grande

[`examples/zprov.yaml`](https://github.com/GRoguelon/zprov/blob/main/examples/zprov.yaml)
tiene dos perfiles, todos los tipos de acción y secretos. Explóralo de forma
segura, sin obtener ningún secreto:

```sh
zprov -f examples/zprov.yaml list
zprov -f examples/zprov.yaml plan --secrets skip
zprov -f examples/zprov.yaml plan --platform linux.apt --secrets skip
```

## Siguientes pasos

- [Cómo funciona](../how-it-works/): revisiones, planes y qué significan los símbolos.
- [Configuración](../configuration/): perfiles, acciones y plataformas.
- [Recetas](../../recipes/): configuraciones listas para usar.
