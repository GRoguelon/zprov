---
title: Provisionner un sandbox d'IA
linkTitle: Sandbox d'IA
description: Donnez à chaque nouveau sandbox d'agent vos outils et vos réglages avant le démarrage de l'agent.
weight: 10
---

Les agents d'IA travaillent mieux dans un sandbox : une machine éphémère
créée pour une tâche et jetée ensuite. Chaque nouveau sandbox démarre vide :
l'agent passe donc ses premières minutes à installer des outils, ou
travaille sans eux. Avec zprov, la configuration se trouve dans le dépôt et
s'exécute à la création du sandbox.

## Docker Sandboxes

zprov est publié sous forme de kit
[Docker Sandboxes](https://docs.docker.com/ai/sandboxes/) qui ajoute
`zprov` à un sandbox :

```sh
sbx run claude --kit ghcr.io/groguelon/sbx-kit-zprov:latest
```

Chaque tag du kit installe sa propre version de zprov ; `latest` suit la
version la plus récente. À la création du sandbox, avant le démarrage de
l'agent, le kit exécute `zprov apply --yes` sur le `zprov.yaml` (ou
`zprov.yml`) situé à la racine de l'espace de travail. Le kit indique
aussi à l'agent que zprov est installé, et qu'il doit exécuter
`zprov validate`, `zprov plan` et `zprov apply -y` après avoir modifié le
fichier.

## La configuration

Placez ce `zprov.yaml` à la racine du dépôt sur lequel travaille l'agent :

```yaml
vars:
  git_name: Ada Lovelace
  git_email: ada@example.com

actions:
  - id: tools
    install: [git, curl, jq, ripgrep]

  - id: gitconfig
    file: ~/.gitconfig
    template: true
    content: |
      [user]
        name = {{ vars.git_name }}
        email = {{ vars.git_email }}

  - id: mise
    run: curl -fsSL https://mise.run | sh
    creates: ~/.local/bin/mise

  - id: project-tools
    run: ~/.local/bin/mise install
    skip_if: ~/.local/bin/mise ls --missing --quiet
```

- `tools` installe les outils en ligne de commande avec le gestionnaire de
  paquets du sandbox.
- `gitconfig` donne un nom et une adresse e-mail aux commits de l'agent.
- `mise` installe [mise](https://mise.jdx.dev), sauf s'il est déjà présent.
- `project-tools` installe les outils dont la version est fixée dans la
  configuration mise du dépôt, et est ignoré quand aucun ne manque.

Comme chaque action vérifie d'abord, appliquer de nouveau le fichier après
que l'agent l'a modifié ne fait que ce qui est nouveau.

## Autres sandboxes

Partout où vous pouvez exécuter une commande à la création de
l'environnement, installez zprov et appliquez le fichier. Dans le
`postCreateCommand` d'un conteneur de développement, une tâche de CI ou le
script de démarrage d'une VM dans le cloud :

```sh
curl -fsSL https://github.com/GRoguelon/zprov/releases/latest/download/install.sh | sh
~/.local/bin/zprov apply -y || [ $? -eq 2 ]
```

Sans terminal, `apply` a besoin de `-y`. Il se termine avec le code 2
quand il a appliqué des modifications et 0 quand il n'y avait rien à
faire ; `|| [ $? -eq 2 ]` traite les deux comme un succès : l'étape
d'installation n'échoue donc pas sur une machine neuve.

## Laisser l'agent l'écrire

Indiquez à l'agent la [référence complète](/llms.txt) : elle décrit chaque
champ avec ses règles et ses pièges, pour qu'un LLM puisse écrire un
fichier valide. Faites-lui exécuter `zprov validate` et `zprov plan` avant
`zprov apply`. Consultez [Utilisation avec les LLM](../../docs/llms/) pour
un exemple de requête et des instructions pour l'agent.
