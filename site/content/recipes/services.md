---
title: Services and system files
linkTitle: Services
description: Run Docker on Linux or Colima on macOS, and harden the SSH server.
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

- The `service` action uses systemd on Linux and `brew services` on macOS,
  and starts the service at boot or login with `enabled: true`.
- The `edit` changes only the lines it names. `*PermitRootLogin *` matches
  the line even when it is commented out, since a glob matches the whole
  line.
- System files and services need root: zprov uses `sudo` for them
  (`sudo: auto`), which may ask for your password.
- The last service is for Debian and Ubuntu, where the SSH unit is called
  `ssh`.
