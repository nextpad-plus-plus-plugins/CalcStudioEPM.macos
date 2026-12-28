# CalcStudioEPM for Nextpad++ (macOS)

Native macOS port of **CalcStudio for Oracle EPM** by Renato Lorenzoni
(<https://github.com/rlorenzoni/CalcStudioEPM>, GPL-3) — an Oracle EPM Cloud
Planning / Calculation Manager IDE inside the editor: pull calculations, edit
them with a dedicated Calc Script language, validate locally, deploy and run
them, browse dimensions and runtime prompts.

The Windows original is C#/WinForms. This port is a from-scratch ObjC++
rewrite: the whole EPM engine (REST client, snapshot pull, byte-exact rule
XML writer, package builder, RuleSets, graphical rules, IPM, local-changes
backup/restore, validators, Groovy type inference) lives in `src/core` +
`src/net` with 208 offline checks; the plugin layer is `src/plugin`.

## Features

- **Connections** to EPM Cloud (https Basic auth), multiple profiles, active
  profile follows the tab you edit; passwords in the **login Keychain**.
- **Pull Calculations**: export job → download → unpack to `.csc`/`.js` files
  (+ RuleSets, graphical rules, IPM), undeployed-edits detection with backup
  and "keep both", dimension/member/variable metadata.
- **Deploy Active Tab** (CM only or CM+Planning with template inlining),
  graphical rules, RuleSets, IPM artifacts; EPM change-conflict checks.
- **Execute Deployed Calculation** with runtime prompts (remembered), Auto
  Predict jobs.
- **Calc Script - Essbase** user-defined language (light + dark) installed
  into `userDefineLangs` on first run.
- **Autocomplete**: `@functions` with syntax calltips, `SET` options,
  `{runtime prompts}`, member names with aliases (from pulled dimensions),
  `FIX(` dimension template, Groovy EPM API members and `rtps.`.
- **Dimension Navigator** (modeless), **Variables** browser, **Local Syntax
  Validation** (Calc Script + Groovy) with an editable rules catalog.
- Comment commands for Calc Script.

## Deliberate divergences from the Windows plugin

- **Folder as Workspace** is replaced by **Reveal Scripts Folder in Finder**
  (the Windows feature drove Notepad++'s panel with Win32 message hacks).
- **Comment commands are own menu items** ("Comment Calc Script Lines" etc.) —
  the Windows build intercepted Notepad++'s Ctrl+K keys by subclassing the
  main window, which has no macOS equivalent. Bind shortcuts in the Shortcut
  Mapper if wanted.
- **Toolbar split-buttons** (deploy method dropdown) became a separate menu
  item: *Deploy Active Tab (CM + Planning)*; *Switch Connection…* replaces the
  toolbar connection dropdown.
- **Passwords don't migrate from Windows** (DPAPI → Keychain). Connection
  *export files* do: the AES format is identical, so a Windows
  `.calcstudio-connections` export imports here with its key.
- The self-updater is dropped (Plugins Admin updates the plugin).
- The first-run "language installed — restart" notice is kept (one alert,
  Windows parity).

## Build

```sh
cmake -S . -B build-rel -DCMAKE_BUILD_TYPE=Release
cmake --build build-rel -j8                    # universal dylib, macOS 11+
cmake --build build-rel --target core_tests && ./build-rel/core_tests
cmake --install build-rel --prefix "$HOME/Library/Application Support/Nextpad++/plugins"
```

## License

GPL-3, like the upstream project. Port sources © the Nextpad++ project
contributors.
