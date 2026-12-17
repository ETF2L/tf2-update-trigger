# How it works

1. Every minute `watch-tf2-update.sh` asks Steam's `ISteamApps/UpToDateCheck` for the version TF2 (app 440)
   requires. This needs no Steam account and no key.
2. When the version is newer than the one in its state file, it starts the Fan out workflow of this repository with
   the new version, and writes the state file once GitHub accepted the start.
3. The Fan out workflow fails on a version that is not a number, and stops if an earlier successful run already
   announced this version.
4. Otherwise it runs `scripts/fan-out.sh`, which signs in as the app with its private key,
   goes through the app's installations that are not suspended, up to 8 at the same time, gets a token for each and
   starts `tf2-update.yml` on the default branch of every valid repository. Repositories and installations that
   GitHub keeps failing for are counted and warned about, but do not fail the run.

The server holds a token with the same Actions permission for this repository alone, which it uses for nothing but
starting the Fan out workflow; the app's key never leaves GitHub.

The log of a Fan out run shows counts only (workflows started, repositories not set up or failed, installations gone
or failed), never the names of accounts or repositories: the app can be installed on private repositories, and this
repository's logs are public.


# Development

The tests run both scripts against a stub `curl` that answers for Steam and GitHub, so they need no network, no
token and no root, only the tools the scripts need themselves (`curl` is replaced, `jq`, `openssl` and `flock` are
used). Each prints a line per test and exits non-zero when one failed:

```
tests/fan-out_test.sh
tests/watch-tf2-update_test.sh
```

The CI workflow (`.github/workflows/ci.yml`) runs them on every push and pull request, and lints the scripts, the
tests and the workflows with shellcheck 0.12.0 and actionlint 1.7.12, whose downloads it checks against pinned
checksums. The same lints locally:

```
shellcheck watch-tf2-update.sh scripts/*.sh tests/*.sh
actionlint .github/workflows/*.yml examples/*.yml
```
