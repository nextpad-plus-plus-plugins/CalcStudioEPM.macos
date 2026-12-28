# CseProbe — in-app test package for CalcStudioEPM.macos

Offline tests already green: `cmake --build build-rel --target core_tests &&
./build-rel/core_tests` → **208 checks, 0 failures** (EPM pull/deploy engine:
rule XML byte-exact round trips, package builder, RuleSets, graphical rules,
IPM, validation, Groovy inference, config store, transfer-file crypto).

## Run (orchestrator only)

1. Install the plugin:
   `cmake --install build-rel --prefix "$HOME/Library/Application Support/Nextpad++/plugins"`
   (dylib + `resources/groovy_api.json` + the 8 toolbar PNG pairs).
2. **Pre-seed the Calc Script UDL files** so the first-run install notice
   (Windows-parity modal) never fires in the slot:
   `cmake --build build-rel --target gen_udl && ./build-rel/gen_udl "$HOME/Library/Application Support/Nextpad++"`
   → writes the two `Calc Script - Essbase` XMLs into `userDefineLangs/`.
3. Install `probe/CseProbe.dylib` to `plugins/CseProbe/CseProbe.dylib`.
4. `mkdir -p /tmp/claude-502/g09b-probe`; remove stale `cse-probe-done`/`.log`.
   Launch with a keeper tab; wait for
   `/tmp/claude-502/g09b-probe/cse-probe-done` (~12 s), read `cse-probe.log`.

Self-driving: checks the plugin menu and that no modal is up, verifies the UDL
pair in `userDefineLangs/`, opens a self-seeded `.csc` fixture, then exercises
the autocomplete path by adding real characters and synthesizing the matching
`SCN_CHARADDED` into the plugin's own `beNotified` (dlopen of the installed
dylib): `@` must open the function list via the deferred show (bead c3e.20
workaround), a following word character must keep it alive over the host's own
word completion, and `SET ` must open the SET-options list. Closes its tab.

⚠ The plugin's menu title is "CalcStudio for Oracle EPM".
⚠ Without the gen_udl pre-seed, the plugin shows its (Windows-parity)
one-time "language installed — restart" alert at first launch and the slot
wedges. Real users see that notice once; documented in the README.

## Expected PASS list (13) — validated 2026-12-28, ALL PASS

- menu 'Configure EPM Connection' / 'Pull Calculations' / 'Deploy Active Tab' /
  'Dimension Navigator' / 'About CalcStudio…' present (5)
- no modal window after startup
- Calc Script UDL files present (2 files)
- plugin beNotified export reachable
- DOOPEN cse-fixture.csc
- function list open after '@' (deferred show)
- list still open after a word char (re-show over host)
- SET options list open after 'SET '
- no modal window at the end

## Cleanup

Remove `plugins/CseProbe/`, `plugins/CalcStudioEPM/` (if removing the plugin),
`plugins/Config/CalcStudioEPM/` (settings written at first interaction),
the two `userDefineLangs/Calc Script - Essbase*.xml` files written by
gen_udl, and `/tmp/claude-502/g09b-probe/cse-*`.

## Manual checks for the visual pass

Connections manager (Keychain password, Browse, Set Active), Pull against a
real EPM Cloud instance (options, keep-both flow, progress window), Deploy
(validation gate, change check), Execute (runtime prompts), Dimension
Navigator (tree + search + insert), Variables browser, toolbar icons
light/dark, member autocomplete inside "quotes" (needs pulled dimensions),
comment commands on a .csc tab, Settings, About.
