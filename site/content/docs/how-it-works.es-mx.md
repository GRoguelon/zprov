---
title: Cómo funciona
description: Cada acción se revisa primero, y solo cambia lo que no está sincronizado.
weight: 30
---

zprov ejecuta las acciones de los perfiles seleccionados en orden. Para cada
una, primero **revisa** la máquina: ¿está instalado el paquete?, ¿el archivo
tiene el contenido y el modo correctos?, ¿el servicio está en ejecución?
Solo se **cambian** las acciones que no están sincronizadas.

- `plan` ejecuta cada revisión y muestra el resultado. Nunca cambia nada y
  nunca pregunta.
- `apply` muestra el mismo plan, pregunta una vez y luego aplica. Cada
  acción se revisa otra vez justo antes de ejecutarse, ya que las anteriores
  cambian la máquina.

## Cómo leer un plan

```
$ zprov apply
zprov · profile default · macos arm64, brew

    1 ~ cli-tools  install   git, curl  — install curl (brew)
    2 ✓ default#2  install   podman (macos.brew)  — up to date
    3 ~ gitconfig  file      ~/.gitconfig  — update content +1 -1
    4 ~ default#4  run       curl -fsSL https://mise.run | sh  — will run
    5 ○ default#5  service   linux.systemd: docker  — skipped: not for this platform

Plan: 3 to change, 0 unknown, 1 up to date, 1 skipped
```

| Símbolo | Significado |
|---|---|
| `✓` | sincronizado, nada que hacer |
| `+` | se creará |
| `~` | cambiará |
| `?` | no se puede saber de antemano (un `run` sin revisión, un secreto aún no disponible) |
| `○` | omitido (otra plataforma, `when:` es falso, `--skip`) |
| `✗` | falló |

## Confirmación

| Invocación | Comportamiento |
|---|---|
| `zprov apply` | Muestra el plan y pregunta una vez: `Apply N changes? [y/N]` |
| `zprov apply -i` | Muestra el plan y pregunta antes de cada paso que cambia algo: **y** (sí), **n** (no), **a** (todos los restantes), **d** (diff), **q** (salir) |
| `zprov apply -y` | Muestra el plan y aplica sin preguntar |

Sin una terminal (CI, scripts), `apply` necesita `-y`.

## Interrupción

Ctrl-C antes de un paso o entre pasos detiene zprov de inmediato. Mientras
se ejecuta un paso, zprov deja que termine o falle (el comando del paso
también recibe el Ctrl-C) y luego se detiene antes del siguiente paso; los
pasos ya aplicados se quedan aplicados. Presiona Ctrl-C otra vez para
detenerlo de inmediato.

## Códigos de salida

| Código | Significado |
|---|---|
| 0 | Nada que cambiar |
| 1 | Una acción falló |
| 2 | `plan`: cambios pendientes · `apply`: cambios aplicados |
| 3 | Error de uso o de configuración |
| 4 | No se pudo obtener un secreto (`zprov secrets`) |
| 5 | Cancelado en la confirmación |
| 130 | Interrumpido con Ctrl-C |

Como `plan` sale con 2 cuando algo cambiaría, también sirve para detectar
desviaciones (drift) en scripts.
