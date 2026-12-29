---
title: Check a machine for drift
linkTitle: Drift check
description: Find out when a machine no longer matches its configuration, without changing it.
weight: 70
---

`zprov plan` runs every check and changes nothing. It exits with **0** when
the machine matches the file and **2** when something would change, so a
script can tell the two apart:

```sh
#!/bin/sh
zprov plan --secrets skip --no-diff --color never
case $? in
  0) echo "in sync" ;;
  2) echo "drift: run zprov apply" ;;
  *) echo "zprov failed" >&2; exit 1 ;;
esac
```

- `--secrets skip` plans without signing in to a password manager, so it
  works unattended.
- `--no-diff` keeps the output short; drop it to see what changed in each
  file.
- `plan` never prompts, so it can run from cron, a launchd agent or a
  systemd timer.

Some steps can't be checked without running them, such as a `run` without
`creates`, `skip_if` or `run_if`. They show as `?` in the plan. Give them a
check to make the drift report exact.
