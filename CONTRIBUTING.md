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

## Commit messages

Describe the change in plain words, in the imperative ("Fix stroke gaps at deep zoom").
