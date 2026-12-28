---
title: Outils de développement sur toutes les plateformes
linkTitle: Outils de développement
description: Une seule liste de paquets pour macOS, Debian, Fedora, Arch et Windows, avec le bon nom sur chacun.
weight: 20
---

La plupart des outils portent le même nom partout. Quand ce n'est pas le
cas, donnez à chaque plateforme son propre nom dans la même action ; le
sélecteur le plus spécifique l'emporte.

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

- La première action installe les mêmes cinq paquets partout.
- Podman a son propre nom sous Windows (un identifiant winget ; la prise
  en charge de Windows est expérimentale), et vient de chaque gestionnaire
  de paquets ailleurs.
- Les casks sont réservés à macOS ; `default: ~` signifie « rien »
  ailleurs : Linux ignore donc l'action au lieu d'échouer.
- `fd` s'appelle `fd-find` sous Debian et Ubuntu.

Prévisualisez ce qu'obtiendrait une autre plateforme, depuis votre propre
machine :

```sh
zprov list --platform linux.apt
zprov plan --platform macos
```
