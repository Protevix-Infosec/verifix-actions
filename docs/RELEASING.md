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
7. Re-check how the new version selects files, against its source, and update the constants in `scan.yml`'s scan step:
   - `OPENGREP_MAX_TARGET_BYTES`: the default `--max-target-bytes` in `cli/src/semgrep/constants.py`, and that a file of exactly that size is still scanned;
   - `OPENGREP_TARGET_SUFFIXES` and `OPENGREP_SHEBANGS`: `exts` and `shebangs` in `lang.json`, at the `semgrep-interfaces` commit the version pins, for every language in the rules bundle. The `e2e` test compares them with the real binary; add any new extension to its list.
   - `list_targets`: how the engine reads the first line of an executable file. `e2e` compares this too.
   - If an `e2e` check of what "the engine alone gives" fails, the engine or the rules have changed how those files are treated. Review `check_target_contents` before relaxing anything.
8. Repeat the network/telemetry check with the exact scan arguments.

For Opengrep 1.33.1 (RC1), the owner accepted a certificate identity on a release branch, not a tag. It is bound to the tagged commit:

- identity `https://github.com/opengrep/opengrep/.github/workflows/rolling-release.yml@refs/heads/release-v1.33.1`
- issuer `https://token.actions.githubusercontent.com`
- workflow SHA `092c80faa0817840228349f93eff12a50fb9cf6b`. Tag `v1.33.1` and branch `release-v1.33.1` both point to this commit.
- signing run 40849068214

## Publishing a rules bundle

1. In the Verifix repository, build the bundle with `packages/scanners/scripts/build-rules-bundle.mjs`, and check it against `rules-bundle.json`.
2. Create a release named `rules-<version>` on its own commit. The tag must not match `v*`, so that release-check's tag trigger does not run.
3. Upload that exact file as `verifix-rules-<version>.tar`.
4. Never overwrite an asset. A fix is a new version, with a new release and a new pin.
5. If the bundle adds a rule language, extend the file-selection constants in `scan.yml` (step 7 above) before pinning it. `e2e` fails until its language list is updated. `e2e` also fails if a new Java rule loses findings in files that are not UTF-8; then drop the Java exception in `check_target_contents`.

## Release checklist

1. Merge to `main` through a reviewed pull request, with `release-check` and `fixtures` green.
2. **Manual cross-repo pin check.** On the commit to be tagged, confirm by reading both repositories:
   - the Opengrep SHA-256 in `scan.yml` equals `engines.json` linux-x64;
   - the rules SHA-256 in `scan.yml` equals `rules-bundle.json` `sha256`, and the asset URL names `rules-bundle.json` `asset`;
   - `RULES_VERIFIX_VERSION` and `RULES_GITLAB_VERSION` in `scan.yml` equal `rules-bundle.json` `ruleSetVersions`, and the Verifix `ruleset.json`;
   - the engine version `1.33.1` in `scan.yml` (fetch step, scan step and report job) equals `engines.json` `engines.opengrep.version`.
3. Confirm that the Verifix API on `main` accepts what this release sends. RC1 sends callback body version 2, `kind: "scan"` (ADR-0032 §1), and accepts dispatch payload `schema_version` `"1"`. For RC1 that means body v2 handling (Verifix #35 slice 3) and caller-file detection (Verifix #202) are on Verifix `main`. The next step proves it.
4. **Tag gate: no tag until a real run is accepted.** One real `scan.yml` run on `Protevix-Infosec/verifix-demo-flask`, at the commit to be tagged, must post a v2 callback that the Verifix API accepts. This can only happen after Verifix #35 slice 3 is merged. The tests in this repository do not replace it: they do not send a callback or run on the `repository_dispatch` path. Keep the evidence for the release notes: the run URL or id, the commit, and the API's acceptance.
5. Tag the commit, for example `git tag -s v0.2.0-rc1 <commit>`, and push the tag.
6. Record the full commit SHA: `git rev-parse 'v0.2.0-rc1^{commit}'`.
7. Add the allow-list entry in the Verifix repository (owner-approved). Record:
   - `sha` and `release`;
   - `environments: [local]` while the callback host is the local demo tunnel;
   - the dispatch payload and callback body versions;
   - `engines.opengrep: 1.33.1`;
   - `rule_set_versions` from `rules-bundle.json`.
8. Release notes record both SHA-256 values, the rule-set versions, and the tag gate's run evidence (step 4).

## Withdrawing a release

Remove its allow-list entry in the Verifix repository (owner-approved) and restart the API and the dispatcher. Older releases keep working. Before a tag exists, revert the pull request instead.
