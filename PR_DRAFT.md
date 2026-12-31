# Add minimal extension foundation with a smoke-test package

## Summary

This branch adds the smallest package-agnostic extension foundation for Canvelis: discover and load
Lua packages from the app data directory, run them in a sandboxed Lua 5.4 VM, expose a small host
API (storage, commands, keys, declarative panel UI, notifications), and bridge panels/events
between Rust and Flutter.

It intentionally ships no concrete extensions. The only package is a tiny `smoke` package that
exercises the plumbing end to end. Core code has no knowledge of future demo packages; those come
in a later stacked branch/PR.

## What changed

- **Rust plugin host and FRB bridge:** package discovery under
  `${dataDirectory}/packages/<id>/`, manifest loading/validation, sandboxed Lua VM with the
  `canvelis` global plus safe stdlibs, package/document storage, command and key dispatch, panel
  descriptor/event handling, toast queueing, and the bridge types used by Flutter.
- **Flutter extension host, panel renderer, and key hook:** host-side state for loaded packages,
  a floating panel overlay that renders the declarative descriptor (`text`, `button`, `list`,
  `input`) and sends UI events back, a Dart-side `runCommand(id)` bridge, and key handling that
  feeds sequences such as `"x"` and `"g 1"` to the host. Package commands are not listed or exposed
  in the app command bar yet.
- **Smoke package:**
  - `packages/smoke/manifest.json` — id `smoke`, version `0.1.0`, api `1`, entry `main.lua`,
    capabilities `storage`, `commands`, `keys`, `ui`, `notifications`.
  - `packages/smoke/main.lua` — panel `smoke` titled `Smoke` with a smoke-test label, persisted
    `Count: N`, an `Increment` button, and static list items `alpha`/`beta`; command
    `smoke.increment`; key binding `"x"`; toast feedback; package-storage persistence.
- **Drafts:** `PR_DRAFT.md` and `ISSUE_DRAFT.md` record the design context, limits, and follow-up
  plan.

## Design and decisions

- **Package-agnostic core:** no palette, snippet, PDF, or other demo-specific concepts are part of
  the manifest, API, or host. The foundation only knows generic packages, storage, commands, keys,
  panels, and toasts.
- **Folder packages:** a package is a directory with `manifest.json` and an entry script. There is
  no archive format or installer yet; copying a folder into the packages directory is enough.
- **Explicit capabilities:** packages declare `storage`, `commands`, `keys`, `ui`, and/or
  `notifications`; the smoke package requests only the five it uses.
- **Small synchronous API:** host calls are synchronous for now and the smoke package sticks to
  simple string values in `get`/`set`, keeping it independent of richer value encoding. Blob
  methods are available for larger data.
- **Declarative panels:** `render()` returns a panel tree of `text`, `button`, `list`, and `input`
  primitives. `on_event(ev)` receives a Lua table decoded from the event object (`panel`, `id`,
  `type`, `value`; a JSON `null`, such as `value` on button and list clicks, is Lua `nil`). Button
  and list clicks use `type = "button"` / `"item"` with the widget or item id in `id`; input fields
  send `type = "input"` with the submitted text in `value`. The host calls `render()` again after
  events and forwards the new descriptor, so the package only manages state. Panels render in a
  floating bottom-start overlay above the canvas and do not intercept pointers outside the panel.
- **Scoped storage:** `canvelis.storage.package` is per package and persisted under the app data
  directory; `canvelis.storage.document` is scoped to the open document. Its table is always
  present, but when no document is open reads return `nil` and writes raise an error, so packages
  guard writes. Switching canvases switches storage by canvas id; data is not deleted when a canvas
  closes. The smoke package only uses package storage.
- **Host-driven keys:** bindings are space-separated lower-case sequences; the host consumes prefix
  keys and invokes the callback when a sequence completes (an exact binding fires immediately even
  if a longer sequence shares the same prefix). Existing canvas shortcuts take precedence over
  package bindings, and key handling is skipped while typing in a text field or while the canvas is
  in picker/copy-area mode.

## Installing and running the smoke package (Linux)

The app data directory on Linux is `${XDG_DATA_HOME:-$HOME/.local/share}/canvelis` (so
`~/.local/share/canvelis` by default), and packages load from `<dataDirectory>/packages/<id>/`.
The folder name must match the manifest `id` (`smoke`).

```sh
mkdir -p "${XDG_DATA_HOME:-$HOME/.local/share}/canvelis/packages/smoke"
cp packages/smoke/manifest.json packages/smoke/main.lua \
  "${XDG_DATA_HOME:-$HOME/.local/share}/canvelis/packages/smoke/"
cd app
mise exec -- flutter run
```

Open any canvas to start the host and load the package. The smoke package's own `data/` folder
inside the installed package directory (for example
`~/.local/share/canvelis/packages/smoke/data/values.json`) holds the persisted counter.

Expected behaviour:

1. The `Smoke` panel is visible in the bottom-start overlay and displays the smoke-test label,
   `Count: N`, an `Increment` button, and list items `Alpha` and `Beta`.
2. Clicking `Increment` increments the count, updates the text, persists it to the smoke package's
   data folder, and shows a toast.
3. Clicking a list item increments the count, records the last action, persists it, and shows a
   toast.
4. Calling `ExtensionHost.instance.runCommand('smoke.increment')` through the Dart bridge
   increments the count and persists it. There is no command-bar entry or UI trigger for package
   commands in this foundation.
5. Pressing the bound key `x` while the canvas is focused (and not typing in a field) increments
   the count and persists it. Other single-key canvas shortcuts such as `p` or `e` keep their
   canvas meaning.
6. Quitting and relaunching keeps the last count and last-action label. Removing the smoke
   package's `data/` folder resets it to the default `0`.

## Intentionally not included

- No real extensions or demo packages.
- No package install/update/remove UI, registry, or signing/trust model.
- No command listing or command-bar integration for package commands; only the Dart bridge
  (`ExtensionHost.runCommand`) can invoke them for now.
- No `.cnvl` file format changes and no package requirement marker in documents.
- No canvas/document editing APIs beyond document-scoped storage.
- No async/network APIs, no arbitrary widget/layout system, and no fine-grained permission model.
- No fixes or design accommodations for future demo packages.

## Testing and verification notes

The Rust host, FRB bridge, and Flutter panel/key integration are integrated on this branch. The
following automated checks were run and pass:

- `mise exec -- cargo test --manifest-path app/rust/Cargo.toml --test plugin_tests` — covers package
  loading and failure/error paths, manifest/entry validation, capabilities, storage, document
  storage with/without an open document and across document switches, commands, key sequences,
  panels/events, notification queueing/capping, teardown finalizers, and the checked-in
  `packages/smoke` package end to end.
- `mise exec -- cargo clippy --manifest-path app/rust/Cargo.toml --lib --test plugin_tests -- -D warnings`
- `cd app && mise exec -- flutter analyze` (whole app).

Manual GUI verification was run on a debug Linux bundle
(`app/build/linux/x64/debug/bundle/canvelis`):

- [x] Debug Linux bundle builds successfully.
- [x] Smoke package installs from the data directory (`~/.local/share/canvelis/packages/smoke/`)
      and loads in the running app.
- [x] `Smoke` panel renders bottom-start with the smoke-test label, count text, `Increment` button,
      and `Alpha`/`Beta` list items, with the other canvas chrome left uncovered.
- [x] Panel interaction and key `x` update the counter and persist package storage; the count
      reached 24 from repeated user clicks, and `data/values.json` was created with
      `{"count":"24","last":"key x"}`.
- [x] No core code references any future demo/extension concepts.

Not verified in the manual GUI run (covered only by Rust host tests, static analysis, or code
review where noted):

- [ ] `node scripts/gates.mjs` (targeted `plugin_tests`, clippy, and full `flutter analyze` pass,
      but the full gate script was not run in final verification).
- [ ] Button/list click toast rendering was not visually confirmed.
- [ ] Clicking panel padding without drawing on the canvas underneath was not separately checked.
- [ ] Command `smoke.increment` through the Dart bridge was not invoked in the running app.
- [ ] Panel typing suppression and canvas shortcut precedence were not exercised in the running app
      (key `x` itself was confirmed working).
- [ ] Count and last action surviving an app restart was not checked in the GUI run (the Rust
      re-init test covers reloading persisted storage).

Other not-covered areas: non-Linux data directories; the `input` primitive is supported by the
renderer but not exercised by the smoke package or manually; package commands have no UI trigger.
The host loads packages once on the first canvas open; installing a package while the app is
already running requires restarting the app.

## Stacked follow-up

The next stacked branch/PR will add demo extensions on top of this foundation. Any missing APIs or
workarounds needed by those demos will be documented there; this PR keeps the core generic and does
not anticipate their requirements.
