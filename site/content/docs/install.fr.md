---
title: Installation
description: Une commande sous macOS, Linux et WSL, ou un paquet .deb, ou une archive de version. La prise en charge de Windows est expérimentale.
weight: 10
---

## Plateformes prises en charge {#supported-platforms}

| Plateforme | État |
|---|---|
| macOS (Apple silicon) | Pris en charge |
| Linux x86_64 et arm64, toutes distributions | Pris en charge |
| WSL | Pris en charge, en tant que Linux |
| Windows x86_64 et arm64 | Expérimental |

La prise en charge de Windows est **expérimentale** : attendez-vous à des
imperfections, et à un comportement qui peut changer d'une version à
l'autre. Merci de
[signaler ce qui ne fonctionne pas](https://github.com/GRoguelon/zprov/issues).

## macOS, Linux et WSL

```sh
curl -fsSL https://github.com/GRoguelon/zprov/releases/latest/download/install.sh | sh
```

Le script télécharge le dernier binaire pour votre plateforme, le vérifie
avec le fichier `SHA256SUMS` de la version, l'installe en tant que
`~/.local/bin/zprov` et exécute `zprov version`. Exécutez-le de nouveau
pour mettre à jour. Assurez-vous que `~/.local/bin` est dans votre `PATH`.

Pour lire le script avant de l'exécuter, téléchargez
[`install.sh`](https://github.com/GRoguelon/zprov/releases/latest/download/install.sh)
et exécutez `sh install.sh`.

## Debian et Ubuntu

Pour que apt gère zprov, installez plutôt le paquet `.deb` :

```sh
f=$(mktemp --suffix=.deb) && curl -fsSL -o "$f" "https://github.com/GRoguelon/zprov/releases/latest/download/zprov_$(dpkg --print-architecture).deb" && chmod 644 "$f" && sudo apt install -y "$f"; rm -f "$f"
```

## Archives de version

Téléchargez l'archive pour votre plateforme depuis les
[versions publiées](https://github.com/GRoguelon/zprov/releases),
vérifiez-la avec `SHA256SUMS` et placez le binaire dans votre `PATH`.

| Plateforme | Archive |
|---|---|
| Linux x86_64 | `zprov-<version>-x86_64-linux.tar.gz` |
| Linux arm64 | `zprov-<version>-aarch64-linux.tar.gz` |
| WSL | l'archive Linux pour votre processeur |
| Windows x86_64 (expérimental) | `zprov-<version>-x86_64-windows.zip` |
| Windows arm64 (expérimental) | `zprov-<version>-aarch64-windows.zip` |
| macOS Apple silicon | `zprov-<version>-aarch64-macos.tar.gz` |

Les binaires Linux sont liés statiquement et fonctionnent sur toutes les
distributions.

## Windows (expérimental) {#windows-experimental}

Décompressez l'archive et placez `zprov.exe` dans un répertoire de votre
`PATH` :

```powershell
$target = "x86_64-windows"   # ou aarch64-windows
$version = "<version>"       # depuis la page des versions
Expand-Archive "zprov-$version-$target.zip" -DestinationPath .
New-Item -ItemType Directory -Force "$env:LOCALAPPDATA\Programs\zprov" | Out-Null
Copy-Item "zprov-$version-$target\zprov.exe" "$env:LOCALAPPDATA\Programs\zprov\"
# puis ajoutez ce répertoire au PATH de votre utilisateur
zprov version
```

Sous Windows, les commandes sous forme de chaîne s'exécutent avec
PowerShell, les paquets viennent de winget ou de Chocolatey, et les
services sont gérés avec `sc.exe`. Il n'y a pas de sudo : exécutez zprov
depuis un terminal élevé pour les étapes qui nécessitent des droits
d'administrateur. `mode` est ignoré et `owner`/`group` ne sont pas pris en
charge.

## Complétion shell

La complétion connaît les commandes et les options, et lit les profils,
les identifiants d'actions et les noms de variables dans votre
configuration (`-p`, `--only`, `--var`, …) :

```sh
# bash, dans ~/.bashrc
source <(zprov completion bash)

# zsh, dans ~/.zshrc après compinit
eval "$(zprov completion zsh)"

# fish, dans ~/.config/fish/config.fish
zprov completion fish | source
```

Pour zsh, vous pouvez aussi enregistrer `zprov completion zsh` sous le nom
`_zprov` dans un répertoire de votre `$fpath`. Pour fish, enregistrez
`zprov completion fish` sous `~/.config/fish/completions/zprov.fish`.

## Compiler depuis les sources

zprov n'a besoin que de [Zig](https://ziglang.org) 0.17.1 :

```sh
git clone https://github.com/GRoguelon/zprov && cd zprov
zig build -Doptimize=ReleaseSafe     # binaire dans zig-out/bin/zprov
zig build test                       # tests unitaires
```
