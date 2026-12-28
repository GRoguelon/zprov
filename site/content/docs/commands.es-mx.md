---
title: Comandos
description: Cada comando y opción, y dónde busca zprov su configuración.
weight: 40
---

## Comandos

| Comando | Qué hace |
|---|---|
| `zprov apply` | Muestra el plan, pide confirmación y lo aplica. |
| `zprov plan` | Muestra lo que `apply` cambiaría (igual que `apply --dry-run`). |
| `zprov validate` | Revisa la sintaxis, el esquema, los perfiles, las plantillas y las referencias a secretos. Nunca toca la máquina ni un gestor de contraseñas. |
| `zprov list` | Lista los perfiles y sus acciones en orden, y cuáles aplican aquí. |
| `zprov facts` | Imprime lo que zprov detectó de esta máquina (`--json` para JSON). |
| `zprov render <id>` | Imprime el contenido generado de una acción `file`. |
| `zprov secrets` | Obtiene cada secreto y reporta cuáles funcionan (ocultos; `--reveal` muestra los valores). |
| `zprov completion <shell>` | Imprime el script de autocompletado para `bash`, `zsh` o `fish`. |
| `zprov version` | Imprime la versión. |

## Opciones

| Opción | |
|---|---|
| `-f, --file <path>` | Archivo de configuración (`-` lee stdin). |
| `-p, --profile <name>` | Perfil que se aplica; se puede repetir. Predeterminado: `default`. |
| `--var key=value` | Sobrescribe una variable definida en el archivo; se puede repetir. |
| `--color <when>` | `auto` (predeterminado: solo en una terminal, desactivado con `NO_COLOR` o `TERM=dumb`), `always` o `never`. |
| `--only <id>` / `--skip <id>` | Ejecuta solo estas acciones, u omite estas acciones; se puede repetir. |
| `--from <id>` | Empieza en esta acción (para reanudar después de una falla). |
| `--keep-going` | Continúa después de una falla en vez de detenerse. |
| `--no-diff` | Oculta los diffs de los archivos. |
| `--platform <selector>` | Planea como si estuvieras en otra plataforma, p. ej. `linux.apt` (`plan`, `list`, `render`). |
| `--secrets skip` | No obtiene los secretos; usa marcadores `<secret:name>`. |
| `--sudo never` | Nunca usa `sudo`; los pasos que necesitan root fallan. |

Los ids de acciones son el `id:` que le das a una acción, o `<profile>#<n>`
(los muestra `zprov list`).

## Dónde se busca la configuración

1. `-f <path>`
2. `$ZPROV_FILE`
3. `./zprov.yaml`
4. `./.zprov.yaml`
5. `~/.zprov.yaml`
6. `$XDG_CONFIG_HOME/zprov/zprov.yaml` (predeterminado `~/.config/zprov/zprov.yaml`)

Cada una de las opciones 3 a 6 también se prueba con la extensión `.yml`,
justo después de `.yaml`.

`$ZPROV_PROFILE` selecciona los perfiles (separados por comas) cuando no se
indica `-p`.
