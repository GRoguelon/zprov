---
title: Instalación
description: Un comando en macOS, Linux y WSL, o un paquete .deb, o un archivo de release. La compatibilidad con Windows es experimental.
weight: 10
---

## Plataformas compatibles {#supported-platforms}

| Plataforma | Estado |
|---|---|
| macOS (Apple silicon) | Compatible |
| Linux x86_64 y arm64, cualquier distribución | Compatible |
| WSL | Compatible, como Linux |
| Windows x86_64 y arm64 | Experimental |

La compatibilidad con Windows es **experimental**: espera detalles sin pulir
y un comportamiento que puede cambiar entre versiones. Por favor,
[reporta lo que falle](https://github.com/GRoguelon/zprov/issues).

## macOS, Linux y WSL

```sh
curl -fsSL https://github.com/GRoguelon/zprov/releases/latest/download/install.sh | sh
```

El script descarga el binario más reciente para tu plataforma, lo verifica
con el `SHA256SUMS` de la release, lo instala como `~/.local/bin/zprov` y
ejecuta `zprov version`. Ejecútalo otra vez para actualizar. Asegúrate de
que `~/.local/bin` esté en tu `PATH`.

Para leer el script antes de ejecutarlo, descarga
[`install.sh`](https://github.com/GRoguelon/zprov/releases/latest/download/install.sh)
y ejecuta `sh install.sh`.

## Debian y Ubuntu

Para que apt administre zprov, instala mejor el paquete `.deb`:

```sh
f=$(mktemp --suffix=.deb) && curl -fsSL -o "$f" "https://github.com/GRoguelon/zprov/releases/latest/download/zprov_$(dpkg --print-architecture).deb" && chmod 644 "$f" && sudo apt install -y "$f"; rm -f "$f"
```

## Archivos de release

Descarga el archivo para tu plataforma desde las
[releases](https://github.com/GRoguelon/zprov/releases), verifícalo con
`SHA256SUMS` y pon el binario en tu `PATH`.

| Plataforma | Archivo |
|---|---|
| Linux x86_64 | `zprov-<version>-x86_64-linux.tar.gz` |
| Linux arm64 | `zprov-<version>-aarch64-linux.tar.gz` |
| WSL | el archivo de Linux para tu CPU |
| Windows x86_64 (experimental) | `zprov-<version>-x86_64-windows.zip` |
| Windows arm64 (experimental) | `zprov-<version>-aarch64-windows.zip` |
| macOS Apple silicon | `zprov-<version>-aarch64-macos.tar.gz` |

Los binarios de Linux están enlazados estáticamente y funcionan en cualquier
distribución.

## Windows (experimental) {#windows-experimental}

Descomprime el archivo y pon `zprov.exe` en un directorio de tu `PATH`:

```powershell
$target = "x86_64-windows"   # o aarch64-windows
$version = "<version>"       # de la página de releases
Expand-Archive "zprov-$version-$target.zip" -DestinationPath .
New-Item -ItemType Directory -Force "$env:LOCALAPPDATA\Programs\zprov" | Out-Null
Copy-Item "zprov-$version-$target\zprov.exe" "$env:LOCALAPPDATA\Programs\zprov\"
# luego agrega ese directorio al PATH de tu usuario
zprov version
```

En Windows, los comandos de texto se ejecutan con PowerShell, los paquetes
vienen de winget o Chocolatey y los servicios se administran con `sc.exe`.
No hay sudo: ejecuta zprov desde una terminal con privilegios elevados para
los pasos que necesitan permisos de administrador. `mode` se ignora y
`owner`/`group` no son compatibles.

## Autocompletado de shell

El autocompletado conoce los comandos y las opciones, y lee los perfiles,
los ids de acciones y los nombres de variables de tu configuración (`-p`,
`--only`, `--var`, …):

```sh
# bash, en ~/.bashrc
source <(zprov completion bash)

# zsh, en ~/.zshrc después de compinit
eval "$(zprov completion zsh)"

# fish, en ~/.config/fish/config.fish
zprov completion fish | source
```

Para zsh, también puedes guardar `zprov completion zsh` como `_zprov` en un
directorio de tu `$fpath`. Para fish, guarda `zprov completion fish` como
`~/.config/fish/completions/zprov.fish`.

## Compilar desde el código fuente

zprov necesita [Zig](https://ziglang.org) 0.17.1 y nada más:

```sh
git clone https://github.com/GRoguelon/zprov && cd zprov
zig build -Doptimize=ReleaseSafe     # binario en zig-out/bin/zprov
zig build test                       # pruebas unitarias
```
