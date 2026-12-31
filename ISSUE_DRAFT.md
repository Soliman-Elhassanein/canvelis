# Add a minimal, package-agnostic extension foundation

## Background

Canvelis has no user extension mechanism today. The existing embeds are sandboxed, per-canvas
visual elements: they live inside a canvas or page, but they do not let a user add commands, key
bindings, panels, or other behaviour to the app itself.

We want users to be able to extend Canvelis with Lua packages and custom UI without changing the
file format or handing packages unrestricted access to the app. This issue covers only the
foundation for that: the package format, sandboxed runtime, host API, panel bridge, and enough
plumbing to prove it works.

The foundation should stay package-agnostic. It must not contain concepts from any particular
future extension (palette, snippets, PDF tools, or anything similar). A later stacked branch/PR
will add demo extensions and will document any missing APIs or workarounds those demos need; the
core should not be designed around them.

## Scope

- Discover and load Lua packages from the app data directory.
- Run each package in a sandboxed Lua 5.4 VM with a small host API.
- Expose storage, commands, key bindings, declarative panel UI, and toast notifications.
- Bridge panel descriptors, UI events, commands, and key sequences between Rust and Flutter.
- Render a package's declarative panel in Flutter and route its events back to the package.
- Ship a tiny smoke package that exercises the whole path.

## Non-goals

- No concrete extensions or demo packages in this sprint (only the smoke test).
- No changes to the `.cnvl` file format.
- No canvas or document editing APIs.
- No package install/update UI, package registry, or signing/trust model.
- No async/coroutine host API or network API surface; the first version is synchronous and
  intentionally small.

## Proposed extension system

### Packages and manifest

A package is a folder under `${dataDirectory}/packages/<id>/`, for example on Linux:

```
~/.local/share/canvelis/packages/smoke/
  manifest.json
  main.lua
```

`manifest.json` contains:

- `id` — package identifier, matching the folder name.
- `name` — display name.
- `version` — package version string.
- `api` — host API version (`1` for this foundation).
- `entry` — Lua entry file, relative to the package folder.
- `capabilities` — array of requested capabilities.

Packages are installed for now by copying the folder into the packages directory. Requested
capabilities should be limited to what the package actually uses: `storage`, `commands`, `keys`,
`ui`, and `notifications`.

### Sandboxed runtime

Each package runs in a Lua 5.4 VM with only the `canvelis` global plus safe standard libraries.
There is no `require`, `io`, or `os`. Packages cannot reach the filesystem directly; storage goes
through the host API.

### Host API

- **Storage**
  - `canvelis.storage.package`: `get(key)`, `set(key, value)`, `delete(key)`, `read_blob(key)`,
    `write_blob(key, string)`, `delete_blob(key)`.
  - `canvelis.storage.document`: the same methods scoped to the open document. The table is always
    present, but when no document is open reads return `nil` and writes raise an error, so packages
    must guard writes. Switching documents switches the storage scope; closing a document does not
    delete its stored data.
  - Small values are expected to use `get`/`set`; blobs use the byte-string methods. To stay
    independent of host value encoding for now, packages should store simple strings where they
    can.
- **Commands**
  - `canvelis.commands.register(id, title, fn)` registers a runnable command.
  - `canvelis.commands.run(id)` invokes a registered command.
  - The host command bridge can run package commands by id.
- **Keys**
  - `canvelis.keys.bind(sequence, fn)` takes a space-separated, lower-case key sequence such as
    `"x"` or `"g 1"`.
  - The host consumes prefix keys and calls `fn` when a sequence completes.
- **UI**
  - `canvelis.ui.panel{ id = ..., title = ..., render = function() ... end, on_event = function(ev) ... end }`.
  - `canvelis.ui.toast(text)` queues a notification for the host UI (uses the `notifications`
    capability).
- **Notifications**
  - `notifications` is the capability gate for toasts; the smoke package requests it because it
    calls `canvelis.ui.toast`.

### Declarative panel UI

`render()` returns a Lua table describing a panel:

```lua
{
  type = "panel",
  children = {
    { type = "text", text = "..." },
    { type = "button", id = "...", title = "..." },
    { type = "list", id = "...", items = {
        { id = "...", title = "...", detail = "...", badge = "..." },
    } },
    { type = "input", id = "...", value = "...", placeholder = "..." },
  },
}
```

`detail` and `badge` on list items are optional. The Flutter renderer understands only these
primitives for now.

The host decodes UI events from JSON into a Lua table with `panel`, `id`, `type`, and `value`
fields. Button and list item clicks carry the widget/item id and `type = "button"` or `"item"`;
input fields send `type = "input"` with the submitted text in `value`. A JSON `null` value becomes
Lua `nil` (the key is absent from the table). After `on_event` runs, the host calls `render()` again
and returns the updated descriptor to Flutter automatically.

### Bridge and app integration

The Rust side owns package discovery, the Lua VM, storage, command/key dispatch, and panel
descriptor/event normalization. An FRB bridge carries panel descriptors, UI events, command calls,
and key results between Rust and Flutter. On the Flutter side, an extension host owns the bridged
state, a panel overlay renders the declarative descriptor and sends events back, and a key hook
feeds key sequences to the host so bindings like `"x"` and `"g 1"` work.

## Verification via the smoke package

The smoke package should stay a plumbing test, not a product feature. It:

- uses package storage for a counter (default `0`) and a last-action label;
- registers panel `smoke` titled `Smoke` with a smoke-test label, `Count: N` text, an `Increment`
  button, and a small static list (`alpha`, `beta`);
- increments and persists the counter on the button, on a list item click, on command
  `smoke.increment`, and on key `"x"`, queueing a toast for each of those actions;
- updates the panel text after events through re-render.

Checking it end-to-end should confirm: the package loads from the data directory, the panel renders
and updates, button/list clicks round-trip, the command and key paths work, storage survives a
restart, and the app stays unaware of what the package is for. The `input` primitive is available to
packages and rendered by the host, though the smoke package does not include an input widget.

## Open questions and known limits

- **Minimal sandbox:** the API surface is deliberately small and synchronous, with no async or
  background execution story yet.
- **No install flow:** packages are copied manually into the data directory; there is no install,
  update, enable/disable, or removal UI, and no registry or signing/trust model.
- **Coarse capabilities:** capabilities are manifest-declared flags, not a fine-grained or
  user-granted permission system.
- **Limited UI:** panels are declarative and only support text, button, list, and input; there is
  no arbitrary Flutter widget access or general layout system.
- **No `.cnvl` requirement marker:** opening a document does not declare or request packages.
  Document-scoped storage is selected by the open document id and is only usable for reads/writes
  while a document is open.
- **Command surface:** commands are registered by packages and can be run by id through the host
  API/Dart bridge, but there is no command listing or integration with the app command bar yet.
- **Storage encoding:** `get`/`set` are meant for small values and blobs for larger data. The smoke
  package stores strings to avoid depending on encoding details; schema/migration support is not
  addressed yet.
- **Key handling:** prefix consumption is host-driven; conflict precedence, user remapping, and
  per-package key settings are not defined yet. Extension key handling is disabled while typing in
  a field or while canvas picker/copy-area modes are active.
- **API versioning:** `api` is `1`; compatibility and migration policy beyond that is still open.
- **Error/reporting surface:** package loading and runtime failures need clear reporting, but a
  full diagnostics UI is out of scope for this sprint.

## Follow-up

A later stacked branch/PR will add demo extensions on top of this foundation. Those demos are not
part of this issue and should not leak into the core API design. Any gaps, rough edges, or
workarounds discovered while building them will be documented in that follow-up rather than
pre-emptively designed into the foundation.
