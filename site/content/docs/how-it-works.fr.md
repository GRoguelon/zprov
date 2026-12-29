---
title: Fonctionnement
description: Chaque action est d'abord vérifiée, et seul ce qui n'est pas à jour est modifié.
weight: 30
---

zprov exécute dans l'ordre les actions des profils sélectionnés. Pour
chacune, il **vérifie** d'abord la machine : le paquet est-il installé, le
fichier a-t-il le bon contenu et le bon mode, le service est-il démarré ?
Seules les actions qui ne sont pas à jour sont **modifiées**.

- `plan` exécute toutes les vérifications et affiche le résultat. Il ne
  change jamais rien et ne pose jamais de question.
- `apply` affiche le même plan, demande une seule fois, puis applique.
  Chaque action est vérifiée de nouveau juste avant son exécution, car les
  précédentes modifient la machine.

## Lire un plan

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

| Symbole | Signification |
|---|---|
| `✓` | à jour, rien à faire |
| `+` | sera créé |
| `~` | sera modifié |
| `?` | impossible à savoir à l'avance (un `run` sans vérification, un secret pas encore disponible) |
| `○` | ignoré (autre plateforme, `when:` est faux, `--skip`) |
| `✗` | échec |

## Confirmation

| Appel | Comportement |
|---|---|
| `zprov apply` | Affiche le plan et demande une seule fois : `Apply N changes? [y/N]` |
| `zprov apply -i` | Affiche le plan et demande avant chaque étape qui modifie : **y** (oui), **n** (non), **a** (toutes les suivantes), **d** (diff), **q** (quitter) |
| `zprov apply -y` | Affiche le plan et applique sans demander |

Sans terminal (CI, scripts), `apply` a besoin de `-y`.

## Interruption

Un Ctrl-C avant une étape ou entre deux étapes arrête zprov immédiatement.
Pendant l'exécution d'une étape, zprov la laisse se terminer ou échouer (la
commande de l'étape reçoit aussi le Ctrl-C), puis s'arrête avant l'étape
suivante ; les étapes déjà appliquées le restent. Appuyez de nouveau sur
Ctrl-C pour arrêter immédiatement.

## Codes de sortie

| Code | Signification |
|---|---|
| 0 | Rien à modifier |
| 1 | Une action a échoué |
| 2 | `plan` : modifications en attente · `apply` : modifications appliquées |
| 3 | Erreur d'utilisation ou de configuration |
| 4 | Un secret n'a pas pu être récupéré (`zprov secrets`) |
| 5 | Annulé à la confirmation |
| 130 | Interrompu avec Ctrl-C |

Comme `plan` se termine avec le code 2 quand quelque chose changerait, il
sert aussi à détecter les dérives dans des scripts.
