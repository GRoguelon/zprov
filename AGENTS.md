## Website

The website in `site/` (Hugo, published to GitHub Pages) documents zprov.
It must always match the code.

- A change people can see updates the website in the same pull request:
  commands, options, configuration fields, actions, platforms,
  installation, defaults, exit codes, limits. Update the page in
  `site/content/docs/`, and the features page, home page
  (`site/content/_index.md`) and recipes wherever they mention it.
- The docs repeat the README and `llms.txt`. When either changes, make the
  same change on the website, and the other way round.
- The website is in English (the source), Spanish (Mexico) and French.
  Every change to an English page is made in its translations in the same
  pull request: `page.md` has `page.es-mx.md` and `page.fr.md` next to it.
  Interface text is in `site/i18n/en.yaml`, `es-mx.yaml` and `fr.yaml`;
  menus are in `site/hugo.toml`. The changelog page and `llms.txt` are
  English only.
- Translations follow `site/translate.md`: code, YAML blocks (comments
  included), commands, file names and program output stay as in English;
  prose, and prose `# comments` in shell examples, are translated. Keep
  the explicit heading ids (`{#supported-platforms}`) that links rely on.
- `just site translations` lists translations that are missing or older
  than their English page; `just site translate` updates them with
  `claude`, following `site/translate.md`. Review what it writes.
- Recipes must stay valid: run `zprov validate` on every recipe's YAML you
  add or change.
- Build the site before committing: `just site build` (or
  `hugo --source site --panicOnWarning`) must pass with no warnings.
  Preview it with `just site serve` at http://localhost:1313/.
- In the pull request body, list the website pages you updated, or say why
  none needed to change.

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
