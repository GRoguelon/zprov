---
title: Funciones
description: Lo que hace zprov y lo que deja fuera a propósito.
---

## Revisa antes de cambiar

zprov ejecuta las acciones de tu archivo en orden. Para cada una, primero
**revisa** la máquina: ¿está instalado el paquete?, ¿el archivo tiene el
contenido y el modo correctos?, ¿el servicio está en ejecución? Solo se
cambian las acciones que no están sincronizadas, así que aplicar el mismo
archivo dos veces no cambia nada la segunda vez. Por eso es seguro
ejecutarlo en cada sandbox nueva, en cada arranque o desde un cron job.

Una acción `run` está protegida por `creates`, `skip_if` o `run_if`, así que
incluso un comando de shell sabe cuándo no tiene nada que hacer.

## Un plan que puedes leer

`zprov plan` ejecuta cada revisión y muestra el resultado, con un diff para
cada archivo que escribiría o editaría. Nunca cambia nada y nunca pregunta.
`zprov apply` muestra el mismo plan y pregunta una vez antes de aplicarlo,
o pregunta en cada paso con `-i`.

```
    3 ~ gitconfig  file      ~/.gitconfig  — update content +1 -1
        @@ -1,3 +1,3 @@
         [user]
           name = Ada Lovelace
        -  email = ada@old.example
        +  email = ada@example.com
```

`plan` sale con el código 2 cuando algo cambiaría, así que también sirve
para detectar desviaciones (drift) en scripts.

## Seis acciones cubren una máquina

| Acción | Garantiza |
|---|---|
| `install` / `uninstall` | Los paquetes están presentes o ausentes. |
| `file` | Un archivo tiene este contenido, modo y propietario; o es un enlace o un directorio. |
| `edit` | Hay líneas presentes o ausentes, líneas reemplazadas o un bloque administrado presente. |
| `delete` | Un archivo o directorio ya no existe. |
| `run` | Un comando se ejecutó, protegido por `creates`, `skip_if` o `run_if`. |
| `service` | Un servicio está en ejecución o detenido, y habilitado o no. |

## Un archivo, todas las plataformas

zprov funciona en **macOS**, **Linux** (cualquier distribución) y **WSL**.
La compatibilidad con **Windows** es experimental.

Los nombres de paquetes y servicios pueden variar según la plataforma, en la
misma acción. Gana el selector más específico: `linux.ubuntu` antes que
`linux.apt`, antes que `linux`, antes que `default`.

```yaml
- install:
    macos.brew: podman
    linux.apt: docker.io
    linux.dnf: [docker, docker-compose]
    default: docker
```

- **Paquetes:** Homebrew (fórmulas y casks), apt, dnf, pacman, winget
  y Chocolatey.
- **Servicios:** systemd, launchd, `brew services` y servicios de Windows.
- **WSL** es Linux para zprov, con `facts.wsl` definido y sus propios
  selectores `wsl`.
- La compatibilidad con **Windows** es experimental: winget, Chocolatey,
  PowerShell y los servicios de Windows funcionan, con los límites que se
  indican abajo.
- `zprov plan --platform linux.apt` muestra el plan para otra plataforma
  desde tu propia máquina.

## Perfiles, variables y plantillas

Cada documento YAML es un perfil. Un perfil puede extender (`extend`) otros:
sus acciones se ejecutan primero, y las variables y los secretos se
combinan. `zprov apply -p work` configura la laptop del trabajo encima del
perfil predeterminado.

Los campos de texto son plantillas en un pequeño subconjunto de Jinja, con
`vars`, `facts` (`zprov facts` los lista), `env` y `secrets`. `when:` omite
una acción según una expresión, y `zprov validate` reporta los nombres
desconocidos con sugerencias.

## Secretos de tu gestor de contraseñas

Los secretos vienen de 1Password, Bitwarden, el Llavero de macOS, libsecret
o cualquier comando. Se obtienen solo cuando un paso realmente usa uno, así
que la primera ejecución en una máquina nueva puede instalar el gestor de
contraseñas en un paso anterior. Los valores se ocultan como `••••••` en
toda la salida, incluidos los diffs.

## Hecho para personas y agentes

- `zprov validate` revisa la sintaxis, el esquema, los perfiles, las
  plantillas y las referencias a secretos sin tocar la máquina ni un gestor
  de contraseñas. Las claves desconocidas son errores, con una sugerencia
  "did you mean".
- [`llms.txt`](/llms.txt) describe cada campo con sus reglas y trampas
  comunes, para que un LLM pueda escribir una configuración válida.
  Consulta [Uso con LLMs](../docs/llms/).
- Un [kit de Docker Sandboxes](../recipes/ai-sandbox/) aprovisiona sandboxes
  de IA antes de que arranque el agente.
- El autocompletado de shell para bash, zsh y fish completa perfiles, ids de
  acciones y nombres de variables a partir de tu archivo.

## Un solo binario estático

zprov está escrito en [Zig](https://ziglang.org) y se distribuye como un solo
binario, sin runtime, sin agente y sin servidor. Los binarios de Linux están
enlazados estáticamente y funcionan en cualquier distribución.

## Lo que no hace

- No actualiza paquetes ni fija versiones, no tiene `include:`, ni etiquetas,
  ni handlers de cambios (reiniciar un servicio cuando cambia un archivo).
- `edit` compara con globs, no con expresiones regulares.
- Quitar una acción del archivo no la deshace: usa `uninstall` o
  `delete`.
- En Windows, que es experimental: no hay modos de archivo ni propietarios,
  ni servicios por usuario.
