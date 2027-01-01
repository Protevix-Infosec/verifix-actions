# Releasing verifix-actions

This is the owner's checklist. A release is a tag on a reviewed commit of `main`. Customers and Verifix pin the full commit SHA, never the tag. Verifix accepts a release only after the owner adds its SHA to `policies/verifix-actions-allowlist.yaml` in the Verifix repository (ADR-0032 §2), which is a protected, owner-approved edit.

## What a release pins

`scan.yml` downloads two files, and `verify.yml` the same two and the runner bundle. Each workflow checks each file against a SHA-256 baked into the workflow before anything else touches it (ADR-0030 §7):

| File | URL (literal in the workflow) | Pin must equal |
| --- | --- | --- |
| Opengrep 1.33.1, linux-x64 | `https://github.com/opengrep/opengrep/releases/download/v1.33.1/opengrep_manylinux_x86` | Verifix `packages/scanners/engines.json`, `engines.opengrep.binarySha256.linux-x64` |
| Verifix rules bundle | `https://github.com/Protevix-Infosec/verifix-actions/releases/download/rules-<version>/verifix-rules-<version>.tar` | Verifix `packages/scanners/rules-bundle.json`, `sha256` |
| Runner bundle (`verify.yml` only) | `https://github.com/Protevix-Infosec/verifix-actions/releases/download/runner-<version>/verifix-runner-<version>.tar` | `runner-bundle/SHA256` in this repository |

The bundle's `meta/ruleset.json` must also equal the two rule-set versions baked into both workflows (`RULES_VERIFIX_VERSION`, `RULES_GITLAB_VERSION`).

`release-check` enforces that the URLs are these github.com literals, that each pin is a literal, that the Opengrep pin is the `engines.json` value it records, and that the hash check comes before any `chmod` or `tar`. It also enforces that the script that fetches Opengrep and the rules is the same text in both workflows, and that the pin of the runner bundle equals `runner-bundle/SHA256`. The rest of the two fetch scripts is fixed too: in their text, a new version changes only the version constants, the URL and the pin. For Opengrep, `opengrep_sha256` in `release-check.yml` changes too. The tests also hold these values (see the next section). Any other change to these scripts, also to a comment, must change the text recorded in `release-check.yml` in the same pull request: the expected main part in rules 7 and 7b, or `fetch_head_sha256` or `runner_head_sha256` in rule 11 for the part above the main marker. It cannot read the Verifix repository, so the cross-repo check below is manual. Verifix issue #203 tracks automating it.

## Changing a pinned version

This applies to Opengrep, the rules, the runner bundle and Bandit. The policy check can pass while the tests still have the old values, so change everything in the same pull request:

1. Search the whole repository, with `tests/` and its fixtures, for the old version and the old SHA-256, and change each hit. Leave only records of a past release.
2. Search also for the forms a plain search misses: the first 8 digits of the SHA-256, and the version with escaped dots (`1\.33\.1`).
3. Some tests use a value next to the real one as the wrong one, for example `1.33.2`, or change a digit of the pin. Check that it still differs from the new value.
4. A new Opengrep or Bandit version also changes the report job's `body` script in `verify.yml`. `tests/verify-workflow.sh` pins the hash of that script as `report-body`. Review the change, then put the new hash there: `sha256sum <<< "$(yq '.jobs.report.steps[] | select(.id == "body") | .run' .github/workflows/verify.yml)"`.
5. `verify/opengrep/opengrep.sh`, `verify/body/results.py` and `verify/bandit/bandit.sh` hold engine versions and are in the runner bundle. So a new Opengrep or Bandit version also needs a new runner bundle, with its own new version and pin (see "Changing a file in the runner bundle").

The sections below name the other places for each kind.

## Pinning a new Opengrep version (once, at pin time)

1. Download the binary and its `.sig` and `.cert` from the Opengrep release.
2. Download a pinned cosign release and check it against that release's `cosign_checksums.txt` and the GitHub asset digest.
3. Read the certificate's identity (SAN) and OIDC issuer with `openssl x509`. Pin both exactly; never use a regular expression.
4. Run `cosign verify-blob` in a Linux container with `--certificate-identity`, `--certificate-oidc-issuer` and `--certificate-github-workflow-sha` set to the commit the release tag points to.
5. Record the commands and their output in the pull request.
6. At run time the guarantee is the SHA-256 pin, not cosign.
7. Re-check how the new version selects files, against its source, and update the constants in `scan.yml`'s scan step. Change the fetch step in `scan.yml` and `verify.yml` together (`OPENGREP_VERSION`, the URL and the pin), `opengrep_sha256` in `release-check.yml`, the version in the scan step of `scan.yml` and in the report job of both, and the tests, stubs and expected results (see "Changing a pinned version"). `verify/opengrep/opengrep.sh` holds a byte copy of that part of the step, and `verify/body/results.py` holds the version: change them in the same pull request, and the runner bundle with them (see below). `tests/verify-opengrep.sh` fails when the copy differs. The constants are:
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

`requirements/bandit-1.9.4.lock.txt` is generated, never edited. It is part of the runner bundle. To move Bandit or refresh its dependencies:

1. Set the version in `requirements/bandit.in`. It must equal Verifix `packages/scanners/engines.json`, `engines.bandit.version`.
2. Run the `docker` command at the top of `requirements/generate-bandit-lock.sh`. It resolves in `ubuntu:24.04`, which has the same Python, pip and glibc versions as the runner image, and checks every wheel against PyPI's JSON API. Any dependency version uploaded in the last 7 days is held back and named in the lock's header. If a version that recent fixes a vulnerability, name it exactly with `-e ALLOW_RECENT="name==version"`; the header records it. State the advisory and what you checked in the pull request.
3. Commit the output unchanged as `requirements/bandit-<version>.lock.txt`. Review the diff: a new package or a new version is a supply-chain change.
4. For a new Bandit version, update `BANDIT_VERSION` and the lock's file name in `verify/bandit/bandit.sh`, `BANDIT_VERSION` in `verify/body/results.py`, the version in the report job of `verify.yml`, the lock's file name in `runner-bundle/build.sh`, and the tests, stubs and expected results (see "Changing a pinned version"). Then re-check against Bandit's source what the script relies on: its default excluded paths, that an unparseable file appears in `errors`, and that a check that raises is reported only on standard error. `tests/bandit-e2e.sh` covers each of these.
5. `verify/bandit/bandit.ini` must stay byte-identical to Verifix `packages/scanners/config/bandit.ini`. `tests/bandit-unit.sh` pins its SHA-256.
6. Run `tests/bandit-unit.sh`, `tests/bandit-install.sh` and `tests/bandit-e2e.sh` on Linux.
7. The lock file is in the runner bundle: update its hash and publish a new bundle, as described in the next two sections.

If the runner image moves off Python 3.12, `bandit.sh` refuses to run until the lock is regenerated for the new version.

## Changing a file in the runner bundle

The runner bundle holds `verify/verify.sh`, `verify/opengrep/opengrep.sh`, `verify/body/results.py`, `verify/bundle/bundle.py`, `verify/bundle/limits.json`, `verify/bandit/bandit.sh`, `verify/bandit/bandit.ini`, `verify/regression/regression.sh`, `verify/regression/junit.py`, `verify/sandbox/sandbox.sh`, `verify/sandbox/probe.py`, `verify/sandbox/limits.json`, `verify/limits.json` and `requirements/bandit-1.9.4.lock.txt` (see README). `verify.yml` uses the published bundle, not the files of its own commit. So a pull request that changes one of these files, in any byte, must also update the hash, and needs a new release and a new pin: `release-check` fails while the pin in `verify.yml` differs from `runner-bundle/SHA256`.

**The hash detects drift only.** A pull request that changes both a file and the hash passes the checks, so review is the control, not the hash.

Every file under `verify/` must be in the bundle. `tests/verify-unit.sh` checks that.

1. Review the diff of every bundled file and say in the pull request why each one changed. If you cannot explain a change, stop: do not update the hash.
2. If a file is added, removed or renamed, change the lists in `runner-bundle/build.sh` and `tests/verify-unit.sh`, in the same order, and the file names in this section and the README. A new Bandit version renames the lock file; `tests/fixtures/bandit/stub-python.sh` must then report the new version too. Any change to `runner-bundle/build.sh` also needs its new SHA-256 as `build_sha256` in rule 10 of `.github/workflows/release-check.yml`, in the same pull request. For a file under `verify/`, also change in rule 10 the list of known files (in the order of `LC_ALL=C sort`), the error message and, if the file has expected blocks, those blocks and the `case` that selects them, and change `tests/release-check-selftest.sh`.
3. On Linux, build the bundle outside the repository: `bash runner-bundle/build.sh /tmp/verifix-runner-bundle.tar`. The output must not exist yet.
4. Put the output of `sha256sum`, only the 64 digits and a line feed, in `runner-bundle/SHA256`, in the same pull request.
5. Run `tests/verify-unit.sh` and `tests/runner-bundle.sh`. When the hash is wrong, the second one fails and prints the actual hash. A reviewer checks the reasons in step 1 before approving the new hash.
6. Publish the new bundle and pin it, as described in the next section.

## Publishing a runner bundle

The release must be published **before** the pull request that pins it is merged, because `verify.yml` downloads it. Only the owner publishes. A published asset is never replaced: a changed bundled file means a new version, a new release and a new pin.

1. Choose the commit that has the bundled files and `runner-bundle/SHA256` in their final form, and note its full SHA. If the same pull request also adds the pin, this is the last commit on its branch before the pin. Push it, so that GitHub has it.
2. Take that commit in a clean checkout on Linux and build the file outside the repository, or take the file that was already built from that commit: `bash runner-bundle/build.sh /tmp/verifix-runner-<x.y.z>.tar`.
3. Compare the output of `sha256sum` for that file with `runner-bundle/SHA256` at that commit. If they differ, stop.
4. Create a draft release. The tag must not match `v*`, so that release-check's tag trigger does not run. `--latest=false` keeps a workflow release the latest one:

   ```
   gh release create runner-<x.y.z> /tmp/verifix-runner-<x.y.z>.tar \
     --repo Protevix-Infosec/verifix-actions --draft --latest=false \
     --target <full commit SHA> --title runner-<x.y.z> --notes "Runner bundle, SHA-256 <hash>"
   ```

5. Check the draft: the tag name, the target commit, exactly one asset with that name, and that the asset digest GitHub shows is `sha256:` and the hash from step 3.
6. Publish it: `gh release edit runner-<x.y.z> --repo Protevix-Infosec/verifix-actions --draft=false --latest=false`.
7. Verify it from outside: download the asset by its public URL without signing in, and compare its SHA-256 again. Check that the tag points to the commit from step 1.
8. In `verify.yml`, set the URL (the version is in it twice) and the pin in the step `Fetch and verify the runner bundle`. Change the old version in `tests/verify-workflow.sh` too (see "Changing a pinned version"). `release-check` compares the pin with `runner-bundle/SHA256`, and `verify-e2e` downloads the published asset. Do not merge before `verify-e2e` has passed.

## Publishing a rules bundle

1. In the Verifix repository, build the bundle with `packages/scanners/scripts/build-rules-bundle.mjs`, and check it against `rules-bundle.json`.
2. Create a release named `rules-<version>` on its own commit. The tag must not match `v*`, so that release-check's tag trigger does not run.
3. Upload that exact file as `verifix-rules-<version>.tar`.
4. Never overwrite an asset. A fix is a new version, with a new release and a new pin.
5. In the fetch step of **both** `scan.yml` and `verify.yml`, set `RULES_VERIFIX_VERSION`, `RULES_GITLAB_VERSION`, the URL (the version is in it twice) and the pin. The two scripts must stay the same text. Change the old values in `tests/unit.sh`, `tests/e2e.sh` and `tests/release-check-selftest.sh` too (see "Changing a pinned version").
6. If the bundle adds a rule language, extend the file-selection constants in `scan.yml` (step 7 above) before pinning it. `e2e` fails until its language list is updated. `e2e` also fails if a new Java rule loses findings in files that are not UTF-8; then drop the Java exception in `check_target_contents`. That check sees only what the fixtures exercise, so each regular-expression branch of a new Java rule needs a fixture in the bundle.

## Release checklist

1. Merge to `main` through a reviewed pull request, with `release-check` and `fixtures` green.
2. **Manual cross-repo pin check.** Record the full SHA of the merged commit on `main`. Every step below uses exactly this commit. On it, confirm by reading both repositories:
   - the Opengrep SHA-256 in `scan.yml` equals `engines.json` linux-x64;
   - the rules SHA-256 in `scan.yml` equals `rules-bundle.json` `sha256`, and the asset URL names `rules-bundle.json` `asset`;
   - `RULES_VERIFIX_VERSION` and `RULES_GITLAB_VERSION` in `scan.yml` equal `rules-bundle.json` `ruleSetVersions`, and the Verifix `ruleset.json`;
   - the runner bundle that `verify.yml` pins is published, and its asset digest equals `runner-bundle/SHA256`;
   - the engine version `1.33.1` in `scan.yml` (fetch step, scan step and report job) equals `engines.json` `engines.opengrep.version`;
   - the Bandit version `1.9.4` in `verify.yml` (report job) equals `engines.json` `engines.bandit.version`.
3. Confirm that Verifix on `main` sends and accepts what this release needs. The tag gate (step 6) proves it with runs that Verifix has confirmed.
   - **A release that supports verify** (one with `verify.yml` and its routing) accepts dispatch payload `schema_version` 2 only, with the `kind` `scan` or `verify`, and sends callback body version 2 with the same `kind`. Verifix must send payload version 2 for scans too, take the workflow path `verify.yml` in the token of a verify job, and expect the skipped jobs in its run confirmation (ADR-0035 §3.3 to §3.5). For the verify run of the tag gate, Verifix must also be able to dispatch verify jobs, and must serve the fix bundle at `/v1/actions/bundle` on the callback host. Do not go on until all of that is on Verifix `main`, and its runbook (`docs/runbooks/real-github-profile.md`) describes how to turn it on. Being on `main` is not enough for the tag gate: see step 6.
   - RC1, kept as history: RC1 sends callback body version 2, `kind: "scan"` (ADR-0032 §1), and accepts dispatch payload `schema_version` `"1"`. For RC1 that means body v2 handling (Verifix #35 slice 3) and caller-file detection (Verifix #202) are on Verifix `main`. Do not go on until both are.
4. **Allow-list the merged commit, before tagging.** The API accepts callbacks only from allow-listed commits, so the tag gate needs this entry. Add it in the Verifix repository (owner-approved), update the Verifix checkout to the merged commit, then restart the API and the worker: both read the list only at start. Record:
   - `sha`: the full SHA from step 2;
   - `release`: the planned tag, in the form `v<x.y.z>-rc.<n>` for a release candidate;
   - `environments: [local]` only;
   - `rule_set_versions` from `rules-bundle.json`;
   - for a release that supports verify:
     - `dispatch_payload_versions: [2]` and `callback_body_versions: [2]`;
     - `kinds: [scan, verify]`;
     - `engines`: `opengrep: 1.33.1` and `bandit: 1.9.4`;
     - `verify_limits: { skipped_files: 1000 }`, equal to `skipped_files` in `verify/limits.json` at this commit (ADR-0035 §2);
   - RC1, kept as history: `dispatch_payload_versions: [1]`, `callback_body_versions: [2]`, `kinds: [scan]`, `engines.opengrep: 1.33.1` and no `verify_limits`.
5. Pin that SHA in the caller file of `Protevix-Infosec/verifix-demo-flask`. Leave every other caller file alone until the release is tagged. If that repository or its organization restricts Actions, it must allow `Protevix-Infosec/verifix-actions/*` (see "Customer setup" in the README).
6. **Tag gate: no tag until real runs are confirmed.** For a release that supports verify, first turn on the bundle route, its tunnel rule and verify dispatch in Verifix's local profile, as its runbook describes. Then restart the API, the worker and `cloudflared`.

   On `Protevix-Infosec/verifix-demo-flask`, at the allow-listed commit, each kind in the entry's `kinds` needs one real run. The Verifix API must accept its v2 callback (`202`), and Verifix must then confirm the run: the evidence row is `confirmed`. An accepted callback alone is not enough.
   - One **scan** run: `scan` and `report` succeed, and the job `verify` is skipped. `scan_status` must be `ok`: the log of the scan step then ends with `verifix: opengrep ok, <n> findings`.
   - One **verify** run, for a release that supports verify: `verify` and `report` of `verify.yml` succeed, and the jobs `scan` and `report` of `scan.yml` are skipped. `verify_status` must be `ok`, so must the status of both engines, and the regression run must be `passed`: `verify_status` `ok` alone does not show that they worked. The log of the step `Write the results` must have exactly `verifix: verify ok, opengrep ok, bandit ok, regression passed`. A commit whose `verify.yml` has no regression step ends that line after `bandit ok`. The tests of the repository must be green at the commit of the finding. Use a Python finding of a class that Verifix's verification map (`packages/scanners/config/verification-map.json`) confirms with Bandit. For any other finding Bandit is `not_run`, and the run does not pass the gate: that is no reason to withdraw the commit, so choose another finding and run again.

   The tests in this repository do not replace these runs: they do not send a callback to Verifix or run on the `repository_dispatch` path. Keep the evidence for the release notes: each run's URL or id, the commit, the log line above, and that the evidence is `confirmed`.

   RC1's gate, kept as history: one real `scan.yml` run on `Protevix-Infosec/verifix-demo-flask`, at the allow-listed commit, must post a v2 callback that the Verifix API accepts.

   If a verify run did not start, or ended with `bundle_fetch_failed`, because the bundle route, its tunnel rule or verify dispatch was off, that is no reason to withdraw the commit: turn it on, restart and dispatch again. If Verifix does not dispatch the same fix again, use a new fix.

   If the line of a verify run has both engines `ok` but ends with `regression failed`, `regression baseline_failed`, `regression flaky` or `regression no_tests`, first find the cause. If it is shown to be in the proposed fix or in the tests of the demo repository, and that is written down with the run, the commit need not be withdrawn: choose another finding or repair the tests, and run again. Shown means that the same tests, run without the sandbox on the original commit and on that commit with the same fix, give the same result. For `flaky`, repeat them until the same test both passes and fails on the same code. The tag still needs a run with `regression passed`. If the cause is in the release, or is not found, the next paragraph applies.

   Apart from these three cases, if a run fails, does not have the results above, or is refused or not confirmed, do not tag. Withdraw the commit as described below. A fix is a new commit and starts again at step 1.
7. Tag the commit only after every run of step 6 has the results named there and its evidence is `confirmed`, with `git tag -s <tag> <sha>`. **The tag must point at exactly the allow-listed commit:** before pushing it, check that `git rev-parse '<tag>^{commit}'` equals the entry's `sha`, and that the tag name equals its `release`.
8. Release notes record the full commit SHA, the SHA-256 values of the pinned files, the rule-set versions, and the tag gate's run evidence (step 6).

## Withdrawing a release

This applies to a tagged release, and to a commit that was allow-listed but failed the tag gate:

1. Remove its allow-list entry in the Verifix repository (owner-approved), update the Verifix checkout to the merged commit, and restart the API and the worker. Verifix then refuses its callbacks and no longer dispatches to it. Older releases keep working.
2. Pin caller files that use it back to a release that is still allow-listed.
3. If it was never tagged, do not tag it. Fix the problem in a new pull request, or revert the merged one.

A commit that was merged but never allow-listed only needs the last step.
