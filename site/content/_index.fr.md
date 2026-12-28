---
title: zprov
description: "Provisionnez une machine macOS, Linux ou WSL à partir d'un seul fichier YAML. zprov vérifie d'abord chaque étape, affiche un plan avec les diffs des fichiers et ne modifie que ce qui n'est pas à jour : chaque nouveau sandbox d'IA, conteneur de développement ou ordinateur portable démarre prêt à l'emploi."

# The home page's text, rendered by layouts/home.html. Text fields are
# Markdown. Links to pages are relative (docs/install/); links to files
# that exist in one language only start with / (/llms.txt).
hero:
  title: Chaque nouvelle machine, prête en une commande.
  lead: >-
    zprov provisionne une machine macOS, Linux ou WSL à partir d'un seul
    fichier YAML. Il vérifie d'abord chaque étape, vous montre un plan avec
    les diffs des fichiers et ne modifie que ce qui n'est pas à jour : vous
    pouvez donc l'exécuter sur chaque nouveau sandbox d'IA, conteneur de
    développement, runner de CI ou ordinateur portable.
  note: >-
    macOS, toutes les distributions Linux et WSL ; Windows est
    [expérimental](docs/install/#supported-platforms). Vérifie le
    téléchargement avec `SHA256SUMS` et installe dans `~/.local/bin`.
    [Autres méthodes d'installation](docs/install/).
  start: Commencer
  recipes: Parcourir les recettes

problem:
  title: De nouveaux environnements sont créés en permanence. Ils démarrent tous vides.
  text: |-
    Un agent d'IA travaille dans un sandbox créé pour une tâche et jeté
    ensuite. C'est aussi le cas d'un conteneur de développement, d'un runner
    de CI, d'une VM dans le cloud. Avant que quiconque puisse y travailler
    réellement, il lui faut les mêmes outils, dotfiles, services et
    identifiants que le précédent.

    La réponse habituelle est un script d'installation. Il grossit, casse à
    la deuxième exécution, et personne ne peut dire ce qu'il va faire avant
    qu'il le fasse. Les outils de gestion de configuration résolvent ce
    problème, mais ils sont conçus pour des parcs de machines : un
    interpréteur, des modules et un inventaire, pour configurer une seule
    machine.
  intro: "Avec zprov, la configuration tient dans un seul `zprov.yaml` placé à côté de votre code :"
  points:
    - title: Sûr à exécuter à chaque démarrage.
      text: Chaque action vérifie d'abord la machine ; appliquer deux fois le même fichier ne change rien la deuxième fois.
    - title: Pas de surprises.
      text: "`zprov plan` montre chaque modification, diffs des fichiers compris, et ne touche jamais à la machine."
    - title: Rien à installer au préalable.
      text: Un seul binaire statique, sans runtime, sans agent, sans serveur.
    - title: Écrit aussi par des agents.
      text: "[`llms.txt`](/llms.txt) décrit chaque champ, pour qu'un LLM puisse écrire un fichier valide, et `zprov validate` détecte ses erreurs. Voir [Utilisation avec les LLM](docs/llms/)."

sandbox:
  title: Conçu pour les sandboxes d'IA
  text: |-
    zprov est publié sous forme de kit
    [Docker Sandboxes](https://docs.docker.com/ai/sandboxes/). À la création
    du sandbox, avant le démarrage de l'agent, le kit exécute
    `zprov apply --yes` sur le `zprov.yaml` (ou `zprov.yml`) de l'espace de
    travail : l'agent démarre ainsi dans une machine provisionnée.

    L'agent est informé de la présence de zprov : après avoir modifié le
    fichier, il exécute `zprov validate`, `zprov plan`, puis de nouveau
    `zprov apply -y`.

    [Configurer un sandbox d'IA →](recipes/ai-sandbox/)
  # The comment is translated; the YAML is not.
  config: |-
    # zprov.yaml, à la racine de l'espace de travail
    actions:
      - install: [git, jq, ripgrep]

      - run: curl -fsSL https://mise.run | sh
        creates: ~/.local/bin/mise

      - run: ~/.local/bin/mise install
        skip_if: ~/.local/bin/mise ls --missing --quiet

features:
  title: Fonctionnalités
  more: "[Toutes les fonctionnalités →](features/)"
  items:
    - title: Vérifie avant de modifier
      text: "Chaque action vérifie d'abord la machine. Seul ce qui n'est pas à jour est modifié : appliquer deux fois est donc sans risque."
    - title: Un plan avec des diffs
      text: "`zprov plan` montre chaque étape et chaque diff de fichier, comme OpenTofu, et ne touche jamais à la machine."
    - title: Un fichier, toutes les plateformes
      text: Noms de paquets et étapes par plateforme pour Homebrew, apt, dnf, pacman, winget et Chocolatey. macOS, Linux et WSL sont pris en charge ; Windows est expérimental.
    - title: Profils et modèles
      text: Les profils s'étendent les uns les autres ; variables, facts et une petite syntaxe proche de Jinja complètent fichiers et commandes.
    - title: Les secrets de votre gestionnaire de mots de passe
      text: 1Password, Bitwarden, le trousseau macOS, libsecret ou n'importe quelle commande, récupérés seulement quand c'est nécessaire et masqués partout.
    - title: Un seul binaire statique
      text: Sans runtime, sans agent, sans serveur. Installez-le en une commande ; il fonctionne sur toutes les distributions Linux.

quickstart:
  title: Démarrage rapide
  intro: "Écrivez un `zprov.yaml`, puis :"
  # The comments are translated; the commands are not.
  commands: |-
    zprov validate     # vérifie le fichier ; ne touche à rien
    zprov plan         # montre ce qui changerait ; ne change rien
    zprov apply        # montre le plan, demande, puis l'applique
  docs: Lire la documentation
---
