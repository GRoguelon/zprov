---
title: Démarrage rapide
description: Écrivez un premier zprov.yaml, vérifiez-le, prévisualisez-le et appliquez-le.
weight: 20
---

## Écrire une configuration

Créez `zprov.yaml` :

```yaml
vars:
  email: ada@example.com

actions:
  - install: [git, curl, jq]

  - file: ~/.gitconfig
    template: true
    content: |
      [user]
        email = {{ vars.email }}

  - run: curl -fsSL https://mise.run | sh
    creates: ~/.local/bin/mise
```

Trois actions : installer des paquets avec votre gestionnaire de paquets,
écrire un fichier à partir d'un modèle, et exécuter une commande sauf si
`~/.local/bin/mise` existe déjà.

## Vérifier, prévisualiser, appliquer

```sh
zprov validate     # vérifie le fichier ; ne touche à rien
zprov plan         # montre ce qui changerait ; ne change rien
zprov apply        # montre le plan, demande, puis l'applique
```

Exécutez de nouveau `zprov apply` : chaque action est maintenant à jour, et
rien ne change.

Sans terminal, en CI ou dans un script, `apply` a besoin de `-y` pour
appliquer sans demander.

## Explorer un exemple plus complet

[`examples/zprov.yaml`](https://github.com/GRoguelon/zprov/blob/main/examples/zprov.yaml)
contient deux profils, tous les types d'actions et des secrets.
Explorez-le sans risque, sans récupérer aucun secret :

```sh
zprov -f examples/zprov.yaml list
zprov -f examples/zprov.yaml plan --secrets skip
zprov -f examples/zprov.yaml plan --platform linux.apt --secrets skip
```

## Pour aller plus loin

- [Fonctionnement](../how-it-works/) : vérifications, plans et signification des symboles.
- [Configuration](../configuration/) : profils, actions et plateformes.
- [Recettes](../../recipes/) : configurations prêtes à l'emploi.
