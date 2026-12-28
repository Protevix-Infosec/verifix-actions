# Releasing verifix-actions

This is the owner's checklist. A release is a tag on a reviewed commit of `main`. Customers and Verifix pin the full commit SHA, never the tag. Verifix accepts a release only after the owner adds its SHA to `policies/verifix-actions-allowlist.yaml` in the Verifix repository (ADR-0032 §2), which is a protected, owner-approved edit.

## What a release pins

`scan.yml` downloads two files and checks each against a SHA-256 baked into the workflow before anything else touches it (ADR-0030 §7):

| File | URL (literal in `scan.yml`) | Pin must equal |
| --- | --- | --- |
| Opengrep 1.33.1, linux-x64 | `https://github.com/opengrep/opengrep/releases/download/v1.33.1/opengrep_manylinux_x86` | Verifix `packages/scanners/engines.json`, `engines.opengrep.binarySha256.linux-x64` |
| Verifix rules bundle | `https://github.com/Protevix-Infosec/verifix-actions/releases/download/rules-<version>/verifix-rules-<version>.tar` | Verifix `packages/scanners/rules-bundle.json`, `sha256` |

The bundle's `meta/ruleset.json` must also equal the two rule-set versions baked into `scan.yml` (`RULES_VERIFIX_VERSION`, `RULES_GITLAB_VERSION`).

`release-check` enforces that the URLs are these github.com literals, that each pin is a literal, that the Opengrep pin is the `engines.json` value it records, and that the hash check comes before any `chmod` or `tar`. It cannot read the Verifix repository, so the cross-repo check below is manual. Verifix issue #203 tracks automating it.

## Pinning a new Opengrep version (once, at pin time)

1. Download the binary and its `.sig` and `.cert` from the Opengrep release.
2. Download a pinned cosign release and check it against that release's `cosign_checksums.txt` and the GitHub asset digest.
3. Read the certificate's identity (SAN) and OIDC issuer with `openssl x509`. Pin both exactly; never use a regular expression.
4. Run `cosign verify-blob` in a Linux container with `--certificate-identity`, `--certificate-oidc-issuer` and `--certificate-github-workflow-sha` set to the commit the release tag points to.
5. Record the commands and their output in the pull request.
6. At run time the guarantee is the SHA-256 pin, not cosign.
7. Re-check how the new version selects files, against its source, and update the constants in `scan.yml`'s scan step. `verify/opengrep/opengrep.sh` holds a byte copy of that part of the step, and `verify/body/results.py` holds the version: change them in the same pull request, and the hash of the runner bundle with them (see below). `tests/verify-opengrep.sh` fails when the copy differs. The constants are:
   - `OPENGREP_MAX_TARGET_BYTES`: the default `--max-target-bytes` in `cli/src/semgrep/constants.py`, and that a file of exactly that size is still scanned;
   - `OPENGREP_TARGET_SUFFIXES` and `OPENGREP_SHEBANGS`: `exts` and `shebangs` in `lang.json`, at the `semgrep-interfaces` commit the version pins, for every language in the rules bundle. The `e2e` test compares them with the real binary; add any new extension to its list.
   - `list_targets`: how the engine reads the first line of an executable file. `e2e` compares this too.
   - If an `e2e` check of what "the engine alone gives" fails, the engine or the rules have changed how those files are treated. Review `check_target_contents` before relaxing anything.

   Then check two limits in `verify/bundle/limits.json`, which is not in `scan.yml`. `patched_file_bytes` must be at most `OPENGREP_MAX_TARGET_BYTES`, so that a patched file is not one the engine skips. `source_file_bytes` must be equal to it, so that every file that can have a finding can be fixed. `tests/verify-bundle.sh` checks both.
8. Repeat the network/telemetry check with the exact scan arguments.

For Opengrep 1.33.1 (RC1), the owner accepted a certificate identity on a release branch, not a tag. It is bound to the tagged commit:

- identity `https://github.com/opengrep/opengrep/.github/workflows/rolling-release.yml@refs/heads/release-v1.33.1`
- issuer `https://token.actions.githubusercontent.com`
- workflow SHA `092c80faa0817840228349f93eff12a50fb9cf6b`. Tag `v1.33.1` and branch `release-v1.33.1` both point to this commit.
- signing run 40849068214

## Regenerating the Bandit lock file

`requirements/bandit-1.9.4.lock.txt` is generated, never edited. No workflow uses it yet (see README). To move Bandit or refresh its dependencies:

1. Set the version in `requirements/bandit.in`. It must equal Verifix `packages/scanners/engines.json`, `engines.bandit.version`.
2. Run the `docker` command at the top of `requirements/generate-bandit-lock.sh`. It resolves in `ubuntu:24.04`, which has the same Python, pip and glibc versions as the runner image, and checks every wheel against PyPI's JSON API. Any dependency version uploaded in the last 7 days is held back and named in the lock's header. If a version that recent fixes a vulnerability, name it exactly with `-e ALLOW_RECENT="name==version"`; the header records it. State the advisory and what you checked in the pull request.
3. Commit the output unchanged as `requirements/bandit-<version>.lock.txt`. Review the diff: a new package or a new version is a supply-chain change.
4. For a new Bandit version, update `BANDIT_VERSION` and the lock's file name in `verify/bandit/bandit.sh`, `BANDIT_VERSION` in `verify/body/results.py`, and the tests. Then re-check against Bandit's source what the script relies on: its default excluded paths, that an unparseable file appears in `errors`, and that a check that raises is reported only on standard error. `tests/bandit-e2e.sh` covers each of these.
5. `verify/bandit/bandit.ini` must stay byte-identical to Verifix `packages/scanners/config/bandit.ini`. `tests/bandit-unit.sh` pins its SHA-256.
6. Run `tests/bandit-unit.sh`, `tests/bandit-install.sh` and `tests/bandit-e2e.sh` on Linux.
7. The lock file is in the runner bundle: update its hash as described in the next section.

If the runner image moves off Python 3.12, `bandit.sh` refuses to run until the lock is regenerated for the new version.

## Changing a file in the runner bundle

The runner bundle holds `verify/verify.sh`, `verify/opengrep/opengrep.sh`, `verify/body/results.py`, `verify/bundle/bundle.py`, `verify/bundle/limits.json`, `verify/bandit/bandit.sh`, `verify/bandit/bandit.ini`, `verify/limits.json` and `requirements/bandit-1.9.4.lock.txt` (see README). No asset is published and no workflow uses the bundle yet. A pull request that changes one of these files, in any byte, must also update the hash.

**The hash detects drift only.** A pull request that changes both a file and the hash passes the checks, so review is the control, not the hash.

1. Review the diff of every bundled file and say in the pull request why each one changed. If you cannot explain a change, stop: do not update the hash.
2. If a file is added, removed or renamed, change the lists in `runner-bundle/build.sh` and `tests/verify-unit.sh`, in the same order, and the file names in this section and the README. A new Bandit version renames the lock file; `tests/fixtures/bandit/stub-python.sh` must then report the new version too. Any change to `runner-bundle/build.sh` also needs its new SHA-256 as `build_sha256` in rule 10 of `.github/workflows/release-check.yml`, in the same pull request. For a file under `verify/`, also change in rule 10 the list of known files (in the order of `LC_ALL=C sort`), the error message and, if the file has expected blocks, those blocks and the `case` that selects them, and change `tests/release-check-selftest.sh`.
3. On Linux, build the bundle outside the repository: `bash runner-bundle/build.sh /tmp/verifix-runner-bundle.tar`. The output must not exist yet.
4. Put the output of `sha256sum`, only the 64 digits and a line feed, in `runner-bundle/SHA256`, in the same pull request.
5. Run `tests/verify-unit.sh` and `tests/runner-bundle.sh`. When the hash is wrong, the second one fails and prints the actual hash. A reviewer checks the reasons in step 1 before approving the new hash.

## Publishing a rules bundle

1. In the Verifix repository, build the bundle with `packages/scanners/scripts/build-rules-bundle.mjs`, and check it against `rules-bundle.json`.
2. Create a release named `rules-<version>` on its own commit. The tag must not match `v*`, so that release-check's tag trigger does not run.
3. Upload that exact file as `verifix-rules-<version>.tar`.
4. Never overwrite an asset. A fix is a new version, with a new release and a new pin.
5. If the bundle adds a rule language, extend the file-selection constants in `scan.yml` (step 7 above) before pinning it. `e2e` fails until its language list is updated. `e2e` also fails if a new Java rule loses findings in files that are not UTF-8; then drop the Java exception in `check_target_contents`. That check sees only what the fixtures exercise, so each regular-expression branch of a new Java rule needs a fixture in the bundle.

## Release checklist

1. Merge to `main` through a reviewed pull request, with `release-check` and `fixtures` green.
2. **Manual cross-repo pin check.** Record the full SHA of the merged commit on `main`. Every step below uses exactly this commit. On it, confirm by reading both repositories:
   - the Opengrep SHA-256 in `scan.yml` equals `engines.json` linux-x64;
   - the rules SHA-256 in `scan.yml` equals `rules-bundle.json` `sha256`, and the asset URL names `rules-bundle.json` `asset`;
   - `RULES_VERIFIX_VERSION` and `RULES_GITLAB_VERSION` in `scan.yml` equal `rules-bundle.json` `ruleSetVersions`, and the Verifix `ruleset.json`;
   - the engine version `1.33.1` in `scan.yml` (fetch step, scan step and report job) equals `engines.json` `engines.opengrep.version`.
3. Confirm that the Verifix API on `main` accepts what this release sends. RC1 sends callback body version 2, `kind: "scan"` (ADR-0032 §1), and accepts dispatch payload `schema_version` `"1"`. For RC1 that means body v2 handling (Verifix #35 slice 3) and caller-file detection (Verifix #202) are on Verifix `main`. Do not go on until both are. The tag gate (step 6) proves it.
4. **Allow-list the merged commit, before tagging.** The API accepts callbacks only from allow-listed commits, so the tag gate needs this entry. Add it in the Verifix repository (owner-approved), then restart the API and the dispatcher. Record:
   - `sha`: the full SHA from step 2;
   - `release`: the planned tag, for example `v0.2.0-rc1`;
   - `environments: [local]` only;
   - `dispatch_payload_versions` and `callback_body_versions`, for RC1 `[1]` and `[2]` (step 3);
   - `kinds: [scan]`;
   - `engines.opengrep: 1.33.1`;
   - `rule_set_versions` from `rules-bundle.json`.
5. Pin that SHA in the caller file of `Protevix-Infosec/verifix-demo-flask`. Leave every other caller file alone until the release is tagged.
6. **Tag gate: no tag until a real run is accepted.** One real `scan.yml` run on `Protevix-Infosec/verifix-demo-flask`, at the allow-listed commit, must post a v2 callback that the Verifix API accepts. The tests in this repository do not replace it: they do not send a callback or run on the `repository_dispatch` path. Keep the evidence for the release notes: the run URL or id, the commit, and the API's acceptance.

   If the run fails or its callback is refused, do not tag. Withdraw the commit as described below. A fix is a new commit and starts again at step 1.
7. Tag the commit only after the API has accepted the callback, for example `git tag -s v0.2.0-rc1 <sha>`. **The tag must point at exactly the allow-listed commit:** before pushing it, check that `git rev-parse 'v0.2.0-rc1^{commit}'` equals the entry's `sha`, and that the tag name equals its `release`.
8. Release notes record the full commit SHA, both SHA-256 values, the rule-set versions, and the tag gate's run evidence (step 6).

## Withdrawing a release

This applies to a tagged release, and to a commit that was allow-listed but failed the tag gate:

1. Remove its allow-list entry in the Verifix repository (owner-approved) and restart the API and the dispatcher. Verifix then refuses its callbacks. Older releases keep working.
2. Pin caller files that use it back to a release that is still allow-listed.
3. If it was never tagged, do not tag it. Fix the problem in a new pull request, or revert the merged one.

A commit that was merged but never allow-listed only needs the last step.
