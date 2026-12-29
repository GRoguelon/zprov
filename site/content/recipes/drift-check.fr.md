---
title: Détecter les dérives d'une machine
linkTitle: Détection des dérives
description: Sachez quand une machine ne correspond plus à sa configuration, sans la modifier.
weight: 70
---

`zprov plan` exécute toutes les vérifications et ne change rien. Il se
termine avec **0** quand la machine correspond au fichier et **2** quand
quelque chose changerait : un script peut donc distinguer les deux cas :

```sh
#!/bin/sh
zprov plan --secrets skip --no-diff --color never
case $? in
  0) echo "in sync" ;;
  2) echo "drift: run zprov apply" ;;
  *) echo "zprov failed" >&2; exit 1 ;;
esac
```

- `--secrets skip` établit le plan sans se connecter à un gestionnaire de
  mots de passe : il fonctionne donc sans surveillance.
- `--no-diff` garde la sortie courte ; retirez-le pour voir ce qui a changé
  dans chaque fichier.
- `plan` ne pose jamais de question : il peut donc s'exécuter depuis cron,
  un agent launchd ou un timer systemd.

Certaines étapes ne peuvent pas être vérifiées sans être exécutées, comme
un `run` sans `creates`, `skip_if` ni `run_if`. Elles apparaissent avec `?`
dans le plan. Ajoutez-leur une vérification pour que le rapport de dérive
soit exact.
