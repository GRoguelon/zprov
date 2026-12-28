---
title: Personal and work profiles
linkTitle: Profiles
description: One file for every machine you own, with extra tools and settings on the work laptop.
weight: 40
---

Each YAML document is a profile. The `work` profile extends `default`:
its parent's actions run first, and its variables override the parent's.

```yaml
vars:
  email: ada@example.com
  work: "{{ facts.hostname == 'mbp-work' }}"

actions:
  - install: [git, curl, jq]

  - id: gitconfig
    file: ~/.gitconfig
    template: true
    content: |
      [user]
        email = {{ vars.email }}
      {% if facts.os == "macos" %}
      [credential]
        helper = osxkeychain
      {% endif %}

  - install:
      macos.cask: slack
      default: ~
    when: vars.work

---
profile: work
description: Extra tools for the work laptop
extends: [default]
vars:
  email: ada@work.example

actions:
  - install: [awscli, kubectl]
```

```sh
zprov apply              # the default profile
zprov apply -p work      # default, then work, with the work email
```

- `work` is computed from the hostname. As a single `{{ … }}`, it keeps
  its type, a boolean, so `when: vars.work` can use it.
- The `{% if %}` in the template adds the Keychain credential helper on
  macOS only. A line holding only a tag is removed from the output.
- `zprov render gitconfig` prints the file the template would write.

Set `ZPROV_PROFILE=work` on the work laptop to make `-p work` the default
there.
