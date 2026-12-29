---
title: Servicios y archivos del sistema
linkTitle: Servicios
description: Ejecuta Docker en Linux o Colima en macOS, y refuerza la seguridad del servidor SSH.
weight: 60
---

```yaml
actions:
  - install:
      linux.apt: docker.io
      linux.dnf: docker
      linux.pacman: docker
      macos.brew: colima

  - service:
      linux.systemd: docker
      macos.brew: colima
    state: running
    enabled: true

  - id: ssh-hardening
    edit: /etc/ssh/sshd_config
    platforms: [linux]
    lines:
      - "PasswordAuthentication no"
    replace:
      - match: "*PermitRootLogin *"
        with: "PermitRootLogin no"

  - service:
      linux.systemd: ssh
    platforms: [linux.apt]
    state: running
```

- La acción `service` usa systemd en Linux y `brew services` en macOS, y
  arranca el servicio al iniciar el sistema o la sesión con
  `enabled: true`.
- El `edit` cambia solo las líneas que nombra. `*PermitRootLogin *`
  coincide con la línea aunque esté comentada, ya que un glob se compara con
  la línea completa.
- Los archivos y servicios del sistema necesitan root: zprov usa `sudo` para
  ellos (`sudo: auto`), que puede pedirte tu contraseña.
- El último servicio es para Debian y Ubuntu, donde la unidad de SSH se
  llama `ssh`.
