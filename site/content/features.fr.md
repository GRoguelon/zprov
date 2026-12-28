---
title: Fonctionnalités
description: Ce que fait zprov, et ce qu'il laisse volontairement de côté.
---

## Vérifie avant de modifier

zprov exécute les actions de votre fichier dans l'ordre. Pour chacune, il
**vérifie** d'abord la machine : le paquet est-il installé, le fichier
a-t-il le bon contenu et le bon mode, le service est-il démarré ? Seules
les actions qui ne sont pas à jour sont appliquées : appliquer deux fois le
même fichier ne change donc rien la deuxième fois. Vous pouvez ainsi
l'exécuter sans risque sur chaque nouveau sandbox, à chaque démarrage ou
depuis une tâche cron.

Une action `run` est protégée par `creates`, `skip_if` ou `run_if` : même
une commande shell sait quand elle n'a rien à faire.

## Un plan lisible

`zprov plan` exécute toutes les vérifications et affiche le résultat, avec
un diff pour chaque fichier qu'il écrirait ou modifierait. Il ne change
jamais rien et ne pose jamais de question. `zprov apply` affiche le même
plan et demande une seule fois avant de l'appliquer, ou demande à chaque
étape avec `-i`.

```
    3 ~ gitconfig  file      ~/.gitconfig  — update content +1 -1
        @@ -1,3 +1,3 @@
         [user]
           name = Ada Lovelace
        -  email = ada@old.example
        +  email = ada@example.com
```

`plan` se termine avec le code 2 quand quelque chose changerait : il sert
donc aussi à détecter les dérives dans des scripts.

## Six actions pour toute une machine

| Action | Garantit que |
|---|---|
| `install` / `uninstall` | Les paquets sont présents ou absents. |
| `file` | Un fichier a ce contenu, ce mode et ce propriétaire ; ou est un lien ou un répertoire. |
| `edit` | Des lignes existent ou sont absentes, des lignes sont remplacées, ou un bloc géré est présent. |
| `delete` | Un fichier ou un répertoire n'existe plus. |
| `run` | Une commande a été exécutée, protégée par `creates`, `skip_if` ou `run_if`. |
| `service` | Un service est démarré ou arrêté, et activé ou non. |

## Un fichier, toutes les plateformes

zprov fonctionne sur **macOS**, **Linux** (toutes distributions) et
**WSL**. La prise en charge de **Windows** est expérimentale.

Les noms de paquets et de services peuvent varier selon la plateforme, dans
la même action. Le sélecteur le plus spécifique l'emporte : `linux.ubuntu`
avant `linux.apt`, avant `linux`, avant `default`.

```yaml
- install:
    macos.brew: podman
    linux.apt: docker.io
    linux.dnf: [docker, docker-compose]
    default: docker
```

- **Paquets :** Homebrew (formules et casks), apt, dnf, pacman, winget et
  Chocolatey.
- **Services :** systemd, launchd, `brew services` et services Windows.
- **WSL** est un Linux pour zprov, avec `facts.wsl` défini et ses propres
  sélecteurs `wsl`.
- La prise en charge de **Windows** est expérimentale : winget, Chocolatey,
  PowerShell et les services Windows fonctionnent, avec les limites
  indiquées plus bas.
- `zprov plan --platform linux.apt` affiche un aperçu du plan pour une
  autre plateforme depuis votre propre machine.

## Profils, variables et modèles

Chaque document YAML est un profil. Un profil peut en étendre d'autres
(`extend`) : leurs actions s'exécutent en premier, et les variables et les
secrets sont fusionnés. `zprov apply -p work` configure l'ordinateur
portable du travail par-dessus le profil par défaut.

Les champs de type chaîne sont des modèles dans un petit sous-ensemble de
Jinja, avec `vars`, `facts` (`zprov facts` les liste), `env` et `secrets`.
`when:` ignore une action selon une expression, et `zprov validate`
signale les noms inconnus avec des suggestions.

## Les secrets de votre gestionnaire de mots de passe

Les secrets viennent de 1Password, Bitwarden, du trousseau macOS, de
libsecret ou de n'importe quelle commande. Ils ne sont récupérés que
lorsqu'une étape en utilise réellement un : la première exécution sur une
nouvelle machine peut donc installer le gestionnaire de mots de passe dans
une étape précédente. Les valeurs sont masquées en `••••••` dans toute la
sortie, diffs compris.

## Conçu pour les humains et les agents

- `zprov validate` vérifie la syntaxe, le schéma, les profils, les modèles
  et les références aux secrets sans toucher à la machine ni à un
  gestionnaire de mots de passe. Les clés inconnues sont des erreurs, avec
  une suggestion « did you mean ».
- [`llms.txt`](/llms.txt) décrit chaque champ avec ses règles et ses
  pièges, pour qu'un LLM puisse écrire une configuration valide. Voir
  [Utilisation avec les LLM](../docs/llms/).
- Un [kit Docker Sandboxes](../recipes/ai-sandbox/) provisionne les
  sandboxes d'IA avant le démarrage de l'agent.
- La complétion shell pour bash, zsh et fish complète les profils, les
  identifiants d'actions et les noms de variables à partir de votre fichier.

## Un seul binaire statique

zprov est écrit en [Zig](https://ziglang.org) et est distribué sous forme
d'un seul binaire, sans runtime, sans agent et sans serveur. Les binaires
Linux sont liés statiquement et fonctionnent sur toutes les distributions.

## Ce qu'il ne fait pas

- Pas de mise à jour de paquets ni d'épinglage de versions, pas
  d'`include:`, pas de tags, pas de gestionnaires de changement
  (redémarrer un service quand un fichier change).
- `edit` reconnaît des globs, pas des expressions régulières.
- Retirer une action du fichier ne l'annule pas : utilisez `uninstall` ou
  `delete`.
- Sous Windows, qui est expérimental : pas de modes ni de propriétaires de
  fichiers, pas de services par utilisateur.
