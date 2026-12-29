# Translating the zprov website

Instructions for `just site translate`, which gives them to `claude`. You
are updating translations of the zprov website, a Hugo site in `site/`.
English is the source. A translation is the English file's path with the
language key before `.md`: `content/docs/install.md` is translated in
`content/docs/install.es-mx.md` and `content/docs/install.fr.md`.

For each page you are given, read the English file and its translation (if
it exists), then write the translation so it says exactly what the English
says today. When a translation exists, keep its wording wherever the
English didn't change; only rework what changed.

## Rules

- Translate prose, headings, table text, the `title`, `linkTitle` and
  `description` front-matter fields, and the text values of the home
  page's front matter (`content/_index.md`). Keep front-matter keys,
  `weight`, `layout` and structure exactly as in English.
- Never translate code: inline `code`, YAML blocks, commands, flags, option
  names, file names, paths, URLs, action names (`install`, `file`, `run`…),
  fact and variable names, product names (zprov, Hugo, Homebrew,
  1Password, Docker Sandboxes, WSL…). Keep "zprov" lowercase.
- YAML code blocks stay byte-for-byte identical to the English, comments
  included: recipes are checked with `zprov validate`.
- In `sh`, `powershell` and `text` code blocks, and in the home page's
  `config` and `commands` values, translate only `# comments` that are
  prose, keeping their column alignment. Never translate commands.
- Program output (plan lines such as `1 ~ cli-tools install …`, prompts
  such as `Apply N changes? [y/N]`) stays in English.
- Keep every link destination as in English. Relative links stay relative,
  so they stay in the page's language; destinations starting with `/`
  (`/llms.txt`) are shared by every language.
- Headings that links point to keep their English id explicitly:
  `## Plataformas compatibles {#supported-platforms}`,
  `## Windows (expérimental) {#windows-experimental}`.
- A YAML front-matter value containing `: ` must be quoted.
- Keep the meaning exact: this is technical documentation. Don't add, drop
  or soften anything. Keep sentences short and direct, like the English.
- Only write the translation files you were asked for. Don't change any
  English file, and don't run git commands.

## Spanish (Mexico), `es-mx`

Mexican Spanish, addressing the reader as **tú**, in a clear, neutral
technical style. Use: "computadora", "laptop", "archivo", "aprovisionar",
"contraseña", "revisar" (check), "no está sincronizado" (out of sync),
"desviaciones" (drift), "una sandbox", "Llavero de macOS" (Keychain).
Interface names: Features "Funciones", Docs "Documentación", Recipes
"Recetas", Overview "Introducción", Install "Instalación", Quick start
"Inicio rápido".

## French (France), `fr`

French addressing the reader as **vous**, in clear technical French.
French typography: a space before `:` `;` `?` `!`, « guillemets » in prose,
no capitals on common words in headings. Use: "fichier", "modèle"
(template), "paquet" (package), "dépôt" (repository), "gestionnaire de mots
de passe", "un sandbox", "dérives" (drift), "établir le plan" (plan).
Interface names: Features "Fonctionnalités", Docs "Documentation", Recipes
"Recettes", Overview "Présentation", Install "Installation", Quick start
"Démarrage rapide", How it works "Fonctionnement".
