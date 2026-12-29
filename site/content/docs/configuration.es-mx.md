---
title: Configuración
description: Perfiles, acciones y nombres por plataforma.
weight: 50
---

## Perfiles

Cada documento YAML (separado por `---`) es un **perfil**. Un documento sin
`profile:` es el perfil `default`.

```yaml
profile: work
description: Extra tools for the work laptop
extends: [default]       # their actions run first; vars and secrets merge
vars: { email: ada@work.example }
secrets: {}
actions: []
```

Con `-p work`, zprov ejecuta primero las acciones de los padres de `work` y
luego las de `work`. Sin `-p`, usa el perfil llamado `default`.

## Acciones

Cada acción tiene una clave de tipo, más campos comunes opcionales:

```yaml
- install: git
  id: git                   # name for --only / --skip / --from / render
  name: Install git         # label in the output
  platforms: [macos, linux.apt]   # skipped elsewhere
  when: vars.work and facts.arch == "arm64"
  sudo: auto                # auto | true | false
```

| Acción | Garantiza |
|---|---|
| `install` / `uninstall` | Los paquetes están presentes / ausentes (brew, casks, apt, dnf, pacman, winget, choco). |
| `file` | Un archivo tiene este contenido, modo y propietario; o es un enlace o un directorio. |
| `edit` | Hay líneas presentes o ausentes, líneas reemplazadas o un bloque administrado presente en un archivo. |
| `delete` | Un archivo o directorio ya no existe. |
| `run` | Un comando se ejecutó, protegido por `creates`, `skip_if` o `run_if`. Los textos se ejecutan con `/bin/sh`, o con PowerShell en Windows; `shell:` elige otro (`bash`, `pwsh`, `powershell`, `cmd`). |
| `service` | Un servicio está en ejecución o detenido, y habilitado o no (systemd, launchd, brew, servicios de Windows). |

Un `run` sin `creates`, `skip_if` ni `run_if` se ejecuta en cada apply, y el
plan muestra `?`. Agrega una revisión, a menos que eso sea lo que quieres.

## Nombres por plataforma

```yaml
- install:
    macos.brew: podman
    macos.cask: firefox
    linux.apt: docker.io
    linux.dnf: [docker, docker-compose]
    default: docker          # anywhere else; `~` means nothing
```

Gana el selector más específico: `linux.ubuntu` > `linux.apt` > `linux` >
`default`. Los mapeos de paquetes seleccionan gestores de paquetes (`brew`,
`cask`, `apt`, `dnf`, `pacman`, `winget`, `choco`) o distribuciones; los
mapeos de servicios seleccionan gestores de servicios (`linux.systemd`,
`macos.launchd`, `macos.brew`, `windows.scm`).

WSL ejecuta el binario de Linux y es Linux para zprov, con `facts.wsl`
definido: los selectores `linux` lo incluyen, y `wsl` (o `wsl.apt`,
`wsl.ubuntu`, …) solo coincide con WSL. Los servicios necesitan systemd, que
una distribución de WSL solo ejecuta con `[boot] systemd=true` en
`/etc/wsl.conf`.

La compatibilidad con Windows es experimental. Ahí, los textos se ejecutan
con PowerShell, los paquetes vienen de winget o Chocolatey y los servicios
usan `sc.exe`; consulta [Instalación](../install/#windows-experimental)
para ver sus límites.

## Todos los campos

La [referencia completa](/llms.txt) lista cada campo de cada acción, con sus
reglas y los errores comunes. Está escrita para que un LLM pueda generar un
`zprov.yaml` válido, y es igual de útil para las personas.
