---
title: Install
description: One command on macOS, Linux and WSL, or a .deb package, or a release archive. Windows support is experimental.
weight: 10
---

## Supported platforms

| Platform | Status |
|---|---|
| macOS (Apple silicon) | Supported |
| Linux x86_64 and arm64, any distribution | Supported |
| WSL | Supported, as Linux |
| Windows x86_64 and arm64 | Experimental |

Windows support is **experimental**: expect rough edges, and behaviour
that may change between releases. Please
[report what breaks](https://github.com/GRoguelon/zprov/issues).

## macOS, Linux and WSL

```sh
curl -fsSL https://github.com/GRoguelon/zprov/releases/latest/download/install.sh | sh
```

The script downloads the latest binary for your platform, checks it
against the release's `SHA256SUMS`, installs it as `~/.local/bin/zprov` and
runs `zprov version`. Run it again to upgrade. Make sure `~/.local/bin` is
on your `PATH`.

To read the script before running it, download
[`install.sh`](https://github.com/GRoguelon/zprov/releases/latest/download/install.sh)
and run `sh install.sh`.

## Debian and Ubuntu

To let apt manage zprov, install the `.deb` package instead:

```sh
f=$(mktemp --suffix=.deb) && curl -fsSL -o "$f" "https://github.com/GRoguelon/zprov/releases/latest/download/zprov_$(dpkg --print-architecture).deb" && chmod 644 "$f" && sudo apt install -y "$f"; rm -f "$f"
```

## Release archives

Download the archive for your platform from the
[releases](https://github.com/GRoguelon/zprov/releases), check it against
`SHA256SUMS`, and put the binary on your `PATH`.

| Platform | Archive |
|---|---|
| Linux x86_64 | `zprov-<version>-x86_64-linux.tar.gz` |
| Linux arm64 | `zprov-<version>-aarch64-linux.tar.gz` |
| WSL | the Linux archive for your CPU |
| Windows x86_64 (experimental) | `zprov-<version>-x86_64-windows.zip` |
| Windows arm64 (experimental) | `zprov-<version>-aarch64-windows.zip` |
| macOS Apple silicon | `zprov-<version>-aarch64-macos.tar.gz` |

The Linux binaries are statically linked and run on any distribution.

## Windows (experimental)

Unzip the archive and put `zprov.exe` in a directory on your `PATH`:

```powershell
$target = "x86_64-windows"   # or aarch64-windows
$version = "<version>"       # from the releases page
Expand-Archive "zprov-$version-$target.zip" -DestinationPath .
New-Item -ItemType Directory -Force "$env:LOCALAPPDATA\Programs\zprov" | Out-Null
Copy-Item "zprov-$version-$target\zprov.exe" "$env:LOCALAPPDATA\Programs\zprov\"
# then add that directory to your user PATH
zprov version
```

On Windows, string commands run with PowerShell, packages come from winget
or Chocolatey, and services are managed with `sc.exe`. There is no sudo:
run zprov from an elevated terminal for steps that need administrator
rights. `mode` is ignored and `owner`/`group` are not supported.

## Shell completion

Completion knows the commands and options, and reads profiles, action ids
and variable names from your configuration (`-p`, `--only`, `--var`, …):

```sh
# bash, in ~/.bashrc
source <(zprov completion bash)

# zsh, in ~/.zshrc after compinit
eval "$(zprov completion zsh)"

# fish, in ~/.config/fish/config.fish
zprov completion fish | source
```

For zsh you can instead save `zprov completion zsh` as `_zprov` in a
directory of your `$fpath`. For fish, save `zprov completion fish` as
`~/.config/fish/completions/zprov.fish`.

## Build from source

zprov needs [Zig](https://ziglang.org) 0.17.1 and nothing else:

```sh
git clone https://github.com/GRoguelon/zprov && cd zprov
zig build -Doptimize=ReleaseSafe     # binary in zig-out/bin/zprov
zig build test                       # unit tests
```
