---
title: Commandes
description: Toutes les commandes et options, et les emplacements où zprov cherche sa configuration.
weight: 40
---

## Commandes

| Commande | Ce qu'elle fait |
|---|---|
| `zprov apply` | Affiche le plan, demande une confirmation, l'applique. |
| `zprov plan` | Affiche ce que `apply` modifierait (équivaut à `apply --dry-run`). |
| `zprov validate` | Vérifie la syntaxe, le schéma, les profils, les modèles et les références aux secrets. Ne touche jamais à la machine ni à un gestionnaire de mots de passe. |
| `zprov list` | Liste les profils et leurs actions dans l'ordre, et indique celles qui s'appliquent ici. |
| `zprov facts` | Affiche ce que zprov a détecté sur cette machine (`--json` pour du JSON). |
| `zprov render <id>` | Affiche le contenu rendu d'une action `file`. |
| `zprov secrets` | Récupère tous les secrets et indique lesquels fonctionnent (masqués ; `--reveal` affiche les valeurs). |
| `zprov completion <shell>` | Affiche le script de complétion pour `bash`, `zsh` ou `fish`. |
| `zprov version` | Affiche la version. |

## Options

| Option | |
|---|---|
| `-f, --file <path>` | Fichier de configuration (`-` lit l'entrée standard). |
| `-p, --profile <name>` | Profil à appliquer ; peut être répété. Par défaut : `default`. |
| `--var key=value` | Remplace une variable définie dans le fichier ; peut être répété. |
| `--color <when>` | `auto` (par défaut : seulement dans un terminal, désactivé avec `NO_COLOR` ou `TERM=dumb`), `always` ou `never`. |
| `--only <id>` / `--skip <id>` | Exécute uniquement ces actions, ou les ignore ; peut être répété. |
| `--from <id>` | Commence à cette action (reprise après un échec). |
| `--keep-going` | Continue après un échec au lieu de s'arrêter. |
| `--no-diff` | Masque les diffs des fichiers. |
| `--platform <selector>` | Établit le plan comme sur une autre plateforme, par exemple `linux.apt` (`plan`, `list`, `render`). |
| `--secrets skip` | Ne récupère pas les secrets ; utilise des marqueurs `<secret:name>`. |
| `--sudo never` | N'utilise jamais `sudo` ; les étapes qui nécessitent root échouent. |

Les identifiants d'actions sont l'`id:` que vous donnez à une action, ou
`<profile>#<n>` (affiché par `zprov list`).

## Où la configuration est cherchée

1. `-f <path>`
2. `$ZPROV_FILE`
3. `./zprov.yaml`
4. `./.zprov.yaml`
5. `~/.zprov.yaml`
6. `$XDG_CONFIG_HOME/zprov/zprov.yaml` (par défaut `~/.config/zprov/zprov.yaml`)

Les emplacements 3 à 6 sont aussi essayés avec l'extension `.yml`, juste
après `.yaml`.

`$ZPROV_PROFILE` sélectionne les profils (séparés par des virgules) quand
`-p` n'est pas indiqué.
