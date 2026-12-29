---
title: Herramientas de desarrollo en todas las plataformas
linkTitle: Herramientas de desarrollo
description: Una sola lista de paquetes para macOS, Debian, Fedora, Arch y Windows, con el nombre correcto en cada una.
weight: 20
---

La mayoría de las herramientas tienen el mismo nombre en todas partes.
Cuando no es así, dale a cada plataforma su propio nombre en la misma
acción; gana el selector más específico.

```yaml
actions:
  - install: [git, curl, jq, ripgrep, fzf]

  - install:
      macos.brew: podman
      linux.apt: podman
      linux.dnf: podman
      linux.pacman: podman
      windows.winget: RedHat.Podman

  - install:
      macos.cask: [ghostty, visual-studio-code]
      default: ~

  - install:
      linux.apt: fd-find
      default: fd
```

- La primera acción instala los mismos cinco paquetes en todas partes.
- Podman tiene su propio nombre en Windows (un id de winget; la
  compatibilidad con Windows es experimental), y en las demás plataformas
  viene del gestor de paquetes de cada una.
- Los casks son solo para macOS; `default: ~` significa nada en las demás
  plataformas, así que Linux omite la acción en vez de fallar.
- `fd` se llama `fd-find` en Debian y Ubuntu.

Previsualiza lo que recibiría otra plataforma, desde tu propia máquina:

```sh
zprov list --platform linux.apt
zprov plan --platform macos
```
