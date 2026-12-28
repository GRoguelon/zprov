## Git and GitHub

### Branches
- Never commit on `main` or push to it. It only changes through a pull request.
- Before starting work, check `git status`. If there are changes you did not
  make, stop and ask.
- Start from the latest main:
  `git fetch origin`, then `git switch -c <type>/<short-name> origin/main`
  where `<type>` is feat, fix, refactor, docs, test or chore.

### Commits
- One logical change per commit. Run the tests and formatter first.
- Stage files by name. Do not use `git add -A` or `git add .`.
- Subject: imperative, under 72 characters. Use the body to explain why.
- Never commit secrets, `.env` files or `.codex/config.toml`.
- Do not change Git config, the author, or signing settings.

### Fetch, pull and push
- Run `git fetch`, `git pull` and `git push` alone, as plain commands: no `cd`,
  no `git -C`, not chained with `&&` or pipes. Otherwise they stay in the
  sandbox and fail.
- First push of a branch: `git push -u origin <branch>`.
- Never force push, delete remote branches or push tags unless I ask.

### Pull requests
- Open them with the `github` MCP server, not the `gh` CLI.
- Get the owner and repo from `git remote get-url origin`. Base is `main`.
- First check that no open pull request exists for the branch.
- Title: same style as a commit subject. I squash and merge, so it becomes the
  commit on `main`.
- Body: what changed, why, and how it was tested. Say what was not tested.
- Never approve or merge. Give me the link and stop.

### If something is blocked
- Report the command and the exact error. Do not work around the sandbox,
  change remotes or try other credentials.
