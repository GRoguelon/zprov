---
title: Configuration
description: Profils, actions et noms par plateforme.
weight: 50
---

## Profils

Chaque document YAML (séparé par `---`) est un **profil**. Un document
sans `profile:` est le profil `default`.

```yaml
profile: work
description: Extra tools for the work laptop
extends: [default]       # their actions run first; vars and secrets merge
vars: { email: ada@work.example }
secrets: {}
actions: []
```

Avec `-p work`, zprov exécute d'abord les actions des parents de `work`,
puis celles de `work`. Sans `-p`, il utilise le profil nommé `default`.

## Actions

Chaque action a une clé de type, plus des champs communs facultatifs :

```yaml
- install: git
  id: git                   # name for --only / --skip / --from / render
  name: Install git         # label in the output
  platforms: [macos, linux.apt]   # skipped elsewhere
  when: vars.work and facts.arch == "arm64"
  sudo: auto                # auto | true | false
```

| Action | Garantit que |
|---|---|
| `install` / `uninstall` | Les paquets sont présents / absents (brew, casks, apt, dnf, pacman, winget, choco). |
| `file` | Un fichier a ce contenu, ce mode et ce propriétaire ; ou est un lien ou un répertoire. |
| `edit` | Des lignes existent ou sont absentes, des lignes sont remplacées, ou un bloc géré est présent dans un fichier. |
| `delete` | Un fichier ou un répertoire n'existe plus. |
| `run` | Une commande a été exécutée, protégée par `creates`, `skip_if` ou `run_if`. Les chaînes s'exécutent avec `/bin/sh`, ou PowerShell sous Windows ; `shell:` en choisit un autre (`bash`, `pwsh`, `powershell`, `cmd`). |
| `service` | Un service est démarré ou arrêté, et activé ou non (systemd, launchd, brew, services Windows). |

Un `run` sans `creates`, `skip_if` ni `run_if` s'exécute à chaque
application, et le plan affiche `?`. Ajoutez une vérification, sauf si
c'est ce que vous voulez.

## Noms par plateforme

```yaml
- install:
    macos.brew: podman
    macos.cask: firefox
    linux.apt: docker.io
    linux.dnf: [docker, docker-compose]
    default: docker          # anywhere else; `~` means nothing
```

Le sélecteur le plus spécifique l'emporte : `linux.ubuntu` > `linux.apt` >
`linux` > `default`. Les correspondances de paquets sélectionnent des
gestionnaires de paquets (`brew`, `cask`, `apt`, `dnf`, `pacman`, `winget`,
`choco`) ou des distributions ; les correspondances de services
sélectionnent des gestionnaires de services (`linux.systemd`,
`macos.launchd`, `macos.brew`, `windows.scm`).

WSL exécute le binaire Linux et est un Linux pour zprov, avec `facts.wsl`
défini : les sélecteurs `linux` lui correspondent, et `wsl` (ou `wsl.apt`,
`wsl.ubuntu`, …) ne correspond qu'à WSL. Les services nécessitent systemd,
qu'une distribution WSL n'exécute qu'avec `[boot] systemd=true` dans
`/etc/wsl.conf`.

La prise en charge de Windows est expérimentale. Sous Windows, les chaînes
s'exécutent avec PowerShell, les paquets viennent de winget ou de
Chocolatey, et les services utilisent `sc.exe` ; consultez
[Installation](../install/#windows-experimental) pour ses limites.

## Tous les champs

La [référence complète](/llms.txt) liste tous les champs de chaque action,
avec leurs règles et les erreurs courantes. Elle est écrite pour qu'un LLM
puisse produire un `zprov.yaml` valide, et elle est tout aussi utile aux
humains.
