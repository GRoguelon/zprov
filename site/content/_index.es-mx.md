---
title: zprov
description: Aprovisiona una máquina macOS, Linux o WSL desde un solo archivo YAML. zprov revisa cada paso primero, muestra un plan con los diffs de los archivos y cambia solo lo que no está sincronizado, para que cada sandbox de IA, contenedor de desarrollo o laptop nueva quede lista.

# The home page's text, rendered by layouts/home.html. Text fields are
# Markdown. Links to pages are relative (docs/install/); links to files
# that exist in one language only start with / (/llms.txt).
hero:
  title: Cada máquina nueva, lista con un solo comando.
  lead: >-
    zprov aprovisiona una máquina macOS, Linux o WSL desde un solo archivo
    YAML. Revisa cada paso primero, te muestra un plan con los diffs de los
    archivos y cambia solo lo que no está sincronizado, así que puedes
    ejecutarlo en cada nueva sandbox de IA, contenedor de desarrollo,
    runner de CI o laptop.
  note: >-
    macOS, cualquier distribución de Linux y WSL; Windows es
    [experimental](docs/install/#supported-platforms). Verifica la descarga
    con `SHA256SUMS` y se instala en `~/.local/bin`.
    [Otras formas de instalarlo](docs/install/).
  start: Empieza
  recipes: Ver las recetas

problem:
  title: Todo el tiempo se crean entornos nuevos. Todos empiezan vacíos.
  text: |-
    Un agente de IA trabaja en una sandbox creada para una sola tarea y
    desechada al terminar. Lo mismo pasa con un contenedor de desarrollo,
    un runner de CI o una VM en la nube. Antes de que alguien pueda hacer
    trabajo real ahí, necesita las mismas herramientas, dotfiles, servicios
    y credenciales que el anterior.

    La respuesta habitual es un script de configuración. Crece, falla la
    segunda vez que se ejecuta y nadie puede saber qué va a hacer antes de
    que lo haga. Las herramientas de gestión de configuración resuelven
    eso, pero están hechas para flotas: un intérprete, módulos y un
    inventario, para configurar una sola máquina.
  intro: "Con zprov, la configuración es un solo `zprov.yaml` junto a tu código:"
  points:
    - title: Seguro de ejecutar en cada arranque.
      text: Cada acción revisa la máquina primero; aplicar el mismo archivo dos veces no cambia nada la segunda vez.
    - title: Sin sorpresas.
      text: "`zprov plan` muestra cada cambio, incluidos los diffs de los archivos, y nunca toca la máquina."
    - title: Nada que instalar antes.
      text: Un solo binario estático, sin runtime, sin agente, sin servidor.
    - title: También lo escriben los agentes.
      text: "[`llms.txt`](/llms.txt) describe cada campo, para que un LLM pueda escribir un archivo válido, y `zprov validate` detecta lo que hace mal. Consulta [Uso con LLMs](docs/llms/)."

sandbox:
  title: Hecho para sandboxes de IA
  text: |-
    zprov se publica como un kit de
    [Docker Sandboxes](https://docs.docker.com/ai/sandboxes/). Cuando se
    crea la sandbox, antes de que arranque el agente, el kit ejecuta
    `zprov apply --yes` sobre el `zprov.yaml` (o `zprov.yml`) del espacio
    de trabajo, así que el agente empieza en una máquina aprovisionada.

    Al agente se le avisa que zprov está ahí: después de editar el archivo,
    ejecuta `zprov validate`, `zprov plan` y luego `zprov apply -y` otra vez.

    [Configura una sandbox de IA →](recipes/ai-sandbox/)
  # The comment is translated; the YAML is not.
  config: |-
    # zprov.yaml, en la raíz del espacio de trabajo
    actions:
      - install: [git, jq, ripgrep]

      - run: curl -fsSL https://mise.run | sh
        creates: ~/.local/bin/mise

      - run: ~/.local/bin/mise install
        skip_if: ~/.local/bin/mise ls --missing --quiet

features:
  title: Funciones
  more: "[Todas las funciones →](features/)"
  items:
    - title: Revisa antes de cambiar
      text: Cada acción revisa la máquina primero. Solo cambia lo que no está sincronizado, así que aplicar dos veces es seguro.
    - title: Un plan con diffs
      text: "`zprov plan` muestra cada paso y cada diff de archivo, como OpenTofu, y nunca toca la máquina."
    - title: Un archivo, todas las plataformas
      text: Nombres de paquetes y pasos por plataforma para Homebrew, apt, dnf, pacman, winget y Chocolatey. macOS, Linux y WSL son compatibles; Windows es experimental.
    - title: Perfiles y plantillas
      text: Los perfiles se extienden entre sí; las variables, los facts y una pequeña sintaxis tipo Jinja completan archivos y comandos.
    - title: Secretos de tu gestor de contraseñas
      text: 1Password, Bitwarden, el Llavero de macOS, libsecret o cualquier comando, obtenidos solo cuando se necesitan y ocultos en todas partes.
    - title: Un solo binario estático
      text: Sin runtime, sin agente, sin servidor. Instálalo con un comando y funciona en cualquier distribución de Linux.

quickstart:
  title: Inicio rápido
  intro: "Escribe un `zprov.yaml` y luego:"
  # The comments are translated; the commands are not.
  commands: |-
    zprov validate     # revisa el archivo; no toca nada
    zprov plan         # muestra qué cambiaría; no cambia nada
    zprov apply        # muestra el plan, pregunta y luego lo aplica
  docs: Lee la documentación
---
