---
title: Detecta desviaciones en una máquina
linkTitle: Detección de desviaciones
description: Entérate de cuándo una máquina ya no coincide con su configuración, sin cambiarla.
weight: 70
---

`zprov plan` ejecuta cada revisión y no cambia nada. Sale con **0** cuando
la máquina coincide con el archivo y con **2** cuando algo cambiaría, así que
un script puede distinguir los dos casos:

```sh
#!/bin/sh
zprov plan --secrets skip --no-diff --color never
case $? in
  0) echo "in sync" ;;
  2) echo "drift: run zprov apply" ;;
  *) echo "zprov failed" >&2; exit 1 ;;
esac
```

- `--secrets skip` planea sin iniciar sesión en un gestor de contraseñas,
  así que funciona sin supervisión.
- `--no-diff` mantiene la salida corta; quítalo para ver qué cambió en cada
  archivo.
- `plan` nunca pregunta, así que se puede ejecutar desde cron, un agente de
  launchd o un timer de systemd.

Algunos pasos no se pueden revisar sin ejecutarlos, como un `run` sin
`creates`, `skip_if` ni `run_if`. Aparecen como `?` en el plan. Agrégales
una revisión para que el reporte de desviaciones sea exacto.
