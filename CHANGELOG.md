# Changelog

## [1.31.1] - 2026-12-29
### Fixed
- `fl_mcp` started inside a repository works on the project its `flutterlocalisation.json` names,
  as `fl` does. In a workspace with several projects every tool asked which one was meant.
  `FL_PROJECT` still wins when it is set.

## [1.31.0] - 2026-12-29
### Added
- `fl retranslate <key> <key>` translates the named keys again whatever state they are in, in
  every language the repository ships or in the ones named with `--locale` (MCP: `retranslate`
  with `keys`). It used to take one `fl translate <key> --all` per key.
- `fl status` lists the project's languages the repository does not ship, with what is left in
  each. They were left out without a word: five languages read as finished while thousands of
  their texts were still in the source language.
- `fl status` says when the source has its own text for a platform and a language has no
  translation of that wording.
- `fl retranslate` of 20 values or more names the languages with no formal or informal style set.

### Fixed
- `fl languages` counts what is translated. "5548/5548 filled" included the rows that still hold
  the source text; those and the outdated ones are now shown beside the count. `--json` keeps
  `filled` and adds `translated`, `untranslated` and `outdated`.
- `fl status` run in a folder that shows no platform of the project counted 14 texts out of 5,548
  and said "this repository: " followed by nothing. It counts them all.
- The percentages of `fl status` are rounded down: 5,529 of 5,550 read as 100%.
- A row left for review because it equals its source says so instead of "no reason given".
- `fl import` tells the service which platform the repository is. A file of plain strings from a
  website was taken for a Flutter app's and its keys were in no file of the project.

## [1.30.6] - 2026-12-24
### Fixed
- `fl status` and `fl retranslate` no longer count a word the translator kept as it is ("Fitness",
  "Coach" in French) as not translated yet. Those rows were sent again on every run and came back
  the same.

## [1.30.5] - 2026-12-24
### Fixed
- `fl import` of a file over 1 MB no longer fails with "Request Entity Too Large": a String
  Catalog of 1,068,271 bytes was refused by the service's gateway, and the catalog had to be cut
  by hand. A file over 512 KB is now sent gzipped and unpacked by the service, which leaves room
  for about ten times as much. A file too large even so gets a message that says so.
- A translation that failed is listed with its key and language, where only an id was shown
  ("id 495911: AI response changed the symbols").

## [1.30.4] - 2026-12-24
### Fixed
- `fl pull --no-git` and `fl export` give every ARB file the same `@@last_modified` again as
  soon as one of them changes. Each file used to keep its own, and the app embeds the time of
  whichever file its folder lists first: an app update could keep showing a cached live update
  older than the strings it shipped with. Files left on different times are put on one by the
  next pull. Nothing is rewritten while nothing changed.
- The MCP server never sends an answer too long for an agent to read. A dry run of `retranslate`
  on a project of 63 languages listed 2,600 planned rows in 340,000 characters, and an import
  listed 1,650 keys the file lacks: the agent got "result exceeds maximum allowed tokens" and
  no answer. The longest lists are cut to fit, the counts stay whole, and the answer says what
  was left out.

## [1.30.3] - 2026-12-24
### Changed
- `fl show`, `fl edit` and `fl translate <key>` read only the key they work on. On a project of
  63 languages and 1,660 keys each of them downloaded 77 MB first (8 seconds or more); the read
  of one key takes a fraction of a second. A stem or a misspelt key still gets the whole project,
  so the lookup and its "did you mean" are unchanged.

### Fixed
- `fl edit` of a plural's forms on the source language says how many translations were written
  for the old text, as it did for a plain value.
- `fl retranslate` no longer lists en-GB, en-US and the like under "came back identical to the
  source" when they read like the source language: that is what they are meant to do. With
  `--include-variants` or `--locale en-GB` they are listed as before.

## [1.30.2] - 2026-12-24
### Fixed
- The regional variant holding its language's text is also left alone once a sync is on
  record: after the language was retranslated and the ARB repository pulled by hand, the next
  `fl sync` listed the variant's new text as "changed here since the last sync".

## [1.30.1] - 2026-12-24
### Fixed
- `fl sync` with an `arb_dir` that names the clone of the ARB repository (`arbs`) where the
  files sit in the flavor's folder (`arbs/Default`): the pull worked, then the generator was
  handed the clone, found no ARB file and left `l10n.yaml` pointing at it. Every command now
  reads such an `arb_dir` as the flavor's folder, so one `fl sync` pulls and regenerates.
- A pull or sync no longer stops over a regional variant (`pt-BR`, `de-AT`) whose file holds
  its language's text, which is what the ARB repository writes for a variant with no text of
  its own. It was listed as a text "the service does not have".

### Changed
- `fl edit` of the source text says where its regional variants stand: which have the new
  text too (`en-US, en-GB`) and which keep a wording of their own, now marked for review. The
  service gives the new text to every variant that read as the old one, whoever wrote it.

## [1.30.0] - 2026-12-24
### Added
- `fl` and `fl_mcp` tell the service, in one word, what started them: a coding agent
  (`claude-code`, `github-copilot`, `cursor`, ...), a build system (`azure-pipelines`,
  `github-actions`, ...), a `terminal` or a `script`. It rides at the end of the user agent
  (`fl/1.30.0 (dart 3.13.1; macos; via claude-code)`). `FL_NO_RUN_BY=1` sends nothing.

## [1.29.2] - 2026-12-23
### Changed
- The agent skill says when `--discard-local` and `--confirm-language` may be used: only when
  the user says so. It used to offer `--discard-local` as the plain way past a refused pull.
- `fl pull`, `fl export` and the MCP `pull_arbs` find unsent work with one shared check, and a
  test holds every `fl` option to an MCP counterpart or a stated reason.

## [1.29.1] - 2026-12-23
### Added
- MCP `import_arb` takes `confirm_language`, the answer to the service refusing a source file
  that reads as another language.
- The guidance `fl guard` writes for coding agents says what a refused pull or import means:
  adopt the unsent texts, never discard them or confirm a language without the maintainer.
  Run `fl guard` again to refresh it.

## [1.29.0] - 2026-12-23
### Added
- **A sync no longer drops texts the service never received.** `fl pull`, `fl sync` and
  `fl export` write every ARB from the service. A translation typed into `app_en.arb` and not
  imported yet, or a text reworded in a file after the last sync, was replaced without a word:
  importing the source file, syncing, and only then importing the translation file lost the
  translations. They now stop, name each text and why, and offer the two ways on:
  `--adopt` imports those texts as their language and then syncs, `--discard-local` takes the
  service copy. `fl sync` gains `--adopt`. A text changed on the service and untouched in the
  file is still taken. On a build agent (`CI`, `TF_BUILD`) the texts are named as a warning and
  the build goes on with the service copy.
- The CLI keeps what the last sync wrote in `.dart_tool/flutterlocalisation/pulled.json`
  (not committed) to tell a text edited here from one edited on the service.
- `fl import --confirm-language`: the service now refuses a file sent as the source language
  when it reads as another one (an English file imported as the German source with
  `--overwrite` replaced every source text). The flag says the language named is right.
- An import says when the service read the file as another language than the one it was
  imported as, and names source texts that sit unchanged in a translation and read as that
  translation's language (`--json`: `language_mismatch`, `source_in_other_language`).

## [1.28.3] - 2026-12-14
### Changed
- A plain `fl import` of the source file names the keys the service holds and the file no longer
  has. They used to stay on the service unnoticed, and `fl export` wrote them back into every
  translation file; `--prune` deletes them.

## [1.28.2] - 2026-12-12
### Fixed
- `fl import messages.arb` on a large Angular app failed with "Request Entity Too Large": the
  source locations of each message pushed a 3,500 message extraction over the gateway's 1 MB.
  They are left out of the upload; the service only needs to see that the file has them.
- `fl diff` on an Angular or ngx-translate file the service cannot write said only "Some strings
  have no Angular equivalent."; it now names each string and why.
- `fl add` and `fl edit` on an Angular project write `{$name}` as the placeholder `{name}`.
  Kept as typed, the service stored a literal brace and then refused to export the language.

## [1.28.1] - 2026-12-08
### Added
- **Values the translator left for a person are shown.** The service marks some answers for
  review with a reason (a text made only of placeholders kept in the source's order, an answer
  equal to its source). `fl show <key>` prints "needs review: <reason>" under the locale,
  `fl status` counts them per locale and lists them, `fl status --json` carries
  `needs_review_count` and `needs_review` (key, locale, reason), and `fl import --translate`,
  `fl retranslate` and `fl add --translate` end with the rows of their keys left for review.
  A row only outdated by a new base text keeps its own "outdated" mark.
- `fl edit` on a plural prints the warnings the service answers with, such as a plural form
  the language uses that the value lacks.

## [1.28.0] - 2026-12-08
### Added
- **`fl projects create <name>`** makes a project from the terminal:
  `fl projects create "My app" --platform flutter --languages en,fr,nb`
  (`--base-language` when the base is not the first language). It prints the new id, and run
  inside an app whose `flutterlocalisation.json` names no project yet it writes the id there
  (`--write-config` to point a config at it anyway, `--no-write-config` to leave it alone).
  The token needs the projects:create scope, switched on per key on the API keys page; a
  service from before that says to create the project in the dashboard instead.
- **`fl import --translate` shows how far it is.** done/total, the time left and, when the
  service reports them, each language: one line written over at a terminal, a line every
  15 seconds and whenever a language finishes in a CI log. At the end it says how each
  language stands on the imported keys (`fr 645/645, de 640/645 (5 left)`).
- **An interrupted `fl import --translate` picks up where it was.** The service keeps
  translating when the command is stopped; the same command again follows that job instead
  of importing the file again and queueing the same rows a second time. A job the service
  calls stalled (a worker restart) is resumed with the rows it had not done, and one that
  stops moving is left with what it translated kept.
### Changed
- **One language, one code.** A new language typed with an old code is added under the one
  Flutter, iOS and Android read: `no` as `nb`, `iw` as `he`, `in` as `id`, `tl` as `fil`,
  `ji` as `yi`, and `zh-TW`, `zh-HK` as `zh-Hant`, `zh-CN` as `zh-Hans`. A language the
  project already holds under the other code is not added again, `--locale nb` finds a
  project's `no`, and `app_no.arb` imports into it. `fl status` and `fl languages` warn when
  a project holds one language under two codes or an old code, and say which to keep.
  Nothing is renamed: a project's `no` stays `no`, and an app that ships `app_no.arb` keeps
  that file when the service holds the language as `nb`.
### Fixed
- **`fl edit --value` takes ICU plurals and selects.** A translation of
  `{days, plural, =1{... {period, select, week{week} ...}} other{...}}` was refused with
  "must keep {period}", since the check looked for the text `{period}`. The value is now
  parsed as an ICU message (arguments, nested plural, select and selectordinal, `#`, text
  quoted with apostrophes) and compared with the base text's arguments and structure: an
  argument dropped or added, a select turned into a plain argument, a select case the base
  does not have, a plural without `other` and unbalanced braces are refused with what is
  wrong and where. A plural's cases are the target language's own.
- **A refused token says which one.** A revoked or expired token printed "Invalid API
  token." with a general hint. The error now names where the token came from
  (`credentials.json` from `fl login`, `$FL_API_TOKEN`, the `token_file` of
  `flutterlocalisation.json`, `--token`) with its first characters as the API keys page
  lists them, where to create a new one, and how to replace it there; `fl_mcp` says the same
  in the tool result.

## [1.27.4] - 2026-11-29
### Added
- **A project several apps share: a key another platform already has.** `fl diff` says which
  of a catalog's new keys the service already holds for another platform, with the text it has
  there. When the texts differ, `fl import` keeps the file's text as this platform's own
  (`fl show <key>`), the other platform keeps its text, and the command names the keys. Before,
  the file's text was skipped and the next `fl pull` wrote the other app's text into the file.
  Needs the service's side of it, live since 2026-11-29.
- `fl retranslate --dry-run` lists each value it would send, grouped by key, so a value that
  reads like the source on purpose ("OK", "Video", a name) can be marked checked or locked
  first.
- `fl add <key> "<text>"`: the text may follow the key, as it does in `fl edit --target`.
### Fixed
- `fl add` without a text answered "Option value is mandatory" above the whole help; it now
  says which text is missing and shows the command.
- An import that keeps another platform's key no longer counts it among the new keys still to
  translate.
### On the service
- `fl import --translate` of a String Catalog with one new key sent every en-US row of the
  project to the translator (493 on one project), and every "OK" and "Video" again at each
  import. It now sends the new keys and the seeds of earlier imports only; text the file itself
  brought for a language is left as written.
- The translator no longer writes a form for zero the source does not have, follows the words
  the project already uses for a term ("forfait" for a plan, where the other strings say so),
  and an import counts a key once instead of once per language.

## [1.27.3] - 2026-11-28
### Added
- **ngx-translate: apps on the messageformat compiler.** A project whose source file writes
  `Hello {name}` (ngx-translate-messageformat-compiler) is read as ICU messages: nothing is
  refused for its single braces, and the files come back with `{name}`, not `{{name}}`. The
  service decides from the source file on import; nothing to configure.
- **ngx-translate: more of a real file is translated.** A path inside a parameter
  (`{{ user.name }}`, `{{ params[0].value }}`), a brace that is plain text (`${code}`) and a
  plural or select in the middle of a sentence are imported and written back as they were.
  Still kept in the file untouched: an expression (`{{ n | number }}`) and a plural with
  `{{ }}` inside it.
- A translation folder with sub-folders of its own (`i18n/admin/en.json`, a Transloco scope) is
  named on `fl pull`, with the command that gives it its own flavor and config.
- `ng add @flutterlocalisation/angular` in a workspace with several apps: each app keeps its
  files in its own folder, the scripts name the project (`ng extract-i18n admin`), and a second
  app gets its own scripts (`i18n:push:shop`) and config file.
### Fixed
- `fl init --config <file>` writes the file it names. It wrote `flutterlocalisation.json`
  whatever the option said, over the config of another folder.
- With several apps in `angular.json`, `fl pull` lists the languages under the app whose
  extraction writes to the folder it pulled, not under the first app.
- ngx-translate: a key new to a language file is placed where the source language's file has
  it, and a file that nests a key under empty names (`"Loading": {"": {"": ...}}`) keeps them.

## [1.27.2] - 2026-11-28
### Fixed
- **ngx-translate: `fl pull` no longer deletes what the service cannot hold.** A string the
  import refuses (`{{ user.name }}`, a literal brace), an array or a number, and `$schema`
  stay in `<locale>.json` exactly as they were. They used to stop the pull as "keys the
  service does not have yet", and `fl pull --adopt` then rewrote the file without them, so
  the app showed the key. After `--adopt`, a string the service did not take is kept too.
- **ngx-translate: a new language file takes the shape of the base file.** Beside a nested
  `en.json`, `fr.json` was written flat. A file that mixes `"a.b": ".."` with objects keeps
  each key where it was, instead of nesting them all.
- A JSON with an array or a number is read as an ngx-translate file, and the import names
  each value it left out. It was sent as an ARB and failed with a database error.
- `fl import` says "Imported 19 of 22 key(s)" when the service left some out, not
  "Imported 22".
- Angular: `fl pull` no longer asks, on every run, to import a message whose id is Angular's
  hash (the plural inside a sentence), which the service never takes.
- `ng add @flutterlocalisation/angular` adds `@angular/localize` to `devDependencies`, where
  Angular's own `ng add` puts it, and keeps the comments of `tsconfig.app.json`.

## [1.27.1] - 2026-11-28
### Fixed
- The MCP tool `add_language`, run in a repository that keeps to some of the project's
  languages, lists the new language under `locales` as `fl languages add` does. In 1.27.0 only
  the command did, so a language added through the MCP server got no file on the next pull.
- The MCP server says in a tool's result, once, which platforms and languages it took this
  repository to hold (`repository_notice`). It only wrote that to stderr, which an agent
  does not read.

## [1.27.0] - 2026-11-28
### Added
- **`locales` in `flutterlocalisation.json`**: the languages a repository ships, when the
  project's apps do not ship the same ones. `fl pull`, `fl export`, `fl status` and a
  `fl retranslate` with no `--locale` keep to them. Without it, a repository of a project
  with several platforms that already has translated files keeps to the languages it has a
  file for and says which it left out: a website in French no longer gets seven files of
  untranslated text because the iPhone app of the same project ships nine languages, and no
  longer pays to translate them. `fl languages add` lists the new language there, and
  `fl languages list` marks the ones the repository does not ship.
- `fl retranslate` prints each value it wrote beside its source (`written` in `--json`), so
  a run can be read without exporting the files.
### Changed
- `fl import --prune` names every key it deleted instead of the first ten, and says which
  keys the service kept because they were added in the last 24 hours: a checkout that has
  not received another one's new keys yet no longer deletes them.
### Fixed
- `fl edit` takes a placeholder written the way Angular's files write it, `{$INTERPOLATION}`:
  a value copied out of `messages.fr.arb` was refused for not keeping `{INTERPOLATION}`.

## [1.26.2] - 2026-11-27
### Fixed
- `fl import --dry-run` no longer asks for `--overwrite` for a target that still holds the
  source text and that nobody checked: it says the import replaces it, as the server does.
- One `fl` command reads the project once instead of up to three times.

## [1.26.1] - 2026-11-26
### Changed
- Device targets take the names Xcode writes (`ios/iphone`, `ios/ipad`, `ios/ipod`,
  `ios/mac`, `ios/applewatch`, `ios/applevision`, `ios/appletv`, `ios/other`), so a text
  for Apple Watch, Apple Vision or Apple TV reaches the app, and iPod touch can have one.
- The `@flutterlocalisation/angular` README says what a project shared with iOS or Flutter
  apps sends an Angular app.

## [1.26.0] - 2026-11-26
### Added
- **`fl` and `fl_mcp` keep themselves up to date.** A copy installed with
  `dart pub global activate` looks at pub.dev when it starts; when a newer version is out it
  installs it and runs it in its place, on the same input and output. An MCP server opened
  again after a release runs the release, with no `fl upgrade` and no restart of the editor.
  It looks at most every 10 minutes while current and never waits more than 3 seconds for
  pub.dev. A checkout, a compiled binary, the npm package and CI runs are left alone, and
  `FL_NO_AUTO_UPDATE=1` turns it off. A process already running keeps its version until it
  is started again.

## [1.25.5] - 2026-11-26
### Added
- **`fl show <key>`** prints one key: its text in every locale with its flags, each target
  text (`ios`, `ios/iphone`, `flutter`, ...) with "to check" and "outdated", the key's
  platforms and max lengths. `--json` gives the same as data. The MCP server has the same as
  `show_string`. Until now reading a key meant the dashboard or the exported files.

## [1.25.4] - 2026-11-26
### Fixed
- **Named String Catalog tables on Windows.** A folder of `xcstrings_catalogs` built its
  `Localizable.xcstrings` and `InfoPlist.xcstrings` paths with `/`, so on Windows they came out
  as `App\Resources/Localizable.xcstrings` and `fl export --dry-run` and `fl pull` showed them
  that way. Every catalog path is now built and compared with the separator of the OS, and
  `fl init` writes the entries of `xcstrings_catalogs` with `/` on every OS, so the config
  reads the same wherever it is checked out.

## [1.25.3] - 2026-11-26
### Fixed
- **`fl status` and `fl retranslate` count only the keys this repository ships.** In a
  repository holding some of the project's platforms, a key whose `platforms` name none of
  them belongs to another repository: the iOS app of a project shared with an Angular website
  no longer reports thousands of website keys as not translated, and `fl retranslate` no
  longer sends them. A key with no platforms ships everywhere and still counts. The MCP tools
  `list_status` and `retranslate` do the same. A single-platform project is unchanged.

## [1.25.2] - 2026-11-26
### Added
- **Platforms per repository.** `flutterlocalisation.json` takes `"platforms": ["ios"]`, the
  platforms of the project this repository holds. A project that ships a website and an
  iPhone app from two repositories no longer writes String Catalogs into the website or
  `messages.<locale>.arb` into the app: `fl pull`, `fl export`, `fl diff`, `fl status`,
  `fl sync`, `fl doctor`, the platform `fl import` picks for an ARB, and the MCP tools
  `pull_arbs`, `import_arb` and `check_l10n_setup` touch only the files of those platforms.
  Without it, a single-platform project is unchanged; a project with several takes what the
  repository shows (`pubspec.yaml` with Flutter, an `.xcodeproj` or `.xcstrings`,
  `angular.json` with `@angular/localize`, ngx-translate), says once which ones and how to pin
  them, and writes nothing when the repository shows none of them. A pin naming only platforms
  the project does not ship writes nothing either, with a sentence. `fl status` names the
  repository's platforms beside the project's (`repo_platforms` in `--json`).
- **`fl init`** on a project with several platforms asks which ones this repository holds
  (`-y` takes what it shows, `--platforms` answers), writes `platforms`, and asks only for the
  folders of those platforms: an iOS repository with several catalogs gets
  `xcstrings_catalogs` and no `angular_dir`.

## [1.25.1] - 2026-11-26
### Added
- **Named String Catalog tables.** `xcstrings_catalogs` also takes the path of any
  `.xcstrings` file, such as `"App/Posts/Posts.xcstrings"` for the strings Swift reads with
  `tableName: "Posts"`, beside the target folders it already took. A table's keys join the
  service's one flat key set like a target's, and `fl pull` and `fl export` write each file
  back with only the keys it declares, in Xcode's formatting. `InfoPlist.xcstrings` and
  `AppShortcuts.xcstrings` still go beside the first folder of the list, which is no longer
  a table even when one is listed first; listing either of them is refused with a sentence.
- **A key declared in several catalogs** with the same text everywhere is one key on the
  service, written back to every file that declares it, and a language only one of them
  translates is kept. With a different text in two files (in any language, or a plural
  against a plain string), `fl pull`, `fl pull --adopt`, `fl export`, `fl import` of a listed
  catalog, `fl diff` and the MCP `pull_arbs` and `import_arb` tools stop before anything is
  sent or written and name each key, its files and the languages that differ.
  `--discard-local` still takes the service's text into every file.
- **`fl diff`** compares String Catalogs: with no file, every catalog of
  `xcstrings_catalogs`; with one, that catalog. Per file: the keys new to the service, those
  whose text differs (with the languages), the same; then the service keys no file declares.
- **`fl status`** lists each catalog of `xcstrings_catalogs` with its key count and the keys
  the service does not have yet, and warns about a key with two texts.
- **`fl init`** on an iOS app with two or more catalogs offers to write them all in
  `xcstrings_catalogs` (the folder holding `InfoPlist.xcstrings` first), which `--yes` takes.
- `fl pull --dry-run` lists, per catalog file, the keys it would write.

### Changed
- `fl import` of a named table listed in `xcstrings_catalogs` sends it as
  `Localizable.xcstrings`, the table its keys live in on the service.

## [1.25.0] - 2026-11-26
### Added
- **Platform text.** A key keeps one meaning and can have a text of its own on one target:
  a platform (`flutter`, `ios`, `angular`, `ngx`) or an Apple device of `ios` (`ios/iphone`,
  `ios/ipad`, `ios/mac`, `ios/watch`, `ios/vision`, `ios/tv`, `ios/other`). `fl edit <key>
  --target ios --value "..."` writes it for one locale, `--target ios --clear` removes it, and
  a target without one gets the full text as before. A text that drops a placeholder of the
  full text is refused; one over the target's max length is written and said to be over.
- **`--platforms ios,angular` and `--max-length ios=40`** on `fl add` and `fl edit`: the
  platforms a key ships to (`all` puts it back on every platform) and the longest text a
  target takes (`0` removes a limit). A platform the project does not ship is refused.
- **`fl shorten [--target ios] [--locale fr] [keys...]`** asks the service for a text that
  fits the max length, written from the full text, for the keys named or every key over the
  limit, then says which ones still do not fit. Without `--target`, the one target the keys
  have a limit for.
- **`fl translate <key> --target ios` and `fl retranslate --target ios`** translate a
  target's text from the base language's, where a locale is missing it or it is outdated.
- **`fl status`** counts, per locale, the platform texts to check (the full text or the base
  text changed since) and the texts over each target's limit, and names the command for each.
- The MCP `edit_string` and `add_string` tools take `target`, `platforms` and `max_length`
  (an empty `value` with a `target` removes that text; `edit_string` no longer requires
  `value`), `translate_key` and `retranslate` take `target`, and a `shorten` tool does what
  `fl shorten` does.

### Changed
- `fl export`, `fl pull` written from the API, and `fl diff` of a Flutter ARB use the
  `flutter` text of each key and leave out the keys that do not ship to Flutter, so a key's
  own Flutter text is no longer reported as a difference.
- `fl import --prune` asks the service to prune: it deletes only the keys the file's
  platform ships, and a key that also ships to another platform only stops shipping to this
  one. The answer names both. A dry run says the same, and against a service from before
  1.25 the keys are deleted from here as before.
- `fl edit <key> --target ios "..."` takes the text as a second argument, like `--value`.
- The MCP `edit_string` tool no longer requires `locale` (the base language when omitted),
  so a change of `platforms` or `max_length` alone needs none.

### Fixed
- `fl shorten` with keys named counted a key whose text already fit as shortened; it now
  counts the texts the service wrote and says how many already fit.
- `fl_mcp` read the service address from `$FL_BASE_URL` only; it now falls back to
  `base_url` in flutterlocalisation.json, as `fl` does.

A service that does not answer with platform texts yet works exactly as before: the new
flags and the `shorten` tool are refused there with a sentence, and nothing is written.

## [1.24.1] - 2026-11-26
### Fixed
- **`fl add --translate` with a key that may not translate** said only that the token lacks
  the scope, although the key had been created: a second try then failed on "already
  exists". It now says the key was added and not translated, repeats the service's reason
  (which names where a workspace owner or manager switches the scope on) and gives the two
  ways to finish: `fl translate <key> --all` or `fl edit <key> --locale <code> --value`.
- **`fl languages add <code> --auto-translate` refused by the service** ended on
  "Added 0/1 locale(s)." with no reason. The reason is printed with the locale, and a
  refusal that holds for every locale (a missing scope) stops the run after the first one.
- A scope refusal is no longer followed by "Hint: your token may lack the required scope,
  or the plan limit was reached": the message already says which scope and where to get it.

## [1.24.0] - 2026-11-22
### Added
- **ngx-translate apps.** A project can ship ngx-translate (or Transloco): one `<locale>.json`
  per language, keys flat or nested, `{{ name }}` placeholders. `fl init` asks for the folder
  (an existing `src/assets/i18n` or `public/i18n`, else `src/assets/i18n`) and writes it as
  `angular_dir`, and says so when an app uses ngx-translate but its project does not.
  `fl pull` and `fl export` write every language, the base included, from the API, and keep a
  nested file nested. Keys only the base file holds stop the pull like a Flutter template's;
  `fl pull --adopt` imports them first. `fl import fr.json` (or `frx_fr.json`) takes the
  language from the file name, else `--language`, else the base language. `fl doctor` does
  not ask an ngx-translate app for `@angular/localize`. The MCP `pull_arbs`, `import_arb` and
  `check_l10n_setup` tools do the same.
- **`fl diff <file>`** compares a translation file (Flutter or Angular ARB, ngx-translate json)
  with what the service holds for the same language: keys only the file has, keys whose text
  differs (both texts shown), keys only the service has. It changes nothing; `--json` lists
  every key.
- **`fl import --dry-run` says key by key what it would do**: how many keys it would add, how
  many differ (kept, or overwritten with `--overwrite`), how many are already the same, and
  which keys the service has that the file no longer does. The MCP `import_arb` preview
  carries the same lists.
- **`fl import --prune`** (the source file only) deletes, after the import, the keys the
  service has and the file no longer does; a translated file is refused. MCP: `prune`.
- **`token_file` in flutterlocalisation.json** names a file holding the project's token
  (`~` allowed), read after `--token` and `$FL_API_TOKEN` and before `fl login`'s token, so a
  repository tied to one workspace works on a machine logged in to another. `fl init
  --token-file` writes it. `fl_mcp` reads it too.

### Changed
- `fl export` and `fl pull` write an Angular `messages.<locale>.arb` in the order of the
  `messages.arb` beside it, new ids after, so an export no longer re-sorts the whole file.
- `fl delete` asks before deleting when run at a terminal (`--yes` skips the question);
  scripts and `--json` runs are not asked.
- `fl status` calls a value still holding the source text "not translated yet" instead of
  "same as source".
- The help names Angular and iOS beside Flutter, and marks the Flutter-only steps.

## [1.23.1] - 2026-11-22
### Changed
- Every request says how this copy was installed (`X-FL-Install: pub` or `npm`), so an update
  notice or a forced update from the service names the command that updates it:
  `npm install --save-dev @flutterlocalisation/cli@latest` for the npm package,
  `dart pub global activate flutter_localisation_cli` otherwise.

## [1.23.0] - 2026-11-22
### Added
- **Angular apps, the official way.** A project can ship Angular (`@angular/localize`, an
  `@@id` on every message, `ng extract-i18n --format=arb`). `fl init` asks for the locale
  folder (from `extract-i18n`'s `outputPath`, else `src/locale`) and writes `angular_dir`.
  `fl pull` and `fl export` write one `messages.<locale>.arb` per language from the API and
  list each locale under `i18n.locales` in `angular.json`; `messages.arb` stays the
  extraction's. New strings in `messages.arb` are named by `fl pull` and imported by
  `fl pull --adopt`; `fl import messages.arb` sends the extraction whatever its `@@locale`
  says. `fl doctor` checks the Angular setup: `@angular/localize`, ARB extraction, messages
  without an `@@id`, a plural inside a sentence, locale files `angular.json` does not list.
  The MCP `pull_arbs`, `import_arb` and `check_l10n_setup` tools do the same.
- **npm packages.** `@flutterlocalisation/cli` runs `fl` and `fl_mcp` as native binaries
  (one optional package per OS and CPU, no Dart needed), and `ng add
  @flutterlocalisation/angular` sets up `@angular/localize`, ARB extraction into `src/locale`,
  the CLI and the `i18n:extract`, `i18n:push` and `i18n:pull` scripts. `fl upgrade` and the
  update notice name the npm command for a copy npm installed.
### Changed
- Platforms are a typed `AppPlatform` (`flutter`, `ios`, `angular`); `ProjectData.platforms`
  and `ProjectSummary.platforms` are `List<AppPlatform>`, and JSON output still names them
  `"flutter"`, `"ios"`, `"angular"`.

## [1.22.1] - 2026-11-18
### Fixed
- `fl pull --adopt` in an app with several catalogs sent every string of every target, which a
  large app's upload limit refused ("Request Entity Too Large"). It sends the new keys only.

## [1.22.0] - 2026-11-18
### Added
- **iOS apps with a String Catalog per target.** `"xcstrings_catalogs": ["App", "Widgets"]` in
  `flutterlocalisation.json` lists the folders that each hold a `Localizable.xcstrings`.
  `fl pull` and `fl export` write into each catalog the keys it declares, in Xcode's
  formatting; `fl pull --adopt` imports the new keys of all of them in one request. Keys of the
  service that no catalog declares are named. A folder written
  `{"dir": "Mac", "infoplist_prefix": "mac."}` gets an `InfoPlist.xcstrings` of its own from
  the keys under that prefix.
- **`AppShortcuts.xcstrings`.** App Shortcut phrases (`Open ${applicationName}`) are written to
  their own catalog, with the app name token as written. In `Localizable.xcstrings` Xcode did
  not read them, and the token came out as `$%@`.

## [1.21.0] - 2026-11-17
### Added
- **iOS permission alerts from translation keys.** `"ios_permission_keys"` in
  `flutterlocalisation.json` maps an Info.plist key to the translation key that holds its
  sentence (`"NSCameraUsageDescription": "iosCameraUsage"`). `fl native` then writes the
  `InfoPlist.strings` of every language from the ARBs, with no `InfoPlist.copy.json` to keep
  by hand, and `fl sync` ends with `fl native`. A language with no text for a key stops the
  command and is named.

### Fixed
- `fl native` found no ARBs to read the locales from when `arb_dir` was not one of the usual
  folders and the generated Dart was absent.

## [1.20.0] - 2026-11-17
### Added
- **`fl retranslate --changed`.** When the base text of a key is reworded, the translations in
  the other languages still say what the old text said. The service marks them, `fl edit` says
  how many it left behind, `fl status` counts them per locale, and `fl retranslate --changed`
  translates them again in one pass. Until now this took one `fl translate <key> --all` per
  reworded key. Without the flag `fl retranslate` leaves them alone, as before, and says how
  many there are. The MCP `retranslate` tool takes `changed` too.
- **One instruction for every language.** `fl style set --all --instructions "Never use a dash."`
  tells the translator once, for every language of the project and those added later; a
  language's own style adds to it. `fl style clear --all` removes it, `fl style list` shows it,
  and the dashboard has the same box under Glossary & voice. MCP: `language_style` with
  `all: true`.

### Changed
- **The update notice is printed once a day**, where it followed every command and buried the
  output of each one. A build (`CI` or `TF_BUILD` set) still gets it on every run, and so does
  a notice that carries a reason.
- `fl style`, `fl languages` and `fl glossary` on their own list what is there, where they
  answered "Missing subcommand".

## [1.19.1] - 2026-11-14
### Added
- **Azure Repos.** A project can now be linked to an Azure DevOps repository in the dashboard, and
  `fl repo` names it (`azure_devops`). `fl pull` and `fl clone` recognise every spelling of an
  Azure Repos URL as the same repository: the web URL, the https clone URL with the organisation
  as user, the SSH form and the older `visualstudio.com` host. A refused https clone is retried
  over SSH, as for the other providers.

## [1.19.0] - 2026-11-13
### Added
- **Update notices.** Every request now names the client and its version (`fl/1.19.0`,
  `fl_mcp/1.19.0`), and the service answers with the latest published one. When a newer version
  exists, `fl` says so in one line on stderr after the command's own output; the command and its
  exit code are not affected, and `--json` output stays clean. `fl_mcp` puts the same line in a
  tool result, once per session, for the agent to pass on. `FL_NO_UPDATE_NOTICE=1` turns it off.
- **A withdrawn version is refused.** When a release turns out to do harm the service can stop
  accepting it: the command exits 1 with the reason and the command that updates it.
- `fl upgrade` installs the latest published version; `fl --version` prints the one in use.
- The dashboard shows, beside each API key, which CLI version last used it.

## [1.18.1] - 2026-11-13
### Fixed
- **`fl pull` no longer runs git in the app's own repository.** With no repository linked to the
  project and the ARBs committed inside the app, `pull` took the app's checkout for the ARB
  mirror: it reset it onto its upstream branch, printed "Synced", and left the ARBs as they were
  committed, so a build shipped the strings from git and not the ones in the service. On a build
  agent with a detached HEAD the reset could also move the checkout to the default branch. Git
  is now used only for a clone of the repository the project is linked to; anything else is
  written from the API. The MCP tool `pull_arbs` had the same fault and the same fix.
- A request that never gets an answer fails after 150 seconds with a message, instead of holding
  the command (and a CI job) forever. `FL_HTTP_TIMEOUT` sets the limit in seconds.
- `HTTPS_PROXY`, `HTTP_PROXY` and `NO_PROXY` are honoured, so the CLI works on a build agent
  behind a company proxy.
- A proxy or login page answering with HTML in place of the API is reported as that, not as a
  Dart stack trace.
- `fl --json pull` prints only the JSON object on stdout; the progress lines go to stderr.
### Changed
- `fl pull` and `fl export` download the project once, not twice.
### Added
- README: "In a CI pipeline", with Azure Pipelines, GitHub Actions and GitLab CI steps.

## [1.18.0] - 2026-11-13
### Added
- **GitHub Copilot support in `fl guard`.** It now also writes a `preToolUse` hook
  (`.github/hooks/fl-guard.json`, with an sh and a PowerShell script) that makes the Copilot
  CLI and the Copilot cloud agent refuse an edit, a new file or a patch inside the ARB folder,
  the generated l10n folder and `lib/generated_translation_methods.dart`, and the guidance
  block goes into `.github/copilot-instructions.md` beside `AGENTS.md` and `CLAUDE.md`. The
  hook needs nothing installed and lets the edit through if it fails itself.
- README: `fl_mcp` setup for the Copilot CLI (`copilot mcp add`) and a token-free `.mcp.json`
  for a team; the agent skill installs for Copilot with `-a github-copilot`.
### Fixed
- `fl guard` wrote the `arb_dir` of `flutterlocalisation.json` into `.claude/settings.json` as
  the absolute path of the machine it ran on. Claude Code reads such a rule from the project
  root, so the ARB folder was not protected unless `l10n.yaml` named it too. The rule is now
  relative to the project, and the old one is removed on the next run.
- `fl guard` no longer writes `Write(path)` rules, which Claude Code reports as unmatched on
  every start. The `Edit(path)` rule already covers new files. Old ones are removed.
### Changed
- The `fl init` question and the command help name both agents.

## [1.17.6] - 2026-11-13
### Added
- `FL_INTERACTIVE=1` makes `fl init` ask its questions when stdin is a pipe, so a script can
  feed the answers line by line.
### Fixed
- On Windows, `fl sync` and `fl init` in a gen-l10n app without Flutter on the PATH say so and
  succeed, as on macOS and Linux, instead of failing on the shell's "not recognized" error.

## [1.17.5] - 2026-11-13
### Fixed
- `fl pull --adopt` and `fl init` translate a key that was added to the base ARB only. 1.17.4
  asked the server to translate only when a language had no local file at all, so with a
  file per language the new key kept the base text everywhere, without a word.
- On Windows: the generator folder and the files `fl doctor` names use forward slashes (the
  folder ends up in the shared `l10n.yaml`), and `fl pull` recognises a `file://C:\dir`
  remote as the linked repository. The test suite now runs on Windows and macOS in CI.

## [1.17.4] - 2026-11-13
### Fixed
- `fl init`, `fl pull --adopt` and the MCP `pull_arbs` with `adopt` no longer stop on a token
  without the Translate scope. The strings are imported, and the output names the locales
  that still hold the base text and says to run `fl retranslate` with a token that has the
  scope.
- Adopting local keys also imports the ARB of every other language found beside the template
  (`app_en.arb` next to `app_de.arb`) as that language, so existing translations are kept
  instead of being machine translated again. The server is asked to translate only when a
  language has no local file.
- `fl init` no longer prints the `fl pull --adopt` / `--discard-local` advice before asking
  whether to import the local keys. It names the file and the number of keys, then asks.
- `fl import` (and `fl sync <file>`, MCP `import_arb`) without `--language` reads the
  language of an ARB from its `@@locale`, else from its file name, instead of importing
  `app_en.arb` as the base language. A file in a language the project does not have is
  refused, with both fixes: `fl languages add <code>`, or `--language <base>`.
- `fl init` and `fl sync` end with `flutter gen-l10n` in an app that has an `l10n.yaml` and
  does not use the flutter_localisation package, instead of failing with "Could not find
  package `flutter_localisation`" on an app that was set up correctly.

## [1.17.3] - 2026-11-12
### Fixed
- `fl export` ends with the generator command the README documents
  (`dart run flutter_localisation <folder> <flavor>`, filled in from `arb_dir`) instead of
  `flutter pub run flutter_localisation:generate <flavor>`.

## [1.17.2] - 2026-11-12
### Fixed
- `fl pull` checks for a relinked repository before the local-only key guard. A clone of
  the old repository holds the old repository's keys, and the guard offered `--adopt`,
  which would have imported them.

## [1.17.1] - 2026-11-12
### Fixed
- `fl sync` and `fl init` codegen works with an absolute `arb_dir`: the generator gets the
  flavor folder and its parent split with `package:path`, and runs from the app root. When it
  fails, its own output is printed; the "add flutter_localisation" hint only shows when the
  pubspec lacks it, and a pubspec without `generate: true` gets a warning first.
- `fl clone` clones into the folder above `arb_dir` when that folder is a flavor name
  (`arbs/` for `arbs/Default`), matching the repo's one-folder-per-flavor layout, instead of
  ending up with `arbs/Default/Default`. A refused https clone on github.com, gitlab.com or
  bitbucket.org is retried over SSH.
- `fl edit` without `--locale` edits the base language. A missing mandatory option on any
  command prints the usage and exits 64 instead of a stack trace.
- `fl init` always stores the flavor in `flutterlocalisation.json`. Flavor resolution goes
  `--flavor`, the config's `flavor`, the last folder of `arb_dir` when it names a flavor, then
  the only flavor, so adding a second flavor in the dashboard no longer breaks every command.
- `fl pull` stops when the clone's origin is not the repo the project is linked to (relinked
  in the dashboard), prints both and the `git remote set-url` that fixes it, with a
  `repo_mismatch` shape under `--json`. When `arb_dir` sits inside the app's own repo, `pull`
  writes from the API rather than resetting the app.

## [1.17.0] - 2026-11-11
### Added
- `fl doctor` and `check_l10n_setup` flag a project that still uses `intl_utils`, which is
  discontinued on pub.dev, and link the gen-l10n migration guide. The agent skill covers the
  migration too.

## [1.16.2] - 2026-11-11
### Added
- README: running `fl_mcp` next to `dart mcp-server`, and the order to use their tools in.
  The agent skill points to the Dart server for analysis and tests.

## [1.16.1] - 2026-11-11
### Added
- Agent skill `skills/flutter-localisation`, installed with
  `npx skills add tajaouart/flutter_localisation_cli --skill flutter-localisation`.

## [1.16.0] - 2026-11-11
### Added
- `fl doctor` warns when an app depends on `material_ui` but still passes the gen-l10n
  `localizationsDelegates` list: those are the `flutter_localizations` delegates, which
  `material_ui` widgets do not read, so they get no Material strings.

### Fixed
- `fl doctor` only counts `package:flutter_gen` in import and export lines, so a mention in a
  string or a comment no longer marks the project as needing a fix.

## [1.15.0] - 2026-11-11
### Added
- `fl doctor [--fix]` and the MCP tool `check_l10n_setup`: find and fix a gen-l10n setup current
  Flutter refuses (`synthetic-package: true`, a missing `generate: true`, imports of
  `package:flutter_gen/gen_l10n`) and report a missing `flutter_localizations` or `intl` dependency.

## [1.14.3] - 2026-11-01
### Changed
- `fl edit` sends a String Catalog value as typed (`%@`, `%1$lld`) and lets the service convert it,
  plural forms included, so the CLI, the dashboard and the API share one conversion.

## [1.14.2] - 2026-11-01
### Fixed
- `fl edit` on a String Catalog key takes the value as written in Xcode (`%@`, `%1$lld`) and stores
  it with the service's argument names, instead of refusing anything but `{arg1}`.
- `fl edit --description ""` clears the description. An empty value from a tool call is still
  ignored, so an agent filling unused arguments cannot wipe descriptions.

## [1.14.1] - 2026-11-01
### Fixed
- An import with `--overwrite` no longer says its keys still hold the base text in other locales;
  overwriting the base text leaves translations alone.

## [1.14.0] - 2026-11-01
### Changed
- **`fl import --translate` no longer waits on the request.** The server queues the translation
  and the CLI follows the job, printing how far it is. Large imports used to end on "Gateway
  Time-out" while the keys had in fact landed. Older servers keep the previous behaviour.
- **`fl languages add` adds every locale in one request** and follows the translation as a job
  with progress. 36 locales were 36 requests, eleven silent minutes with `--auto-translate`, and
  without it the API throttle refused everything past twenty. A single locale, and servers
  without the bulk endpoint, keep the per-locale call, now printed as each one lands.
- Strings that come back identical to the source (names, loanwords) are reported apart from real
  failures, with what to do about them.
- An import without `--translate` says when its new keys still hold the base text in other
  locales.
### Fixed
- `"project": 129` in `flutterlocalisation.json` is read as the project id instead of crashing
  with a cast error; a value of the wrong type names the field.
- `fl translate` no longer lists en-GB, en-US and the other variants of the base language as
  "came back identical to the source"; reading like the base is their correct translation.
- `fl export` no longer refuses to run because of the empty key Xcode extracts from `Text("")`.
- `fl languages add --auto-translate` no longer claims that keys added later are translated by
  themselves; they are translated by the import that adds them.

## [1.13.0] - 2026-10-27
### Added
- **Glossary.** `fl glossary list|add|remove|import|export|suggest|apply`. A term is kept as
  written in every locale (`--keep`, for brand names) or pinned to a translation per locale
  (`--as de=Schnipsel`). The backend sends the terms of each batch to the translator, refuses a
  translation that changes a kept term, and marks for review one that skips a pinned term.
  `apply` re-translates the strings that use glossary terms.
- **Language style.** `fl style list|set|clear`: formal or informal address per locale, plus
  instructions. Regional variants follow their language.
- **Locked keys.** `fl lock <key>` / `fl unlock <key>`: the key keeps the base text in every
  locale and is never sent for translation (Xcode's `shouldTranslate: false`).
- MCP tools `glossary`, `language_style` and `lock_keys`.

## [1.12.1] - 2026-10-26
### Changed
- Shorter package description and an `example/` for pub.dev.

## [1.12.0] - 2026-10-24
### Added
- `fl init`: first-run wizard. Stores the token if none is there, picks the project and flavor, prefills `arb_dir` from `l10n.yaml` and `xcstrings_dir` from an existing catalog or the iOS target, writes `flutterlocalisation.json`, pulls, regenerates the Dart, offers `fl guard` and `fl native`. `-y` and `--project/--flavor/--arb-dir/--xcstrings-dir` run it without a terminal.

## [1.11.1] - 2026-10-24
### Fixed
- `fl languages add` accepts codes glued into one argument (`"fr de es"`, `fr,de,es`) instead of forwarding the whole string and getting "is not a valid locale code" back.

## [1.11.0] - 2026-10-22
### Changed
- **`fl login` checks the token before saving it.** A token the API rejects
  is not written, so a stale credentials file can no longer sit there until
  the next command fails with a bare 401. `--no-verify` stores it anyway.
- A 401 now says where the rejected token came from (`--token`,
  `$FL_API_TOKEN` or the credentials file) and how to replace it.
- **Catalog keys by their stem.** `fl edit done_body` finds
  `done_body %@ %lld`; a stem shared by two keys is refused with both names,
  and an unknown key lists the closest matches. `fl delete` and
  `fl translate` resolve the same way.
- `fl edit --value` refuses a value that drops one of the key's placeholders
  (`{arg1}`, `{count}`...), naming them and the base value, instead of
  letting a format string go out without its argument.
- `fl projects` prints each flavor's id, in text and `--json`, so the id a
  direct export call needs is no longer hidden.

## [1.10.0] - 2026-10-22
### Added
- **Native iOS projects.** A project can ship Flutter, iOS or both (platforms
  are set in the dashboard). For a project that ships iOS, `fl pull` and
  `fl export` write `Localizable.xcstrings` (and `InfoPlist.xcstrings` when
  the project holds Info.plist keys) into `xcstrings_dir`, bytes as the backend
  serves them. `fl import` accepts an `.xcstrings`, with no `--language`: the
  catalog carries every locale. The local-only guard covers the catalog, the
  git mirror cleans `*.xcstrings`, `fl sync` skips codegen for an iOS-only
  project, and `fl projects` / `fl status` show the platforms. The MCP
  `import_arb` and `pull_arbs` tools do the same.
- New config key `xcstrings_dir` in `flutterlocalisation.json`.

## [1.9.0] - 2026-10-18
### Fixed
- **`fl import` reports what was written, not how many keys the file had.**
  Importing a locale's translations after `fl languages add` printed
  "Imported 191 key(s)" while every key was skipped, because each row already
  held the seeded base text. The backend now replaces those stand-in rows in a
  single-locale import, and the CLI prints written / skipped / identical
  counts from the server, with the skipped keys and the `--overwrite` remedy.
  Older backends keep the old wording.
- **Placeholder types come from the base language.** A translated ARB has no
  `@key` metadata, so its placeholders were stored and exported as `String`
  while the template said `int`, and `flutter gen-l10n` refused the build.
  `fl export`/`fl pull` (API path) now type every translated locale's
  placeholders as the base types them.
- **"Project not found" names the workspace the token searched**, and says a
  token only reaches the workspace it was created in.

### Changed
- **Variants of the base language are not "untranslated" when they match it.**
  `fl status` counts `en-GB` / `en-US` rows identical to `en` as done and
  labels the locale `(variant of en)`; `fl retranslate` skips them unless the
  locale is named or `--include-variants` is passed (`include_variants` on the
  MCP tool). Values with no words in them (`{count}`, `100%`) are never
  flagged.

## [1.8.0] - 2026-10-15
### Fixed
- **`arb_dir` in `flutterlocalisation.json` is relative to that file, not to
  the shell's working directory.** Running `fl pull` from a subfolder (or from
  an IDE task whose cwd is not the repo root) wrote the ARBs next to wherever
  the shell happened to be. An absolute `arb_dir` is left as is.

### Changed
- **`fl pull` is a sync, not a `git pull`.** The ARB directory is generated
  output the backend owns, so there is never a local contribution to
  reconcile — but the old command ran `git pull --rebase` inside it, and that
  made every bit of local state a blocker. An edited `app_en.arb` (which is
  exactly what the documented import flow tells you to create) stopped the
  pull with *"cannot pull with rebase: You have unstaged changes"*; a stale
  local commit turned it into a 36-file rebase conflict. Both ended with a
  user hand-running git inside a directory they are told never to hand-edit.
  `fl pull` now fetches and hard-resets onto the upstream branch, so neither
  can block it, and parks anything it discards under `refs/fl/pre-sync/<stamp>`
  — printed, so "it threw away my edit" always has an answer.
- **`fl pull` falls back to the API when git cannot deliver.** The clone is
  authenticated by whatever ambient git credential is active, so the wrong
  logged-in account, no credential helper, or a repo that was never linked all
  surfaced the same way: `remote: Repository not found`, and a dead end —
  while the same ARBs sat behind the API token the CLI already holds. A
  missing git binary, a plain directory, a missing remote and an unreachable
  remote now all fail over to writing the files from the API, and say so.
  Git also runs with `GIT_TERMINAL_PROMPT=0`, so a credential prompt can never
  hang the command (or raise a GUI keychain dialog) instead of failing.
- **`fl export` writes exactly what the backend pushes.** It used to put `@key`
  metadata in the template only and omit `@@last_modified`, so the first
  fallback export rewrote all 36 locale files: a 19,575-line diff that was
  pure formatting. The two writers now agree byte for byte, and an unchanged
  locale keeps its existing timestamp, so re-running an export is a no-op in
  git. (The backend's own writer gained the trailing newline that was the last
  byte of difference.)

### Added
- **`fl sync [<file.arb>]`** — import, pull, and regenerate the Dart in one
  command. Every consuming repo was documenting the same three steps in its
  own words, which meant every repo also documented its own way of getting
  them wrong.
- **A guard against losing keys that exist only on disk.** Both refresh paths
  rewrite the template from the service, so a key staged by hand for an import
  that never ran would disappear — this is how eight onboarding keys were lost
  in one repo, and why that repo's CLAUDE.md carried a "never run `fl export`
  here" rule. `fl pull` and `fl export` now name those keys and refuse;
  `fl pull --adopt` imports them first, `--discard-local` takes the service
  copy on purpose. The rule can go.
- **MCP `pull_arbs`.** The server used to tell the agent to ask the user to run
  `fl pull` — the step most likely to be skipped, by the party that just wrote
  the strings. The tool carries the same guard, the same fallback and the same
  preview/apply split as the CLI, and the server instructions now say plainly
  that git is never to be run in the ARB directory.

## [1.7.0] - 2026-08-26
### Added
- **The loop is refused, and the refusal names the command to run instead.**
  A caller that runs a bulk-capable command one target at a time is stopped on
  the fourth such call in 15 minutes (`lib/src/call_budget.dart`), with the
  runnable bulk form printed. The ledger is on disk, not in memory: every `fl`
  run is a fresh VM, so an in-process counter sees exactly one call and never
  fires — the loop is only visible across processes. The guard sits below
  `Operations`, so the CLI and the MCP server inherit it from one place; a guard
  only the CLI enforced would be one an agent routes around by calling the MCP
  tool. A *wide* call is never refused, and clears the history — penalising the
  correct command is the one outcome worse than not guarding at all.
- **`fl languages add` takes many codes.** `fl languages add ja ko th
  --auto-translate` walks the list in a single command, orders base languages
  before their script/region variants (`zh` before `zh-Hant`, which the backend
  requires and which callers previously had to rediscover by hitting the error),
  and stops on the first throttle instead of collecting one 429 per locale. The
  MCP `add_language` tool takes `codes: []` to match; the singular `code`
  remains for a genuine one-off.

- **`fl export`** — write every locale's ARB straight from the API. `clone`/
  `pull` only work when the dashboard has a git provider linked *and* the
  repository it names exists; when it does not, a project can be fully
  translated while the app still ships one language, and nothing in the tool
  could close the gap. This is the dashboard's Export, from the terminal. The
  ARBs are still the backend's data — `@@locale` matches the file name (gen_l10n
  aborts the build when they disagree) and `@key` metadata goes in the template
  only.
- **`POST /api/translations/bulk-check/`** and `bulkCheckTranslations`, removing
  the last per-row loop in the pipeline — and the worst one. `--accept-unchanged`
  walked every identical-to-source row through `update_translation`, which
  regenerates and git-pushes every ARB per call: ~1,400 requests and ~1,400 ARB
  pushes for one pass, an hour of wall clock. Now one request. It also fixes a
  dead end: a row missing a plural case its locale requires could not be marked
  checked *at all*, because the single-row serializer revalidated the whole row
  and rejected an update touching nothing but the flag — so those rows were
  re-translated on every run for ever.

### Removed
- **`fl retranslate --chunk-size`.** It read as a tuning knob and behaved as a
  quota multiplier: lowering it eightfold to clear one gateway timeout turned a
  33-locale repair into ~260 requests. Chunking is now adaptive — a timeout
  halves the batch and retries, down to a 100-row floor. The machine can see the
  timeout; a human reading a help string cannot see the request count they just
  signed up for.

### Notes
- Prompted by a real incident on 26 Aug 2026: an agent localising a Flutter app
  into 36 locales ran `fl languages add <code>` 34 times and `fl retranslate
  --locale <one> --chunk-size 200` 33 times, and drained a 1000/day budget in
  under an hour. Every request was valid; only the shape was wrong. The existing
  `SingleKeyWriteThrottle` did not cover these doors. The backend now throttles
  them too (`localization/api/throttles.py`), so the wall holds even for a
  client that has not been updated.

## [1.6.0] - 2026-08-23
### Added
- **`fl native` — declare the app's locales to iOS and Android, and translate
  the iOS permission alerts.** The ARBs only cover the UI. Three things sit
  outside them and rot silently, because nothing at runtime notices when they
  are wrong: `CFBundleLocalizations` (absent, iOS reads the bundle as
  English-only and the App Store Languages row says so — a 31-language app
  advertised one), `res/xml/locales_config.xml` (absent, Android never offers a
  per-app language), and the `NS*UsageDescription` strings, which iOS draws
  itself from the bundle before the Dart isolate exists and which therefore no
  `context.tr` can ever reach. The command generates all three from the locales
  the project already ships, writes one `<code>.lproj/InfoPlist.strings` per
  language and registers it with the Xcode target — an unregistered resource is
  never copied into the bundle, which is indistinguishable from never having
  translated it. `--check` fails on drift for CI, `--dry-run` previews,
  `--init-copy` scaffolds the copy file. Offline and tokenless: a drift check
  should not need credentials.
- **`sync_native_locales` MCP tool**, the same thing for Claude, preview-by-
  default like every other mutating tool.

### Notes
- The permission sentences live in `<ios-target>/InfoPlist.copy.json`, not on
  the dashboard: they never reach Dart, so the ARB pipeline would add a
  round-trip and buy nothing. A locale with no entry is a hard failure, not a
  silent fallback to the development language — a fluent alert in the wrong
  language reads as finished and ships.
- iOS spellings are handled: `fil` beside `tl`, `zh-Hans`/`zh-Hant` instead of a
  bare `zh` that modern iOS will not match, and an exact locale always beats the
  expansion that would otherwise shadow it (Traditional Chinese was the case
  that mattered).

## [1.5.0] - 2026-08-22
### Fixed
- **Regional and script locales are handled as one identity.** Locale codes
  arrived as whatever was typed, so `fl languages add pt_br` compared `pt_br`
  against the project's `pt-BR`, found no match, and asked the API to create a
  locale that already existed. Every locale argument is now canonicalised to
  BCP-47 (`pt_br` / `PT-BR` → `pt-BR`, `zh_hant` → `zh-Hant`, `es_419`
  unchanged) before it is compared or sent. Junk is passed through untouched so
  the API's own error still names the field.
- **The ARB uploaded by `import` carries the filename gen_l10n reads.** A
  variant produced `app_pt-BR.arb`, which Flutter's generator does not pick up
  at all; it is now `app_pt_BR.arb`.
- **`add --auto-translate` no longer reports a success as a failure.** The
  server-side fill of a large project can outlive the socket, and the retry then
  reached a locale the first attempt had already created. That 400 is now
  followed by the same verify-and-report read as the happy path.
- **A rejected request shows the server's own reason.** Errors carrying `error`
  rather than `message`/`detail` printed "POST /api/... failed" while the
  server had said exactly what was wrong.

## [1.4.0] - 2026-08-20
### Changed
- **A value that comes back identical to its source is no longer reported as a
  failure.** It is almost always the correct answer — "OK", "Premium", "Normal",
  "Start", French *Nature*, German *Name* — and calling it a failure cost more
  than tidiness. It trained readers to skip the number; it hid the genuine
  errors sitting in the same count; and because identical-to-source is
  `retranslate`'s *selection* criterion, it left those rows queued to be
  re-translated and re-reported on every run for ever. `translate`, `add`,
  `import` and `retranslate` now report `translated` / `failed` / `unchanged`
  separately, and only a real error affects the exit code.
- **The backend's own per-row reasons are printed instead of summed.** A count
  of failures cannot distinguish a malformed plural row from a dead service;
  the reason string can, and it was already being parsed and then discarded.
  This applies to the whole-batch rejection path too, where the detail lives in
  `results.failed` behind a top-level "All translations failed."

### Added
- **`fl retranslate --accept-unchanged`** (`accept_unchanged` on MCP) marks every
  value that came back identical to its source as checked, which `status` and
  `retranslate` already honour. This is what makes the queue closable: nothing
  in the pipeline previously *set* checked, so a deliberately-identical row
  could never leave the work list. Reviewers can flip any of them back with
  `fl edit --no-checked`.
- **`fl edit` gained the plural fields**: `--singular-case`, `--plural-case`,
  `--zero-case`, `--two-case`, `--few-case`, `--many-case`, `--plural-param`,
  `--plural`. The backend stores plural cases separately and rejects a
  `--value` carrying the placeholder, so a bad plural translation previously
  could not be repaired from the terminal at all.
- **The client models every CLDR plural category.** It had `zero`, `one`
  (`singular_case`) and `other` (`plural_case`) only — no `two`, `few` or
  `many`. French, Spanish, Italian, Portuguese, Polish and Czech all require
  `many`; Polish and Czech also require `few`; Arabic requires `two`. Because
  the backend re-validates the *whole* row on any write, a row missing a
  category its locale requires could not be saved at all — not even an update
  touching nothing but `is_checked`. Those rows were unfixable through the CLI
  and unexplainable from its output, since the reason was being discarded.

### Fixed
- **`import --translate` no longer reports a successful import as a total
  failure.** The import is written before the translate phase runs, so a
  timeout there — the likeliest outcome for a large import, and the one that
  actually happened with 837 keys — surfaced as a bare `Error: Gateway
  Time-out` from a run whose keys were all safely created. Nothing said the
  keys were in, and nothing named the one-command remedy. It now reports what
  was imported, what failed, and points at `fl retranslate`, which chunks and
  therefore survives what one large request does not.
- **A whole-batch 400 whose rows are all identical-to-source no longer aborts
  the run.** "Every row in the chunk failed" is a 400 rather than a 207, and it
  is the *normal* outcome once the only gap left is loanwords — so a project in
  exactly that state could never complete a run, and therefore could never
  reach `--accept-unchanged` to get out of it. A rejection carrying no per-row
  detail is still fatal, so a genuine outage is not absorbed.

## [1.3.0] - 2026-07-31
### Added
- **`fl guard` now teaches, not just blocks.** Alongside the `.claude/settings.json`
  deny rules, it writes an AI-guidance block into `AGENTS.md` and `CLAUDE.md` in the
  consuming repo, stating that the FlutterLocalisation SaaS is the source of truth
  and showing the correct `fl add` / `fl edit` / `fl pull` workflow. A bare write
  refusal made agents route *around* the guard (writing the string elsewhere); the
  docs turn the block into an instruction. The block is delimited by
  `<!-- fl:guard:start/end -->` markers and refreshed idempotently, so a project's
  own notes in those files are preserved.
- **MCP server advertises `instructions` on `initialize`.** Any AI client connecting
  to `fl_mcp` now receives top-level guidance (SaaS is authoritative, never hand-edit
  ARBs, mutate via tools then `fl pull`, preview-before-apply) before it calls a tool.

## [1.2.1] - 2026-07-21
### Fixed
- **`import --language <code>` now writes ONLY that locale.** It was sending
  `apply_to_all_languages=true` regardless, so a targeted per-locale import
  clobbered every other language with the file's values. A base-language import
  (no `--language`) still seeds all locales so fresh keys stay translatable.

## [1.2.0] - 2026-07-21
### Added
- **ARB `@key` metadata now round-trips through the API.** `add` / `fl add` and
  `add_string` (MCP) gained `--placeholder name:type[:format]` (repeatable) and
  `--description`, so a key can be created with typed placeholders (e.g.
  `count:int:decimalPattern`) and an ICU `@key.description`. `edit` / `fl edit`
  and `edit_string` (MCP) gained `--description`. `TranslationEntry` now reads
  `description` + `placeholders` back from the backend.

### Fixed
- **`edit_string` (MCP) no longer drops placeholders.** The edit dispatch
  previously omitted placeholder metadata entirely; it now forwards
  `placeholders` + `is_placeholders_enabled` alongside the new `description`.

## [1.1.0] - 2026-07-14
### Fixed
- **`--translate` no longer over-reports success.** `add` / `translate` /
  `import --translate` trusted the backend's `success_count`, which counts
  `source == output` as translated (a silent false success). The CLI now
  re-fetches after translating and flags any locale whose value still equals its
  key's non-empty base text as **failed**, so `translated N/N` never lies.
  `import --translate`'s `failed` field is now a list (matching `add`/`translate`).

### Added
- **Bulk ARB import — `import_arb` MCP tool + `fl import` CLI command.** Instead of many
  per-key `add_string` / `fl add` calls, put all strings in an ARB JSON and import it in a
  single request (`path` to a file or inline `content` for the MCP tool; `fl import <file.arb>`
  for the CLI). `translate=true` / `-t` then batch-translates the other locales in one pass;
  `overwrite`/`--overwrite` replaces existing values; `--language <code>` sets the file's
  locale (default: base). Preview by default (`apply=true` / no `--dry-run` to write). Backed
  by `ManagementClient.importArb()` (multipart to `/api/project/{id}/import-arb/`) and
  `Operations.importArb()`. Requires a `strings:write` token.
- **`fl guard` command — lock the backend-managed files against AI edits.** Writes
  `permissions.deny` rules into the project's `.claude/settings.json` so Claude Code
  refuses to `Edit`/`Write` the ARB directory (`arb_dir` + `l10n.yaml` `arb-dir`/`output-dir`)
  and `lib/generated_translation_methods.dart` — files that only ever change via the SaaS
  tooling + `git pull`, and whose hand-edits are otherwise silently overwritten on the next
  sync. Idempotent; merges into existing settings; `--dry-run` previews.

## [1.0.1] - 2026-07-14
### Fixed
- **`fl_mcp` now finds the token from `fl login`.** It previously read only
  `$FL_API_TOKEN` and ignored `~/.config/flutterlocalisation/credentials.json`,
  forcing users to duplicate the token into their MCP client config. It now uses
  the same resolution as the `fl` CLI (explicit → `$FL_API_TOKEN` → credentials
  file). `Credentials.resolve` gained an injectable `credentialsFile` for tests.

## [1.0.0] - 2026-07-07
### Added
- Initial release. The `fl` CLI and `fl_mcp` MCP server, extracted from the
  `flutter_localisation` package into a standalone **pure-Dart** package so they can be
  installed and run without the Flutter SDK (`dart pub global run` now works, and the runtime
  library no longer carries CLI dependencies).
- `fl` commands: `login`, `projects`, `add` (`--translate`), `edit`, `delete`, `translate`,
  `status`, `pull`; global `--project`, `--flavor`, `--config`, `--dry-run`, `--json`.
- `fl_mcp`: stdio MCP server exposing `list_projects`, `list_status`, `add_string`,
  `edit_string`, `delete_string`, `translate_key` — preview-by-default (only writes with
  `apply: true`), project selection by name.
- Auth via a scoped `flk_live_` API token; project config file is optional (workspace-level
  commands and `--project <name>` work token-only).
