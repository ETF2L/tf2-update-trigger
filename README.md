# TF2 Update Trigger

Starts a GitHub Actions workflow in your repository whenever a new Team Fortress 2 update comes out.

Projects that depend on the TF2 server binaries (gamedata, signatures, server images) have to react to every update.
The usual way is a scheduled workflow that polls Steam, which GitHub runs late and switches off after 60 days without
activity in the repository. With this app there is nothing to poll: you install it, add one workflow file, and that
workflow runs within minutes of an update.

It consists of three parts:

- the **TF2 Update Trigger** GitHub App, which anyone can install on their repositories,
- `watch-tf2-update.sh`, which **a cron job on an ETF2L server** runs every minute to ask Steam for the current TF2
  version,
- the **Fan out** workflow of this repository, which holds the app's key and starts the workflows of all installed
  repositories.


```
Steam  <->  watch-tf2-update.sh  -->  Fan out workflow  -->  tf2-update.yml
            (cron, our server)        (this repository)      (every installed repository)
```

## Using it in your repository

1. Install the TF2 Update Trigger app on your account or organization and select the repositories it may reach.
   The app is not registered yet; its install link will be added to this step once it is.
2. Add `.github/workflows/tf2-update.yml` to the default branch of each of them. Start from
   [`examples/tf2-update.yml`](examples/tf2-update.yml):

   ```yaml
   name: TF2 update

   on:
     workflow_dispatch:
       inputs:
         tf2_version:
           description: The TF2 version that was released (empty on a manual run)
           required: false
           type: string

   # Name what the workflow needs; this one only reads the repository.
   permissions:
     contents: read

   jobs:
     announce:
       runs-on: ubuntu-latest
       steps:
         - env:
             TF2_VERSION: ${{ inputs.tf2_version }}
           run: echo "TF2 is now at version ${TF2_VERSION:-unknown}"
   ```

That is all. The rules behind it:

- **The file name is fixed.** The app starts `tf2-update.yml` and nothing else. A selected repository without the
  file counts as not set up, which is no error, so you can install the app on all repositories and add the file where
  you need it.
- **The workflow must have the `workflow_dispatch` trigger and declare the input `tf2_version`.** GitHub refuses the
  start otherwise. With `required: false` you can still run it by hand.
- **`tf2_version`** is the version Steam requires of clients and servers after the update, a number such as
  `11345174` (the `PatchVersion` in the `steam.inf` of an updated server). It is not the build ID of a
  Steam depot.
- **It runs on the default branch**, normally once per TF2 update (see [Limits](docs/selfhost.md#limits) for when it
  runs twice or misses one).
- **To run a workflow you already have**, give it the trigger `workflow_call`, declare the input `tf2_version` under
  `workflow_call.inputs`, and call it from a job of `tf2-update.yml` with `uses: ./.github/workflows/<file>.yml` and
  `with: tf2_version: ${{ inputs.tf2_version }}`, as the [example](examples/tf2-update.yml) shows in a comment.
  The called workflow gets no more permissions than `tf2-update.yml` grants, so name there what it needs.

### What the app can and cannot do

The app asks for one permission, Actions: read and write, and GitHub adds read access to the repository's metadata
(such as its name and default branch). In the repositories you selected, GitHub's documentation lists what that
permission allows whoever holds the app's key:

- 🚨 **start any workflow that has the `workflow_dispatch` trigger, on any branch or tag and with any inputs**; a started
  workflow runs with the permissions and secrets it is given,
- 🚨 **cancel, re-run, approve, delete and read workflow runs, and read and delete their logs**,
- list, download and delete artifacts, and list and delete caches,
- enable and disable workflows,
- 🚨 **read the environments with their deployment branch policies and protection rules**,
- read and change the template of the subject claim in the OIDC tokens that workflows get.

It gives no access to your code through the API, nor to issues, pull requests, secrets, or settings other than
those above. Logs and artifacts hold what your workflows write into them, which can include built code.

This repository's code uses only one of these abilities: it starts `tf2-update.yml` on the default branch, with the
TF2 version as input, and does nothing else.

Uninstalling the app, or deselecting a repository, takes that access away.

It is completely understandable if you do not want us or whoever might steal our token to have access to your repos.

If you still want this for your repositories you can [self host](docs/selfhost.md) the app easily.

## License

MIT, see [LICENSE.txt](LICENSE.txt).
