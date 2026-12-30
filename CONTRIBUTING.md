# Contributing

Two rules decide what fits: the app **only reads** the machines it watches, and **nothing is installed** on them.

## Branches

| Branch | What it holds | Starts from | Merged into |
| --- | --- | --- | --- |
| `main` | Released versions only; people install from it | | |
| `develop` | Finished work for the next version | `main` | `main`, for a release |
| `feature/<name>` | One new feature or change | `develop` | `develop` |
| `hotfix/<name>` | An urgent fix to the released version | `main` | `main` and `develop` |

Open pull requests against `develop`. Merge with a merge commit (`git merge --no-ff`), so a feature stays together
in the history, and delete the branch afterwards.

## Tests

    Tests/run.sh          # macOS app
    Tests/collector.sh    # what the collector prints
    linux/tests/run.sh    # Ubuntu app

GitHub builds the Mac app and runs the first two on every push to `main` and `develop`, and on pull requests, unless a push
only changes texts or pictures. If the Mac job is cancelled without any steps, GitHub had no Mac free: run it again. Run the
third yourself after changing anything in `linux/`. The two apps follow the same rules, so a change to one usually
belongs in the other.

Never put real addresses, names or keys in the code, tests or pictures. `docs/make-screenshots.sh` draws the pictures
with made-up machines.

## Releases

Versions are the year, the month and a count: 26.12.1 is the first version of December 2026. A hotfix gets the next count.

1. On `develop`, or on the hotfix branch, set the number in `Resources/VERSION`.
2. Merge it into `main`. For a hotfix, merge it into `develop` too.
3. Tag that commit on `main` with the same number, and publish a release on GitHub for the tag, saying what changed.

Installed apps that check for new versions see the newest release, so publish it last.
