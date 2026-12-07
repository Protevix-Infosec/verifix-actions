# verifix-actions

The public reusable GitHub Actions workflow that Verifix runs in a customer's own GitHub Actions. Verifix never runs customer code on its own infrastructure. It sends a `repository_dispatch` event to the customer's repository. A small caller file there calls the workflow in this repository, pinned by full commit SHA, and the workflow reports back to Verifix with one authenticated HTTPS callback.

## What v0 does

v0 is the M1 demo release. `.github/workflows/scan.yml` has two jobs.

**scan** (`contents: read` only, no OIDC access):

1. Validates every input against a strict pattern. `language_profile` is `<ecosystem>-<runtime>` from the supported matrix: `python-3.11`, `python-3.12`, `javascript-20`, `javascript-22`, `java-17` or `java-21`. A `java-*` profile gets the longer Java time limit.
2. Checks out the dispatched commit with `persist-credentials: false`, and confirms that `git rev-parse HEAD` equals it.
3. Enforces the caps of at most 10,000 files and 200 MB. Over a cap, the job fails and no scan runs.
4. Runs a **stub scan** that reports an empty findings list. No scanner runs in v0.
5. Uploads one results file as an artifact, and outputs its name, id and SHA-256 digest.

**report** (`id-token: write` only, never checks out code):

1. Downloads the artifact by id and checks its SHA-256 against the scan job's output.
2. Checks the results against the v1 schema.
3. Builds the v1 callback body. The nonce is read from the dispatch event and is never printed.
4. Requests a GitHub OIDC token with audience `verifix:local:actions-callback:v1`.
5. POSTs the body to `https://verifix-cb.protevixinfosec.com/v1/actions/callback`. It retries at most 3 times, only on 5xx or network errors, honouring `Retry-After` and requesting a new token for each attempt.

The callback URL and the audience are constants baked into each release. They are never read from the event or from inputs. This release's hostname is the local demo tunnel, so it pairs with the `local` audience. A production release changes both.

### Trust model and limits

- Everything the scan job produces is attested by the customer's own environment. Code in that job could alter results before upload. The digest check catches only an artifact replaced after upload.
- The OIDC token proves that the callback came from this workflow, at an allow-listed SHA, in the customer's repository, on a GitHub-hosted runner. It does not bind the body to the token.
- Verifix grades results only after it confirms, through the GitHub API, that the run completed successfully.
- No patch is ever merged automatically.

## Releasing

1. Merge to `main` through a reviewed pull request with `release-check` green.
2. Tag the merge commit, for example `git tag -s v0.1.0-demo <commit>`, and push the tag.
3. Record the full commit SHA: `git rev-parse 'v0.1.0-demo^{commit}'`. Customers and Verifix pin this SHA, never the tag.
4. Add the SHA to the Verifix reusable-workflow allow-list **for the local `real-github` profile only**. A release that bakes the demo hostname must never be in the production allow-list.
5. Pin the SHA in the demo repositories' caller files.

To withdraw a release, remove its SHA from the allow-list. Verifix then refuses its callbacks at once.

`release-check.yml` runs on every push and pull request. It parses the workflows with the runner image's `yq` (v4) and fails when:

- the baked callback hostname and audience do not pair up. A hostname must be in exactly one allow-list in `release-check.yml` and be paired with that list's audience: `local_hosts` (today `verifix-cb.protevixinfosec.com`) with `local`, and `prod_hosts` with `prod`. `prod_hosts` is empty until a production hostname exists, so every prod pairing fails today;
- a workflow has an unexpected shape, for example extra top-level or job keys, flow-style steps, or anchors and aliases;
- an action is not a GitHub-owned action pinned by full SHA with a version comment;
- a job lacks the expected explicit permissions or a timeout, or `runs-on` is not `ubuntu-24.04`;
- `overwrite: true` is used;
- an expression appears inside a `run:` script;
- the caller template drifts;
- actionlint, which is pinned by version and checksum, reports a problem.

**release-check is a guard against mistakes, not the security control.** A pull request can change `release-check.yml` itself. The controls are:

- the reusable-workflow SHA allow-list on the Verifix side. Only a SHA that the owner has reviewed and added is ever accepted;
- code-owner review on `main`.

Required repository settings:

- branch protection on `main` with required review, **including required review from code owners**. `CODEOWNERS` covers `/.github/` and `/templates/`;
- `policy` and `g4-no-id-token` as required checks;
- tag protection or a ruleset for `v*`;
- private vulnerability reporting enabled.

## Customer setup

1. **Allow this workflow.** If your organization or repository restricts Actions, open Settings > Actions > General and choose to allow actions and reusable workflows created by GitHub. Also allow `Protevix-Infosec/verifix-actions/.github/workflows/scan.yml@*`, or the specific SHA. The workflow uses only `actions/checkout`, `actions/upload-artifact` and `actions/download-artifact`, all pinned by SHA. It is compatible with the "require actions to be pinned to a full-length commit SHA" policy.
2. **Commit the caller file.** Copy `templates/caller-verifix.yml` to `.github/workflows/verifix.yml` on your default branch, and replace `<FULL_SHA>` with the release SHA Verifix gives you. Do not add triggers, secrets or permissions. Verifix checks that the file matches the template.
3. **GitHub-hosted runners only.** The workflow uses `ubuntu-24.04`, and Verifix refuses tokens from self-hosted runners.

## Files

- `.github/workflows/scan.yml`: the reusable workflow.
- `.github/workflows/release-check.yml`: the policy and lint gate for this repository.
- `templates/caller-verifix.yml`: the caller file customers commit.
- `CODEOWNERS`: code owners for `/.github/` and `/templates/`.
- `SECURITY.md`: how to report a vulnerability.
