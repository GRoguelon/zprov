# zprov — specification (v1)

`zprov` is a single binary, written in Zig 0.17.1, that provisions a machine
from a YAML file. It is check-based and idempotent: every action first checks
the current state and only changes what differs.

Target platforms: macOS, Linux, WSL (as Linux) and Windows.

---

## 1. Command line

```
zprov [global options] <command> [command options]
```

Without a command, `zprov` prints help (it never applies implicitly).

### 1.1 Commands

| Command | Purpose |
|---|---|
| `apply` | Converge the machine to the config. |
| `plan` | Alias of `apply --dry-run`: run every check, show what would change (with file diffs), change nothing. |
| `validate` | Parse the YAML, check the schema, profile references, template syntax and secret references. Never touches the machine or a secret manager. |
| `list` | List profiles and their ordered actions, with their platform filters, and mark which apply on this machine. |
| `facts` | Print the detected facts (see §3). |
| `render <id>` | Render one `file` action's content with the current facts/vars and print it to stdout. |
| `secrets` | Resolve every referenced secret and report ok/failed per secret (masked; `--reveal` to show values). |
| `version`, `help` | Standard. |

### 1.2 Global options

| Option | Default | Notes |
|---|---|---|
| `-f, --file <path>` | `./zprov.yaml`, `./.zprov.yaml`, `~/.zprov.yaml`, then `$XDG_CONFIG_HOME/zprov/zprov.yaml`; each also as `.yml` | `-` reads stdin. |
| `-p, --profile <name>` | `default` | Repeatable; profiles are applied in the given order (see §2.2). |
| `--var key=value` | — | Override a variable. Repeatable. |
| `--color <auto\|always\|never>` | `auto` | Honours `NO_COLOR` and `TERM=dumb`. |

Environment: `ZPROV_FILE`, `ZPROV_PROFILE` (comma-separated).

`zprov facts --json` prints the facts as JSON.

### 1.3 `apply` / `plan` options

| Option | Notes |
|---|---|
| `-n, --dry-run` | Turns `apply` into `plan`. |
| `-y, --yes` | Show the plan, then apply without asking. |
| `-i, --interactive` | Show the plan, then ask before each changing action. |
| `--only <id>` | Run only these actions. Repeatable. |
| `--skip <id>` | Do not run these actions. Repeatable. |
| `--from <id>` | Start at this action, skipping earlier ones (resume after failure). |
| `--keep-going` | Record failures and continue. Default: stop at the first failure. |
| `--no-diff` | Hide file diffs. |
| `--platform <selector>` | Pretend to be another platform (e.g. `linux.apt`). Only allowed with `plan`, `list`, `render`. |
| `--secrets <resolve\|skip>` | `skip` uses placeholders; actions whose result depends on a secret show as `?`. |
| `--sudo <auto\|never>` | `auto`: run `sudo -v` once before the first action needing root and keep it alive. `never`: such actions fail. `zprov` itself always runs as the normal user. |

### 1.4 Confirmation modes

| Invocation | Behaviour |
|---|---|
| `zprov apply` | Show the plan, ask once: `Apply N changes? [y/N]` |
| `zprov apply -i` | Show the plan, ask before each changing action |
| `zprov apply -y` | Show the plan, apply without asking |

Rules:

- `-i` and `-y` together is a usage error (exit 3).
- A plan with no changes prints "Up to date" and exits 0 without prompting.
- Without a TTY, `apply` and `apply -i` refuse to run ("confirmation required, use -y").
- In `-i` mode only changing actions prompt; in-sync and skipped actions pass through.

Interactive step prompt:

```
  3  ~ file   ~/.gitconfig   will update  +2 -1
     Apply this step? [y]es / [n]o / [a]ll remaining / [d]iff / [q]uit
```

| Key | Effect |
|---|---|
| `y` | Apply the step. |
| `n` | Skip it (shown as `○ skipped by you`). |
| `a` | Apply this and all remaining steps without asking. |
| `d` | Show the full diff / command, then ask again. |
| `q` | Abort; already-applied steps stay applied. |

The initial plan is a preview: during `apply`, each action is **re-checked
immediately before it executes**, since earlier actions change the machine.
In `-i` mode the prompt shows that fresh result; an action that became in sync
is marked `✓` without prompting.

### 1.5 Exit codes

| Code | Meaning |
|---|---|
| 0 | Success, nothing changed (`plan`: in sync) |
| 1 | An action failed |
| 2 | `plan`: changes pending · `apply`: changes applied |
| 3 | Usage, config or validation error |
| 4 | Secret resolution failed |
| 5 | Aborted by the user (declined global prompt, or `q`) |
| 130 | Interrupted |

### 1.6 Terminal UI

```
zprov · profile default, pro · macos 15.2 arm64 · brew
secrets  ✓ 3 resolved (1password: 2, keychain: 1)

  1  ✓ install   git                 up to date
  2  ~ install   podman              will install (brew)
  3  ~ file      ~/.gitconfig        will update  +2 -1
  4  ~ file      ~/.ssh/config       mode 0644 → 0600
  5  ○ service   docker              skipped (linux only)
  6  ? run       mise install        unknown, will run (no check defined)

Plan: 3 to change, 1 to run, 1 up to date, 1 skipped
```

Status symbols: `✓` in sync · `~` will change · `+` will create ·
`?` cannot tell in advance · `○` skipped · `✗` failed.
During `apply`, the running action shows a spinner and the tail of its output.
Secret values are masked everywhere (UI, diffs, logs, JSON).

---

## 2. File structure

### 2.1 Documents and profiles

Each YAML document (separated by `---`) is one profile.

```yaml
profile: default        # optional; omitted means "default"
description: Base setup # optional, shown by `zprov list`
extends: []             # profiles whose actions run before this one's
vars: {}
secrets: {}
actions: []
---
profile: pro
extends: [default]
```

### 2.2 Profile resolution

For `-p a -p b`, each profile's `extends` list is expanded depth-first in
order; each profile is included at most once (diamonds de-duplicated);
parents' actions run before children's. `vars` and `secrets` are merged, with
later profiles overriding earlier ones. Cycles are a validation error.
Action `id`s must be unique across the whole file; actions without an `id`
are referred to as `<profile>#<index>`.

---

## 3. Facts

| Fact | Example |
|---|---|
| `facts.os` | `macos`, `linux`, `windows` |
| `facts.distro`, `facts.distro_version` | `debian` / `12` (empty on macOS) |
| `facts.os_version` | `15.2` |
| `facts.arch` | `arm64`, `x86_64` |
| `facts.wsl` | `true` / `false` |
| `facts.pkg` | primary package manager: `brew`, `apt`, `dnf`, `pacman`, `winget`, `choco` |
| `facts.service` | service manager: `launchd`, `systemd`, `scm` (Windows) |
| `facts.shell` | shell for string commands: `sh`; on Windows `pwsh` or `powershell` |
| `facts.hostname`, `facts.user`, `facts.home` | |
| `env.NAME` | any environment variable |

---

## 4. Platform selectors

One grammar, used by `platforms:`, override maps and `--platform`:

```
os[.qualifier]

macos  linux  windows  wsl
macos.brew  macos.cask  macos.launchd
linux.apt  linux.dnf  linux.pacman  linux.systemd
windows.winget  windows.choco  windows.scm
linux.debian  linux.ubuntu  linux.fedora  linux.arch
default          (override maps only: fallback)
```

The qualifier is a distro, a package manager or a service manager, depending
on the action. In an override map the most specific match wins
(`linux.ubuntu` > `linux.apt` > `linux` > `default`); ties go to the first
written.

WSL is Linux with `facts.wsl = true`: `linux…` selectors match it, `wsl…`
selectors match only it. A WSL distro without systemd has no
`facts.service`; a `service` action there fails with a hint to enable
systemd in `/etc/wsl.conf`.

---

## 5. Actions

### 5.1 Common fields

Each action has exactly one type key plus optional common fields:

```yaml
- id: gitconfig                     # for --only / --skip / --from / render
  name: Configure git               # UI label; generated if absent
  platforms: [macos, linux.apt]     # skipped elsewhere
  when: vars.work and facts.arch == "arm64"   # expression (§7), no {{ }}
  sudo: auto                        # auto | true | false
```

`sudo: auto` escalates for apt/dnf/pacman, system-scope services, and files
the user cannot write; never for brew or paths under `$HOME`. Windows has
no sudo: steps that need administrator rights fail with a hint to run zprov
from an elevated terminal.

### 5.2 `install` / `uninstall`

```yaml
- install: git
- install: [git, curl, jq]
- install:
    linux.apt: docker.io
    linux.dnf: [docker, docker-compose]
    macos.brew: podman
    macos.cask: firefox
    default: docker
- install:
    macos.brew: mas
    default: ~          # explicitly nothing elsewhere
- uninstall: [nano, telnet]
```

Check: presence via the package manager (`brew list`, `dpkg-query -W`,
`rpm -q`, `pacman -Q`, `choco list`, and `winget list --exact --id` per
package). winget packages are named by their id (`Git.Git`); winget is
preferred over choco when both are installed. On Windows nothing runs
through sudo: Chocolatey needs an elevated terminal.

No version pinning or upgrade in v1. No matching selector and no `default` → skipped, with a `validate` warning.

Package repositories (taps, apt/dnf repos) have no dedicated action in v1;
use `file` + `run`.

### 5.3 `file`

```yaml
- file: ~/.gitconfig
  template: true          # default false: content written verbatim
  content: |
    [user]
      email = {{ vars.email }}
    {% if facts.os == "macos" %}
    [credential]
      helper = osxkeychain
    {% endif %}
  mode: "0644"            # string, avoids YAML octal ambiguity
  owner: "{{ facts.user }}"
  group: staff
- file: ~/.config/starship.toml
  source: files/starship.toml   # relative to the YAML file
- file: ~/.local/share/scripts
  type: directory               # file (default) | directory | link
  mode: "0755"
- file: ~/.zshrc
  type: link
  target: ~/dotfiles/zshrc
```

Check: content hash, mode, owner/group, type, link target. Parent directories
are created. `plan` shows a unified diff.

### 5.4 `edit`

```yaml
- edit: /etc/ssh/sshd_config
  lines:                        # ensure these exact lines exist
    - "PasswordAuthentication no"
  replace:                      # replace lines matching a glob
    - match: "*PermitRootLogin *"
      with: "PermitRootLogin no"
  block:                        # managed block between markers
    marker: "zprov:ssh-hardening"
    comment: "#"
    template: false             # default false, like `file`
    content: |
      ClientAliveInterval 300
  absent: ["UseDNS yes"]        # ensure these exact lines are gone
```

Matching uses globs (`*`, `?`), not regex, in v1.

### 5.5 `delete`

```yaml
- delete: ~/.old_vimrc
- delete: ~/.cache/legacy
  recursive: true      # required for non-empty directories
```

### 5.6 `run`

```yaml
- run: curl -fsSL https://mise.run | sh
  creates: ~/.local/bin/mise    # skip if path exists
- run: mise install
  cwd: ~/
  skip_if: mise ls --missing --quiet   # skip if exit code 0
  env:
    GITHUB_TOKEN: "{{ secrets.github_token }}"
- run: [defaults, write, com.apple.dock, autohide, -bool, "true"]
  run_if: test "$(defaults read com.apple.dock autohide)" != 1   # run only if exit 0
```

A string runs via `/bin/sh -c` (on Windows via PowerShell: `pwsh` when
installed, else `powershell`, see `facts.shell`); a list is executed directly
(no shell). `shell: sh|bash|pwsh|powershell|cmd` overrides the shell for the
command, `skip_if` and `run_if`. PowerShell gets the command as
`-EncodedCommand` with `$ErrorActionPreference = 'Stop'`; cmd runs it from a
temporary `.cmd` script (Windows only). Secret `command:` sources use
`facts.shell`.
Without `creates` / `skip_if` / `run_if` the action always runs (`?` in plan).
Check commands also run during `--dry-run`, so they must be read-only.
`stdin:` (a template) is given to the command only, never to the checks; use
it to pass secrets without exposing them in the process list:

```yaml
- run: gh auth login --with-token
  stdin: "{{ secrets.gh }}"
  skip_if: gh auth status
```

### 5.7 `service`

```yaml
- service:
    linux.systemd: docker
    macos.brew: colima
  state: running        # running | stopped
  enabled: true         # start at boot / login
  scope: system         # system | user
- service:
    macos.launchd: com.example.backup
  state: running
  scope: user
```

| Backend | Check | Change |
|---|---|---|
| systemd | `systemctl [--user] is-active` / `is-enabled` | `enable --now` / `disable` / `stop` |
| launchd | `launchctl print gui/$UID/<label>` | `bootstrap` / `bootout` / `enable` |
| brew | `brew services info --json` | `brew services start` / `stop` |
| scm (Windows) | `sc.exe query` / `sc.exe qc` | `sc.exe start` / `stop`, `config start= auto` / `demand` |

For launchd, the plist is written by an earlier `file` action. On Windows,
`enabled: true` means automatic start, `enabled: false` start on demand (the
service is never disabled), and `scope: user` is an error.

---

## 6. Variables and secrets

```yaml
vars:
  email: me@example.com
  editor: "{% if facts.os == 'macos' %}zed{% else %}nvim{% endif %}"
  plugins: [git, fzf, zoxide]

secrets:
  github_token:
    1password: op://Personal/GitHub/token          # op read
  npm_token:
    bitwarden: { item: npm, field: password }      # bw get item
  work_email:
    keychain: { service: zprov, account: work_email }  # security find-generic-password -w
  db_pass:
    secret-tool: { service: db, user: me }         # libsecret
  other:
    command: pass show other                       # stdout, trimmed
  ssh_key:
    macos: { keychain: { service: ssh, account: main } }
    linux: { 1password: op://Personal/SSH/private_key }
```

Secrets are fetched lazily: the first time a template, `env:` value or
`when:` actually reads `secrets.<name>`, not at startup. A first run can
therefore install the password manager's CLI in an earlier step.

- `plan` never prompts: a step whose secret cannot be fetched yet (CLI not
  installed, not signed in) shows `?` with the reason.
- `apply` re-checks each step right before running it; on a terminal it may
  then sign in once per password manager (`op signin`, `bw unlock`, or
  `BW_SESSION` when set). Without a terminal, such a step fails.
- Values are cached in memory for the run only and masked (`••••••`) in all
  output, diffs included.
- `--secrets skip` (and `--platform`) use `<secret:name>` placeholders.
- `zprov secrets` fetches every secret of the selected profiles and reports
  each one (masked unless `--reveal`); exit code 4 if any is unavailable.

---

## 7. Templates and expressions

Where templating applies:

- **String fields** (paths, `run`, `env`, `owner`, `vars` values, …) are
  always interpolated.
- **`file` content / `source` and `edit` blocks** are only rendered when
  `template: true` (default `false`).
- **`when:`** is a bare expression.

Syntax (Jinja-like subset, implemented in-house):

```
{{ vars.email }}
{{ vars.name | default("me") }}     filters: default, upper, lower, trim, join(sep), quote
{% if cond %}…{% elif cond %}…{% else %}…{% endif %}
{% for x in list %}…{% endfor %}
{# comment #}
{%- … -%}                           whitespace trimming
```

Expressions: `== != < > <= >=`, `and or not`, `in`, string/number/bool/list
literals, parentheses. `~` is expanded in path fields.

---

## 8. YAML subset (in-house parser)

Supported: block maps and sequences, flow `[…]` / `{…}`, plain / single- /
double-quoted scalars, `|` and `>` block scalars with chomping indicators,
comments, `---` document separators, `~` / `null`.

Not in v1: anchors/aliases/merge keys, tags, complex keys, multi-line plain
scalars.

Errors report `file:line:col` and what was expected.

---

## 9. Deferred (post-v1)

- `include:` of other YAML files
- Action tags (`--only tag:x`)
- Package `upgrade` / version pinning
- Change handlers (`notify:` to restart a service)
- Dedicated `repository` action
- Regex in `edit`
- State file for removing items dropped from the config
- `--ui <auto|tty|plain|json>`, `-v` / `-q`, `--log <path>`
