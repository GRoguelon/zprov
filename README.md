# zprov

Provision a macOS or Linux machine from a single YAML file.

zprov checks every step before running it, so applying the same file twice
changes nothing the second time. Before it touches anything, it shows you a
plan with file diffs, like OpenTofu, and asks for confirmation. It installs
packages, writes and edits files, runs commands and manages services, with
templates, per-platform overrides, profiles that extend each other, and
secrets fetched from your password manager. It ships as one static binary.

```
$ zprov apply
zprov · profile default · macos arm64, brew

    1 ~ cli-tools  install   git, curl  — install curl (brew)
    2 ✓ default#2  install   podman (macos.brew)  — up to date
    3 ~ gitconfig  file      ~/.gitconfig  — update content +1 -1
        @@ -1,3 +1,3 @@
         [user]
           name = Ada Lovelace
        -  email = ada@old.example
        +  email = ada@example.com
    4 ~ default#4  run       curl -fsSL https://mise.run | sh  — will run
    5 ○ default#5  service   linux.systemd: docker  — skipped: not for this platform

Plan: 3 to change, 0 unknown, 1 up to date, 1 skipped

Apply 3 changes? [y/N]
```

## Install

On Debian or Ubuntu, install the latest `.deb` package:

```sh
f=$(mktemp --suffix=.deb) && curl -fsSL -o "$f" "https://github.com/GRoguelon/zprov/releases/latest/download/zprov_$(dpkg --print-architecture).deb" && chmod 644 "$f" && sudo apt install -y "$f"; rm -f "$f"
```

On macOS or any other Linux distribution, this installs the latest binary to
`~/.local/bin` after checking it against `SHA256SUMS`:

```sh
( repo=GRoguelon/zprov; tag=$(curl -fsSLI -o /dev/null -w '%{url_effective}' "https://github.com/$repo/releases/latest"); tag=${tag##*/}; v=${tag#v}; t=$(uname -m | sed 's/arm64/aarch64/')-$(uname -s | tr '[:upper:]' '[:lower:]' | sed 's/darwin/macos/'); f="zprov-$v-$t.tar.gz"; u="https://github.com/$repo/releases/download/$tag"; d=$(mktemp -d) && cd "$d" && curl -fsSL -O "$u/$f" -O "$u/SHA256SUMS" && grep " $f\$" SHA256SUMS | if command -v sha256sum >/dev/null; then sha256sum -c -; else shasum -a 256 -c -; fi && tar -xzf "$f" && mkdir -p ~/.local/bin && install -m 0755 "zprov-$v-$t/zprov" ~/.local/bin/zprov && cd / && rm -rf "$d" && ~/.local/bin/zprov version )
```

Or download the archive for your platform from the
[Releases](../../releases) page, check it against `SHA256SUMS`, and put the
binary on your `PATH`:

| Platform | Archive |
|---|---|
| Linux x86_64 | `zprov-<version>-x86_64-linux.tar.gz` |
| Linux arm64 | `zprov-<version>-aarch64-linux.tar.gz` |
| WSL | the Linux archive for your CPU |
| Windows x86_64 | `zprov-<version>-x86_64-windows.zip` |
| Windows arm64 | `zprov-<version>-aarch64-windows.zip` |
| macOS Apple silicon | `zprov-<version>-aarch64-macos.tar.gz` |

```sh
version=0.4.2 target=aarch64-macos
tar -xzf "zprov-$version-$target.tar.gz"
install -m 0755 "zprov-$version-$target/zprov" ~/.local/bin/zprov
zprov version
```

The Linux binaries are statically linked and run on any distribution.

On Windows, unzip the archive and put `zprov.exe` in a directory on your
`PATH`:

```powershell
$version = "0.4.2"; $target = "x86_64-windows"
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

### Shell completion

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
`~/.config/fish/completions/zprov.fish` to load it on first use.

### Build from source

zprov needs [Zig](https://ziglang.org) 0.17.1 and nothing else:

```sh
zig build -Doptimize=ReleaseSafe     # binary in zig-out/bin/zprov
zig build test                       # unit tests
```

### Docker Sandboxes

zprov is published as a [Docker Sandboxes](https://docs.docker.com/ai/sandboxes/)
kit that adds `zprov` to a sandbox:

```sh
sbx run claude --kit ghcr.io/groguelon/sbx-kit-zprov:0.4.2
```

Each tag installs its own zprov version (`latest` follows the newest
release), so there is no need for `--kit-arg zprov.version=…`. When the
sandbox is created, before the agent starts, the kit runs
`zprov -f <workspace>/zprov.yaml apply --yes` if the workspace has a
`zprov.yaml` (or `zprov.yml`), so the sandbox comes up provisioned.

The kit is published from `kit/` by `.github/workflows/kit.yml` after each
release. The `sbx-kit-zprov` package on GHCR must be public for `sbx` to
pull it without logging in.

## Quick start

Create `zprov.yaml`:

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

Then:

```sh
zprov validate     # check the file; touches nothing
zprov plan         # show what would change; changes nothing
zprov apply        # show the plan, ask, then apply it
```

A complete example with two profiles, every action type and secrets is in
[`examples/zprov.yaml`](examples/zprov.yaml). Explore it safely with:

```sh
zprov -f examples/zprov.yaml list
zprov -f examples/zprov.yaml plan --secrets skip
zprov -f examples/zprov.yaml plan --platform linux.apt --secrets skip
```

## How it works

zprov runs the actions of the selected profiles in order. For each one it
first **checks** the machine: is the package installed, does the file have
the right content and mode, is the service running? Only actions that are
out of sync are **changed**.

- `plan` runs every check and shows the result. It never changes anything
  and never prompts.
- `apply` shows the same plan, asks once, then applies. Each action is
  checked again right before it runs, since earlier ones change the machine.

| Symbol | Meaning |
|---|---|
| `✓` | in sync, nothing to do |
| `+` | will be created |
| `~` | will change |
| `?` | cannot tell in advance (a `run` without a check, a secret not yet available) |
| `○` | skipped (other platform, `when:` is false, `--skip`) |
| `✗` | failed |

## Commands

| Command | What it does |
|---|---|
| `zprov apply` | Show the plan, ask for confirmation, apply it. |
| `zprov plan` | Show what `apply` would change (same as `apply --dry-run`). |
| `zprov validate` | Check syntax, schema, profiles, templates and secret references. Never touches the machine or a password manager. |
| `zprov list` | List profiles and their ordered actions, and which apply here. |
| `zprov facts` | Print what zprov detected about this machine (`--json` for JSON). |
| `zprov render <id>` | Print the rendered content of one `file` action. |
| `zprov secrets` | Fetch every secret and report which work (masked; `--reveal` shows values). |
| `zprov completion <shell>` | Print the completion script for `bash`, `zsh` or `fish`. |
| `zprov version` | Print the version. |

### Confirmation

| Invocation | Behaviour |
|---|---|
| `zprov apply` | Show the plan, ask once: `Apply N changes? [y/N]` |
| `zprov apply -i` | Show the plan, ask before each changing step: **y**es, **n**o, **a**ll remaining, **d**iff, **q**uit |
| `zprov apply -y` | Show the plan and apply without asking |

Without a terminal (CI, scripts), `apply` needs `-y`.

Ctrl-C before or between steps stops zprov at once. While a step runs, zprov
lets it finish or fail (the step's command gets the Ctrl-C too), then stops
before the next step; steps already applied stay applied. Press Ctrl-C again
to stop at once.

### Options

| Option | |
|---|---|
| `-f, --file <path>` | Configuration file (`-` reads stdin). |
| `-p, --profile <name>` | Profile to apply; repeatable. Default: `default`. |
| `--var key=value` | Override a variable defined in the file; repeatable. |
| `--color <when>` | `auto` (default: only on a terminal, off with `NO_COLOR` or `TERM=dumb`), `always` or `never`. |
| `--only <id>` / `--skip <id>` | Run only, or skip, these actions; repeatable. |
| `--from <id>` | Start at this action (resume after a failure). |
| `--keep-going` | Continue after a failure instead of stopping. |
| `--no-diff` | Hide file diffs. |
| `--platform <selector>` | Plan as if on another platform, e.g. `linux.apt` (`plan`, `list`, `render`). |
| `--secrets skip` | Don't fetch secrets; use `<secret:name>` placeholders. |
| `--sudo never` | Never use `sudo`; steps that need root fail. |

Action ids are the `id:` you give an action, or `<profile>#<n>` (shown by
`zprov list`).

### Where the configuration is found

1. `-f <path>`
2. `$ZPROV_FILE`
3. `./zprov.yaml`
4. `./.zprov.yaml`
5. `~/.zprov.yaml`
6. `$XDG_CONFIG_HOME/zprov/zprov.yaml` (default `~/.config/zprov/zprov.yaml`)

Each of 3–6 is also tried with the `.yml` extension, right after `.yaml`.

`$ZPROV_PROFILE` selects profiles (comma-separated) when `-p` isn't given.

### Exit codes

| Code | Meaning |
|---|---|
| 0 | Nothing to change |
| 1 | An action failed |
| 2 | `plan`: changes pending · `apply`: changes applied |
| 3 | Usage or configuration error |
| 4 | A secret could not be fetched (`zprov secrets`) |
| 5 | Aborted at the prompt |
| 130 | Interrupted with Ctrl-C |

Because `plan` exits with 2 when something would change, it doubles as a
drift check in scripts.

## Configuration

Each YAML document (separated by `---`) is a **profile**. A document without
`profile:` is the `default` profile.

```yaml
profile: work
description: Extra tools for the work laptop
extends: [default]       # their actions run first; vars and secrets merge
vars: { email: ada@work.example }
secrets: {}
actions: []
```

### Actions

Every action has one type key, plus optional common fields:

```yaml
- install: git
  id: git                   # name for --only / --skip / --from / render
  name: Install git         # label in the output
  platforms: [macos, linux.apt]   # skipped elsewhere
  when: vars.work and facts.arch == "arm64"
  sudo: auto                # auto | true | false
```

| Action | Ensures |
|---|---|
| `install` / `uninstall` | Packages are present / absent (brew, casks, apt, dnf, pacman, winget, choco). |
| `file` | A file has this content, mode and owner; or is a link or a directory. |
| `edit` | Lines exist or are absent, lines are replaced, or a managed block is present in a file. |
| `delete` | A file or directory is gone. |
| `run` | A command has run, guarded by `creates`, `skip_if` or `run_if`. Strings run with `/bin/sh`, or PowerShell on Windows; `shell:` picks another (`bash`, `pwsh`, `powershell`, `cmd`). |
| `service` | A service is running or stopped, and enabled or not (systemd, launchd, brew, Windows services). |

Different names per platform:

```yaml
- install:
    macos.brew: podman
    macos.cask: firefox
    linux.apt: docker.io
    linux.dnf: [docker, docker-compose]
    default: docker          # anywhere else; `~` means nothing
```

The most specific selector wins: `linux.ubuntu` > `linux.apt` > `linux` >
`default`.

WSL runs the Linux binary and is Linux to zprov, with `facts.wsl` set:
`linux` selectors match it, and `wsl` (or `wsl.apt`, `wsl.ubuntu`, …)
matches only WSL. Services need systemd, which a WSL distro runs only with
`[boot] systemd=true` in `/etc/wsl.conf`.

### Templates

String fields (paths, commands, `env:`, `vars` values) are templates.
`file` content and `edit` blocks are templates only with `template: true`. The syntax is a
small Jinja subset:

```
{{ vars.email }}  {{ vars.name | default("me") | upper }}
{% if facts.os == "macos" %}…{% elif … %}…{% else %}…{% endif %}
{% for p in vars.plugins %}{{ loop.index }}. {{ p }}{% endfor %}
{# comment #}
```

Templates can read `vars`, `facts` (see `zprov facts`), `env` and `secrets`.
`zprov validate` reports unknown names with suggestions.

A variable can be computed from facts, the environment, secrets or other
variables. A value that is a single `{{ … }}` keeps its type, so it works
in `when:`:

```yaml
vars:
  email: "{{ facts.user }}@example.com"
  work: "{{ facts.hostname == 'mbp-work' }}"   # a boolean, not a string
```

`--var` values are taken as they are, not as templates.

### Secrets

```yaml
secrets:
  github_token:
    1password: op://Personal/GitHub/token
  npm_token:
    bitwarden: { item: npm, field: password }
  work_email:
    keychain: { service: zprov, account: work_email }
  db_password:
    secret-tool: { service: db, user: me }
  other:
    command: pass show other
```

Secrets are fetched only when a step actually uses one, so the first run on a
new machine can install the password manager in an earlier step. `plan`
never prompts; `apply` signs in when a step needs it (`op signin`,
`bw unlock`). Values are masked (`••••••`) in all output, diffs included.

Pass a secret to a command on stdin so it stays out of the process list:

```yaml
- run: gh auth login --with-token
  stdin: "{{ secrets.github_token }}"
  skip_if: gh auth status
```

### Full reference

[`llms.txt`](llms.txt) describes every field, with its rules and pitfalls.
It's written so an LLM can produce a valid `zprov.yaml`, and it's just as
useful as a reference for people.

## Limits in v0.4

- On Windows: no file modes or owners, no per-user services.
- No package upgrades or version pinning, no `include:`, no tags, no change
  handlers (restart a service when a file changes).
- `edit` matches globs, not regular expressions.
- Removing an action from the file doesn't undo it; use `uninstall` or
  `delete`.

## License

[MIT](LICENSE)
