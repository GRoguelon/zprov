---
title: Utilisation avec les LLM
description: llms.txt décrit tout le format de configuration, pour qu'un assistant ou un agent d'IA puisse écrire un zprov.yaml valide à votre place.
weight: 70
---

## Qu'est-ce que llms.txt ?

[`llms.txt`](/llms.txt) est la référence complète de `zprov.yaml`, dans un
seul fichier texte brut écrit pour les modèles de langage. Il décrit
chaque clé de premier niveau, chaque action et ses champs, les sélecteurs
de plateforme, les variables, les secrets et les modèles, avec les règles
qu'applique zprov, le sous-ensemble de YAML qu'il accepte, une liste
d'erreurs courantes et un exemple complet.

zprov rejette les clés inconnues et utilise un sous-ensemble strict de
YAML : un modèle qui devine à partir d'autres outils (Ansible, Salt,
cloud-init) se trompe. `llms.txt` lui donne plutôt le format exact. Il est
tout aussi utile comme référence pour les humains.

## Où le trouver

- Sur ce site : <https://groguelon.github.io/zprov/llms.txt>
- Dans le dépôt : [`llms.txt`](https://github.com/GRoguelon/zprov/blob/main/llms.txt)
- Dans chaque archive de version, à côté du binaire `zprov`.

Le fichier de ce site et celui du dépôt décrivent la dernière version. La
copie d'une archive de version correspond à cette version.

## Demander à un assistant d'écrire votre configuration

Donnez le fichier à l'assistant, en le joignant, en le collant ou en
donnant l'URL à un assistant qui peut lire le web, puis décrivez la
machine que vous voulez :

```text
Read https://groguelon.github.io/zprov/llms.txt, then write a zprov.yaml
that installs git, jq and ripgrep, writes my ~/.gitconfig with my name and
email as variables, and installs mise unless it's already there. It must
work on macOS with Homebrew and on Ubuntu.
```

Vérifiez ensuite ce qu'il a écrit avant de l'exécuter :

```sh
zprov validate     # détecte les clés inconnues et les valeurs invalides, avec des suggestions
zprov plan         # montre ce qui changerait, sans rien changer
zprov apply        # seulement quand le plan vous semble correct
```

`validate` signale les erreurs avec la ligne et la colonne, et une
suggestion « did you mean » pour les clés mal orthographiées.
Recollez-les à l'assistant, avec `llms.txt` à portée de main, pour qu'il
les corrige.

## Laisser un agent la maintenir

Un agent de programmation qui travaille dans votre dépôt peut tenir
`zprov.yaml` à jour au fil de l'évolution des outils du projet.
Indiquez-lui `llms.txt` dans les instructions de votre agent (`AGENTS.md`,
`CLAUDE.md` ou équivalent), et demandez-lui d'exécuter `zprov validate` et
`zprov plan` après chaque modification :

```markdown
## Machine setup
The environment is described in zprov.yaml (reference:
https://groguelon.github.io/zprov/llms.txt). After changing it, run
`zprov validate`, then `zprov plan`, then `zprov apply -y`.
```

Dans un Docker Sandbox, le kit zprov le dit déjà à l'agent. Voir
[Provisionner un sandbox d'IA](../../recipes/ai-sandbox/).

## Bonnes pratiques

- N'appliquez jamais un fichier écrit par un assistant sans avoir d'abord
  exécuté `zprov plan`.
- Gardez les valeurs des secrets hors de la conversation. `zprov.yaml` y
  fait référence dans votre gestionnaire de mots de passe
  (`1password: op://…`) : l'assistant n'a donc jamais besoin de la valeur.
- Utilisez `zprov plan --secrets skip` pour établir le plan sans vous
  connecter à un gestionnaire de mots de passe, et `--platform linux.apt`
  pour vérifier une autre plateforme.
