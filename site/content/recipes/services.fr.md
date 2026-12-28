---
title: Services et fichiers système
linkTitle: Services
description: Exécutez Docker sous Linux ou Colima sous macOS, et renforcez la sécurité du serveur SSH.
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

- L'action `service` utilise systemd sous Linux et `brew services` sous
  macOS, et démarre le service au démarrage ou à la connexion avec
  `enabled: true`.
- L'`edit` ne modifie que les lignes qu'il désigne. `*PermitRootLogin *`
  correspond à la ligne même quand elle est commentée, car un glob porte
  sur la ligne entière.
- Les fichiers système et les services nécessitent root : zprov utilise
  `sudo` pour eux (`sudo: auto`), qui peut vous demander votre mot de
  passe.
- Le dernier service concerne Debian et Ubuntu, où l'unité SSH s'appelle
  `ssh`.
