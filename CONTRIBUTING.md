# Contributing to Canvelis

## Branches

- **`staging`** collects finished work. Open every pull request into `staging`.
- **`production`** holds what gets released. It accepts pull requests from `staging` only.
- Nobody commits or pushes to either branch directly. GitHub and the git hooks refuse it.

## Making a change

1. Branch off `staging`: `git switch -c <short-name> staging`.
2. Run `node scripts/install-hooks.mjs` once per clone.
3. Before pushing, run `node scripts/gates.mjs`. The pre-push hook runs it too.
4. Open a pull request into `staging`. The Gates check must pass before it can merge.

For changes you can see, add screenshots on a phone (375px), a tablet and a desktop.

## Releases

A developer runs **Actions > Release > Run workflow** on `production` with the new version. It builds
the Windows, Linux and Android downloads and attaches them to a draft release, which the developer
reviews, writes notes for and publishes.

## Commit messages

Describe the change in plain words, in the imperative ("Fix stroke gaps at deep zoom").
