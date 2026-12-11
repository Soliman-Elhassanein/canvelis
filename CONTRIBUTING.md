# Contributing to Canvelis

## Branches

- **`main`** is the default branch. All changes land through pull requests. GitHub and the Git hooks block direct pushes.

## Making a change

1. Branch off `main`: `git switch -c <short-name> main`.
2. Run `node scripts/install-hooks.mjs` once per clone.
3. Before pushing, run `node scripts/gates.mjs`. The pre-push hook runs it too.
4. Open a pull request into `main`. The Gates check must pass before it can merge.

For changes you can see, add screenshots on a phone (375px), a tablet and a desktop.

## Releases

A developer runs **Actions > Release > Run workflow** on `main` with the new version. It builds
the Windows, Linux and Android downloads and attaches them to a draft release, which the developer
reviews, writes notes for and publishes.

## Commit messages

Describe the change in plain words, in the imperative ("Fix stroke gaps at deep zoom").
