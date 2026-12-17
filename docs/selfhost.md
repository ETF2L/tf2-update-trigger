# Running the service

This part is for whoever operates the app. Users of the app do not need it.

## Register the GitHub App

In the organization's settings under Developer settings, GitHub Apps, New GitHub App:

| Setting                                 | Value                                                            |
|-----------------------------------------|------------------------------------------------------------------|
| Name                                    | TF2 Update Trigger                                               |
| Homepage URL                            | the URL of this repository                                       |
| Webhook                                 | not active                                                       |
| Repository permissions                  | Actions: Read and write (Metadata: Read-only is added by GitHub) |
| Where can this GitHub App be installed? | Any account                                                      |

Then note the app's client ID and generate a private key; GitHub downloads it as a `.pem` file. The app does not
have to be installed on this repository.

## Set up this repository

1. Under Settings, Environments, create the environment `fan-out` and limit its deployment branches to `main`.
2. In that environment, add the secret `APP_PRIVATE_KEY` with the contents of the `.pem` file and the variable
   `APP_CLIENT_ID` with the app's client ID. Delete the `.pem` file afterwards. The fan-out handles 8 installations
   at the same time; to change that, add the variable `FAN_OUT_PARALLEL_INSTALLATIONS` with a number from 1 to 999.
3. Protect `main`, and keep the list of people who can push to it short: whoever can change the workflow on `main`
   can use the key.

## Set up the server

The script needs `bash`, `curl` 7.76 or later, `jq` and `flock`, and `logger` for `--syslog`. The commands below run
on the server as a user with `sudo`, in a clone of this repository.

1. Create a fine-grained personal access token that reaches only this repository, with the repository permission
   Actions: Read and write. It expires, so note the date.
2. Create the user the cron job runs as. It owns the token and the state, and nothing else. Its home is the state
   directory of step 4, since cron changes into a user's home before it runs the user's jobs and may refuse them
   without one.

   ```
   sudo useradd --system --no-create-home --home-dir /var/lib/tf2-update-trigger --shell /usr/sbin/nologin \
     tf2-update-trigger
   ```

3. Install the script, owned by root and executable, so that the cron job's user can run it but not change it. It
   must stay executable: install every new version the same way.

   ```
   sudo install -d -m 755 /opt/tf2-update-trigger
   sudo install -m 755 watch-tf2-update.sh /opt/tf2-update-trigger/
   ```

4. Create the directory for the state file and its lock, the user's home, owned by the cron job's user:

   ```
   sudo install -d -m 755 -o tf2-update-trigger /var/lib/tf2-update-trigger
   ```

5. Create the file for the token, owned by the cron job's user and readable by it alone, and write the token into it.
   `sudoedit` keeps the owner and mode of the file; use it again when the token is renewed.

   ```
   sudo install -d -m 755 /etc/tf2-update-trigger
   sudo install -m 600 -o tf2-update-trigger /dev/null /etc/tf2-update-trigger/env
   sudoedit /etc/tf2-update-trigger/env
   ```

   Its one line:

   ```
   export GITHUB_TOKEN=github_pat_...
   ```

6. Run the script once by hand as the cron job's user. It writes the current TF2 version to the state file, starts
   nothing and says so: `No version known yet, noted TF2 ...`. That proves the tools, the files and their owners;
   the token is first used at the next update.

   ```
   sudo -u tf2-update-trigger sh -c '. /etc/tf2-update-trigger/env &&
     /opt/tf2-update-trigger/watch-tf2-update.sh --state /var/lib/tf2-update-trigger/version'
   ```

7. Open the crontab of that user with `sudo crontab -u tf2-update-trigger -e` and add the line below. Its `~` is
   the user's home, the state directory.

   ```
   * * * * * . /etc/tf2-update-trigger/env && /opt/tf2-update-trigger/watch-tf2-update.sh --syslog --state ~/version
   ```

From then on every newer version starts one Fan out run. The state file holds nothing but the version's digits;
anything else in it stops the script with an error that names the file. `--repo OWNER/NAME` points the script at
another repository than `etf2l/tf2-update-trigger`, and `--ref BRANCH` runs the Fan out workflow of another branch
than `main`, such as the default branch of that repository. `watch-tf2-update.sh --help` lists the options and exit
codes.

With `--syslog` the script writes to syslog with the tag `watch-tf2-update`, errors at the priority `user.err`;
without it, to stdout and stderr. Expect one line a minute, such as `No change, TF2 is at ...`. Read it with
`journalctl -t watch-tf2-update`, or on a host without journald with `grep watch-tf2-update` on the syslog file
(`/var/log/syslog` on Debian and Ubuntu, `/var/log/messages` on most others). A minute without a line means cron did
not start the script, or the script stopped before its log was open: on wrong arguments or without `logger` it writes
to stderr, which cron mails to the user if mail is set up.

## When something goes wrong

- **Announce a version by hand:** start the Fan out workflow from the Actions tab with the version as input. A
  version that a successful run announced before is not announced again.
- **A Fan out run failed:** the fan-out could not work at all: the key or the client ID in the `fan-out`
  environment is wrong, or GitHub did not list the app's installations. Re-run the failed run, or start the version
  again by hand, once that is fixed. A run that was cancelled after its 60 minutes is re-run the same way.
- **A Fan out run warns that repositories or installations failed:** GitHub kept failing for them, or an
  installation's fan-out stopped on an answer that made no sense (its message is in the log). The log counts them
  and names no one. Their workflows were not started for that version, and the run is green, so the version is not
  announced again; they get the next one.
- **The log reports repositories not set up or installations gone:** a repository not set up has no
  `tf2-update.yml`, or one GitHub would not start (no `workflow_dispatch` trigger, no `tf2_version` input, a disabled
  workflow, Actions switched off). An installation is gone when it was uninstalled during the run. Neither fails the
  run.
- **Nothing starts after an update:** look at the script's log on the server first. An expired token shows there as
  a start that fails every minute, with GitHub's message (`Bad credentials`).

# Limits

- The trigger follows the version Steam requires. An update of the server depot that leaves that version unchanged
  is not announced.
- If two updates follow each other while a Fan out run is still going, GitHub keeps only the latest waiting run, so
  the workflows are started for the newest version and may miss the one in between.
- GitHub lets one installation make 5,000 API requests an hour, far more than one start per repository needs.
- A Fan out run is stopped after 60 minutes, and each request to GitHub after 30 seconds.
- A repository or installation that GitHub keeps failing for during a Fan out run misses that version. Nothing
  announces it again: starting every repository a second time would cost more than one missed start.
- A Fan out run that was cancelled midway, by hand or by its 60 minutes, and is then started again starts the
  workflows of all repositories, so a workflow can be started twice for one version. `tf2-update.yml` should
  tolerate that.
