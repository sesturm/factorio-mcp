# Releasing

How releases work is described in [README.md, "Releases"](../README.md#releases). This page is the
one-time setup of the release workflow (`.github/workflows/release.yml`) and what a maintainer does
per release.

## One-time setup (repository owner)

The workflow authenticates as a GitHub App with a short-lived token, so that the release pull
request it opens triggers CI (pull requests opened with the default `GITHUB_TOKEN` do not) and no
long-lived personal token is stored.

1. **Create the App**: GitHub → Settings → Developer settings → GitHub Apps → New GitHub App.
   - Name: any free name, e.g. `<owner>-yeet-release`. Homepage URL: the repository URL.
   - Webhook: untick "Active" (the App receives no events).
   - Repository permissions (as [yeet documents for GitHub](https://github.com/monkescience/yeet/blob/main/docs/authentication.md#github)):
     - Contents: **Read and write** (release branch, tags, releases)
     - Pull requests: **Read and write** (release pull request and its labels)
     - Metadata: Read-only (mandatory, preselected)
     - Nothing else. Workflows permission is not needed, because yeet only changes
       `mod/factorio-mcp/info.json` and `CHANGELOG.md`. Issues permission is not needed, because
       yeet's labels (`autorelease: pending`, `autorelease: tagged`, `yeet`) are set through the
       pull request permission. If a run nevertheless fails on a label call, add Issues: Read and
       write.
   - Organization and account permissions: none.
   - Where can this App be installed: **Only on this account**.
2. **Generate a private key** on the App page (Private keys → Generate). A `.pem` file downloads.
3. **Install the App** (App page → Install App) on your account with **Only select repositories**
   → this repository only.
4. **Store the credentials** in this repository (Settings → Secrets and variables → Actions):
   - Variables tab: `YEET_APP_ID` = the App's **Client ID** (App page, "About"; it starts with `Iv`),
     not the numeric App ID. The name follows the yeet docs and is kept because the variable is
     already configured; the workflow passes it as `client-id`.
   - Secrets tab: `YEET_APP_PRIVATE_KEY` = the whole content of the `.pem` file. Then delete the
     local `.pem` file.
5. **Repository settings** (Settings → General → Pull Requests; already set for this repository):
   - **Squash merging only** (merge commits and rebase merging off), default squash commit message
     **"Pull request title and description"**. yeet reads only the commits on `main`, never pull
     request descriptions, so the description must reach the commit: that is how `Closes #N`,
     `BREAKING CHANGE:` footers, `Release-As:` footers and `release-note` fences get to yeet.
   - Settings → General → Releases: **immutable releases must stay off**. The mod zip is attached
     after yeet has published the release, which an immutable release would refuse.
   - Settings → Actions → General → Workflow permissions: keep **"Read repository contents and
     packages permissions"**. Each job asks for more only where needed.
   - If branch protection or rulesets cover `main`, `yeet/release-*` branches or `v*` tags: the
     App must be allowed to create and force-push `yeet/release-main` and to create `v*` tags.
6. **Bootstrap tag**: tag the last manual release once, before the workflow first runs on `main`,
   so that yeet starts from it:

   ```bash
   git tag v0.3.8 a948536716a54b349e198c5d100e5ae2e87b04e0   # "Release mod 0.3.8 (#54) (#55)"
   git push <remote> v0.3.8
   ```

   Without it yeet would read the whole history. Commits whose subject is not a Conventional
   Commit (everything before the title check) are ignored.

If the variable or the secret is missing, the release job fails at "Generate GitHub App token"
on every push to `main`; nothing else is affected.

## Per release (maintainer)

1. Merge feature and fix pull requests as usual (Conventional Commit titles). The workflow keeps the
   release pull request `chore: release vX.Y.Z` up to date; its diff is the manifest version and the
   new `CHANGELOG.md` entry. Text above the generated sections of that entry is kept and can be
   edited on the release branch.
2. Before merging it: CI green, every review comment answered, and behaviour changes tried on a copy
   of a save with the zip from the `package` CI artifact of that pull request (CODING_STANDARDS.md
   rules 14 and 16). There is no auto-merge.
3. Merge it (squash). The next run tags `vX.Y.Z`, creates the GitHub release with the changelog
   entry as notes, and the zip jobs attach `factorio-mcp_X.Y.Z.zip`, built from the tag.
4. Deploy: download that zip from the release, install it on the server and give it to players.

### How the zip jobs work

yeet sets no step outputs, and the tag it creates points at the merge commit of the release pull
request, which is not the workflow's commit when a newer push superseded that run. So after yeet
three jobs take over (logic in `scripts/release_asset.py`, tested in `tests/test_release_asset.py`):

1. `plan-zip` (read-only token) picks the release: `v<manifest version>` of the pushed commit, or
   the tag given to a repair run (below). It asks the GitHub API for that release:
   - no such release (release pull request still open, or the version was never released):
     nothing to do; in a repair run this is an error;
   - the release has `factorio-mcp_<version>.zip` with state `uploaded` and a size above 0:
     nothing to do;
   - otherwise (no zip, or only an incomplete one, for example state `starter` left by a failed
     upload) the zip is built. Any other API answer fails the job.

   The plan only decides whether there is work at all; it passes no asset ids to later jobs.
2. `build-zip` (read-only, no token in any step) checks out the tag and builds with that tag's own
   `factorio-mcp package-mod` (which names the zip after the tag's manifest). It checks the zip
   name and the manifest inside the zip with `scripts/release_asset.py` from the workflow's own
   commit, and hands the zip on as a workflow artifact.
3. `publish-zip` (`contents: write`, default token) takes the artifact on a fresh runner and runs
   nothing from the build or the tag. It checks out `scripts/release_asset.py` from the workflow's
   own commit (`github.sha`, the `main` commit the run started from) into `verifier/`, and only the
   mod directory at the release tag into `tagged/`, as data. `release_asset.py verify-payload` then
   requires the zip to hold exactly the files of that tagged mod directory under
   `factorio-mcp_<version>/`, byte for byte (no extra entry, no missing file, no changed byte).
   Only then, just in time, `release_asset.py prepare-upload` reads the release's assets again:
   a same-named asset that is not complete (state other than `uploaded`, or size 0) is deleted
   (one already gone, HTTP 404, counts as deleted; any other error fails the job), and if a
   complete zip exists by now (for example uploaded during the build) it is kept and nothing is
   uploaded. Otherwise the zip is uploaded. A complete asset is never deleted or overwritten. The
   App token stays in the yeet job. The checker is standard library only.

Because the build uses the tag's own `package-mod` and both checks use the workflow's script,
releases tagged before this workflow (for example `v0.3.8`) can be repaired too.

**Re-runs and overlap.** Any re-run ("Re-run all jobs" or "Re-run failed jobs") is safe: the
publisher decides on the assets as they are at that moment, not on the plan. The workflow allows
one release run at a time in the repository (`concurrency: release-<repository>`, no
cancelling of a running release), so two runs never delete or upload the same asset at once; of
several waiting runs GitHub keeps only the newest.

The zip jobs run even when the yeet job failed (only a cancelled run skips them). Every push to
`main` therefore repairs the release of the **current manifest version**. Once `main` has moved on
to a newer version, that is no longer checked automatically.

### Repairing a release without its zip

Actions → Release → Run workflow on `main`, with `tag` set to the release, e.g. `v0.4.0`. A repair
run skips yeet and does exactly the steps above for that release: it fails if the tag is not of
the form `vX.Y.Z` or has no GitHub release, does nothing if a complete zip is attached, and
otherwise builds from that tag and uploads (replacing an incomplete asset). Runs on other branches
skip every job. Without `tag`, a manual run behaves like a push.

### Upgrading yeet

`.github/workflows/release.yml` pins the image by tag and digest. Update both together: take the
new tag from the [yeet releases](https://github.com/monkescience/yeet/releases) and its digest
(`docker buildx imagetools inspect ghcr.io/monkescience/yeet:<tag>`, the index digest).

### When the yeet job fails

yeet's `ERROR` line names the refused request (method, path, status) but not GitHub's message.
For a refused write (403), run the manual workflow **Check release token**
(`.github/workflows/release-token-check.yml`): it makes the same first write with the same App
token and prints the HTTP status, GitHub's message and the `x-accepted-github-permissions`
header. "Resource not accessible by integration" means the App installation lacks a permission
from the setup above: check the App's permissions and accept updated permissions on the
installation.
