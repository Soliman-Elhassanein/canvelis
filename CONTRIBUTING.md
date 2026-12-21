# Contributing to Canvelis

## Branches

- **`main`** is the default branch. All changes land through pull requests. GitHub and the Git hooks block direct pushes.

## Making a change

1. Branch off `main`: `git switch -c <short-name> main`.
2. Run `node scripts/install-hooks.mjs` once per clone.
3. Before pushing, run `node scripts/gates.mjs`. The pre-push hook runs it too.
4. Open a pull request into `main`. The Gates check must pass before it can merge.

For changes you can see, add screenshots on a phone (375px), a tablet and a desktop.

## Canvas rendering

Linux, Windows, Android, macOS and iOS probe for hardware-backed direct Vello by default. When
the direct texture path is unavailable, the app uses Vello CPU readback. The web build targets
Vello CPU and opens an in-memory canvas. It requires the Flutter Rust Bridge WebAssembly assets
under `pkg/`. Native updates and local canvas storage are unavailable in that web session.

For native renderer diagnostics, pass these Dart defines to Flutter:

| Diagnostic | Dart defines |
|---|---|
| Force direct and report capability failures | `CANVELIS_VELLO_DIRECT=force` |
| Prefer GPU readback | `CANVELIS_VELLO_DIRECT=off` |
| Use CPU readback and composition | `CANVELIS_VELLO_GPU=false` |
| Isolate ink rendering from Vello paper and image composition | `CANVELIS_VELLO_COMPOSE=false` |

Some frames still use Flutter drawing while Vello output is pending or a scene operation is
unsupported. Use the reported ink and composition paths to identify what was drawn.

## Releases

A developer runs **Actions > Release > Run workflow** on `main` with the new version. It builds
the Windows, Linux and Android downloads and attaches them to a draft release, which the developer
reviews, writes notes for and publishes.

## Commit messages

Describe the change in plain words, in the imperative ("Fix stroke gaps at deep zoom").
