# verifix-actions

The public reusable GitHub Actions workflows that Verifix runs in a customer's own GitHub Actions. Verifix never runs customer code on its own infrastructure. It sends a `repository_dispatch` event to the customer's repository. A small caller file there calls `scan.yml` in this repository, pinned by full commit SHA, and the workflow reports back to Verifix with one authenticated HTTPS callback.

## What the workflows do

There are two reusable workflows. `scan.yml` scans a commit, and `verify.yml` checks a proposed fix. The caller file names only `scan.yml`. v0.1.0 (the M1 demo release) ran a stub scan, and the RC1 releases `v0.2.0-rc.1` and `v0.2.0-rc.2` run a real Opengrep scan. None of them has `verify.yml`, and no release with it has been tagged yet.

### Routing

For a release with `verify.yml`, Verifix sends dispatch payload version 2. Its `kind` decides which jobs of `scan.yml` run (Verifix ADR-0035 §3):

| `kind` | What runs |
| --- | --- |
| `verify` | The job `verify` of `scan.yml`. It has no steps: it calls `./.github/workflows/verify.yml`, which GitHub takes from the same commit as `scan.yml`. So one pinned SHA covers both files. `scan` and `report` are skipped |
| Anything else, or none | The jobs `scan` and `report`. Their Validate steps accept only the exact text `scan`. The job `verify` is skipped |

GitHub compares text without regard to case, so `VERIFY` also goes to `verify.yml`, whose Validate steps accept only the exact text `verify`. Every run therefore has a skipped job. Payload version 1 is refused. Only the releases without `verify.yml` accept it.

The calling job has `contents: read` and `id-token: write`, because a called workflow can only keep or reduce the permissions of its caller. No code runs with both: each job in `verify.yml` has one of them.

### Scan

`.github/workflows/scan.yml` scans a commit in two jobs.

**scan** (`contents: read` only, no OIDC access):

1. Checks that the runner is Linux X64. Any other platform fails with `unsupported_runner_arch` before anything is downloaded.
2. Validates the dispatch payload in the event file: exactly the six fields `schema_version` (2), `kind` (`scan`), `scan_job_id`, `commit_sha`, `language_profile` and `nonce`, each value but the nonce in its exact form. The four inputs must equal the dispatched values. A refused value is never printed. `language_profile` is `<ecosystem>-<runtime>` from the supported matrix: `python-3.11`, `python-3.12`, `javascript-20`, `javascript-22`, `java-17` or `java-21`. A `java-*` profile gets the longer Java time limit.
3. Checks out the dispatched commit with `persist-credentials: false`, and confirms that `git rev-parse HEAD` equals it.
4. Enforces the caps of at most 10,000 files and 200 MB. Over a cap, the job fails and no scan runs.
5. Downloads the Opengrep 1.33.1 binary from the Opengrep GitHub release and the Verifix rules bundle from this repository's `rules-<version>` release. Each file must match a SHA-256 pin baked into `scan.yml` before it is made executable, listed or extracted. A mismatch fails the job. The bundle is a plain tar. It is accepted only if:
   - every entry is a regular file with an allowed name, with at most 500 entries and 4 MiB in total;
   - every file matches the bundle's own `MANIFEST.sha256`, and no file is missing from the manifest or extra;
   - its rule-set versions are the ones baked into `scan.yml`.
6. Checks the files Opengrep would scan: Python, JavaScript, TypeScript and Java files, and some executable scripts. Executable scripts without a file extension are scanned only when Opengrep recognizes their first line, and some are not; see verifix #221. Opengrep does not run, and the result is `engine_error`, if one of them is over 1,000,000 bytes, contains a NUL byte or has a path that is not valid UTF-8. The same applies to Python, JavaScript and TypeScript files whose contents are not valid UTF-8; to Python files that declare an encoding other than UTF-8, or use an unusual name for UTF-8, in their first two lines, even if every character in them is ASCII; to files with a line break that Opengrep does not recognize (a carriage return without a line feed in any of the four languages, or a raw U+2028 or U+2029 character in JavaScript or TypeScript); and to a symlink named like a source file that does not lead to a scanned file of the same language or a directory in the checkout. Other files, such as images, lockfiles and compiled binaries, do not normally matter. Some files the engine cannot fully parse may not be reported; see verifix #221. Then runs Opengrep with the Verifix `engines.json` arguments: nosem comments, `.semgrepignore` and git ignores are switched off. It runs only the bundled rules, in an empty working directory with an empty `HOME`. No rule or configuration is read from the repository, and the engine's own output is never printed.
7. Writes a closed results file (ADR-0032): for each finding, only the rule id, the repository-relative path, the start and end lines, and a SHA-256 of the matched text. No source text, snippet or engine message leaves the runner. An engine crash, a timeout, malformed output, an unknown rule id, a file the engine reports as skipped or only partly parsed, or a path Verifix cannot express gives `scan_status: engine_error` with no findings, never `ok`. An `ok` result with no findings means that no bundled rule matched in the files Opengrep scanned, not that the code is free of vulnerabilities; the engine does not report every limit it hits (verifix #221).
8. Uploads the results file as an artifact, and outputs its name, id and SHA-256 digest.

**report** (`id-token: write` only, never checks out code):

1. Validates the payload and the inputs again, in the same way, and the outputs of the scan job.
2. Downloads the artifact by id and checks its SHA-256 against the scan job's output.
3. Checks the results against the closed v2 schema: exact fields, one `opengrep` engine entry at the pinned version, valid paths and lines, no duplicate items, and no findings unless the scan is `ok`.
4. Builds the v2 callback body (`version: 2`, `kind: "scan"`, with `scan_status`, `engines` and `findings`). The nonce is read from the dispatch event, checked against its exact form and masked in the job log.
5. Requests a GitHub OIDC token with audience `verifix:local:actions-callback:v1`.
6. POSTs the body to `https://verifix-cb.protevixinfosec.com/v1/actions/callback`. It retries at most 3 times, only on 5xx or network errors, honouring `Retry-After` and requesting a new token for each attempt.

The callback URL and the audience are constants baked into each release. They are never read from the event or from inputs. This release's hostname is the local demo tunnel, so it pairs with the `local` audience. A production release changes both.

### Trust model and limits

- Everything the scan job produces is attested by the customer's own environment. Code in that job could alter results before upload. The digest check catches only an artifact replaced after upload.
- The OIDC token proves that the callback came from this workflow, at an allow-listed SHA, in the customer's repository, on a GitHub-hosted runner. It does not bind the body to the token.
- Verifix grades results only after it confirms, through the GitHub API, that the run completed successfully.
- No patch is ever merged automatically.

## Bandit for verify jobs

`verify/bandit/bandit.sh` runs Bandit 1.9.4, the second engine for Python findings (Verifix ADR-0011, ADR-0020 and ADR-0030 §7). Only the verify job runs it (see below). Scan jobs never run Bandit.

- `bandit.sh install` checks for CPython 3.12 on x86_64. It then installs `requirements/bandit-1.9.4.lock.txt` from PyPI into a new virtual environment under `RUNNER_TEMP`, with `--require-hashes` and wheels only. If PyPI is unreachable or a hash differs, it fails.
- `bandit.sh run <target> <covered.json> <out.json>` scans the target with the Verifix `engines.json` arguments and `verify/bandit/bandit.ini`. `# nosec` comments, `.bandit` files and other configuration in the repository have no effect.

The output lists each covered file with the check ids, CWE numbers and line numbers Bandit reported. It is a local, interim format, not the callback contract. These make the whole run an error, never a run with no results: a crash, a timeout, too much memory or output, malformed output, a file Bandit could not read or parse, a check that failed inside Bandit, or a `.py` or `.pyw` file that Bandit did not scan. The output of such a run has the same fixed `error_code` as the log. If the target cannot be read, or if one of the two walks of it before Bandit starts takes over 30 seconds, the run is refused and there is no output file.

There is one exception. By default Bandit leaves out every path that contains `.git`, `.hg`, `.svn`, `.bzr`, `.tox`, `.eggs`, `CVS` or `__pycache__`, which includes `.github/`. A covered file there is an error. Any other Python file there is skipped. That does not fail the run, because many ordinary repositories have such files, but the job log names every skipped file and gives the count. The output has only the count, `skipped_count`. When `run_status` is `error`, no name is printed and the count is `null`. Files below a directory named exactly `.git` are Git's own files, not files of the repository, so they are neither named nor counted.

Each name is on its own line after `verifix: bandit skipped: `, sorted by its bytes. ASCII letters, digits, `.`, `_`, `-` and `/` are printed as they are. Every other byte is written as `\xHH`, so a file name cannot start a workflow command or hide text in the log.

The output is first written as `<out.json>.part`. When Bandit reported no error, the script prints the names and the counts, and renames the file to `<out.json>` as its last step. If the log cannot be written, or the script is stopped before that step, there is no `<out.json>`. The line with the counts therefore does not say that the run is ok. Use the exit code and `<out.json>`.

`verify/limits.json` limits the skipped files: how many there are, the bytes of one name and of all printed lines together, and the seconds for the whole step that finds them, which reads Bandit's output, walks the target and compares the two. Over any limit the whole run is an error (`bandit_skipped_limit`), and the list is never cut short. No input, environment variable or repository file changes the limits. If `limits.json` is missing or invalid, the run is refused. `docs/bandit-skipped-limits.md` has the measurements behind the values.

Bandit reads source with the parser of the Python it runs on, which is always 3.12, also for `python-3.11` repositories. The Verifix report must disclose this.

Both commands take an optional last argument, a number of seconds, for a job with little time left. It lowers the time limit of pip (300 seconds) or of the Bandit engine (600 seconds) and can never raise it. The other steps come on top, and some of them have no limit of their own, so `verify/verify.sh` puts a limit around the whole script.

## Scripts of the verify job

These scripts are the stages of the verify job of Verifix ADR-0035. Only `verify.yml` runs them, from the runner bundle (see below). The edit format of the fix bundle is that of Verifix ADR-0036 section 6 (accepted).

- `verify/verify.sh check|apply|sandbox|engines|regression|results` runs the stages of the job. `verify.yml` runs `sandbox` beside `engines`, and `regression` after both have ended. A refused bundle, a failed apply, a failed engine, a sandbox that is not ready or a red test does not fail the job: the stage ends normally and the results file says what happened. All engines share one deadline, 20 minutes after the start of the job. An engine that has no time left is reported as a timeout. A script that reaches its outer limit has no result, which is an error.
- `verify/bundle/bundle.py check|apply` checks a fix bundle and makes the patched tree. The patched tree is a copy of the checkout without `.git`, with the edits; the checkout itself is only read. A bundle that breaks a rule is refused (`bundle_rejected`). So is a fix whose source file is missing, is a symlink, is over 1,000,000 bytes, or is not byte for byte the version that the bundle names (`apply_failed`). Only existing `.py` files can be changed, and never `conftest.py`, `setup.py`, `noxfile.py`, `sitecustomize.py`, `usercustomize.py`, a `.py` file named like a tool configuration (`vitest.config.py`, for example) or whose name starts with `Dockerfile`, or anything under `.github/`, `.circleci/` or a directory named `sitecustomize` or `usercustomize`. Upper and lower case make no difference. The refused names that no accepted ADR has, and the limits of the tree and of a source file, follow Verifix ADR-0041 (accepted). The patched tree appears only when it is complete. `verify/bundle/limits.json` holds the limits, and `tests/fixtures/verify/vector/` one example with its exact result.
- `verify/opengrep/opengrep.sh <target> <covered.json> <out.json> <seconds>` scans the patched tree with Opengrep. Its checks and engine arguments are a byte copy of the scan step in `scan.yml`, and a test fails if the two differ. A covered file counts as scanned only if Opengrep lists it among the files it scanned. Every covered file that Opengrep scans as Python (`.py`, `.pyi` and executable Python scripts) must be UTF-8 and parse with the Python 3 of the runner. Otherwise Opengrep does not run. The scan is then reported as `incomplete` if a file does not pass, its check crashes or reaches its own limit, or the check cannot run (Python is missing, or a limit cannot be set). It is `timeout` if no time is left, and `error` after a fault of the script itself, such as a list of files that is cut short.
- `verify/body/results.py` builds the results file: the callback body of ADR-0035 §4 without the two fields that only the report job can add. A document of an engine that is missing, cut off, contradictory or not exactly as expected is an error in that file, never a pass. `differential` is always `null`, because no such step exists. `verify.yml` calls `verify.sh results regression`. `regression` is then an object, or `null` if the bundle or the apply failed. A result of the regression run that is missing or not exactly as expected is a `setup_error`, never a pass. Without that last word `regression` is always `null`, and the report job refuses the file. `tests/fixtures/verify/results/` has the exact file for every state, every Bandit code and every status of the regression run.

The results file holds the paths of the covered files, rule and check ids, CWE numbers, line numbers, the number of skipped files, and the status and the three counts of the regression run. It has no source text, name of a test, engine message or name of any other file. The log has fixed codes and counts, and the names of skipped files as described above.

### Regression run

After the engines, a verify job installs the dependencies of the repository and runs its tests. **This is the only step that runs code of the repository, and all of that code runs in the sandbox described below.** The design is Verifix ADR-0036 and ADR-0044.

`verify/regression/regression.sh` installs the dependencies of the repository once, on a copy of the patched tree, and runs its tests with pytest at most three times: on the patched tree, on the original one if the first run was red, and on the patched tree again if the second one was green. The install and each run start in the sandbox described below, each with a new copy of its tree. After the install the virtual environment belongs to root and cannot be written in the sandbox. The result is one object with a status and the numbers of passed, failed and skipped tests of the first run:

| Status | When |
| --- | --- |
| `passed` | The first run ended with 0, and its JUnit file is valid, shows no failure and at least one passed test |
| `failed` | Red, green, red, and the same test failed, passed and failed |
| `baseline_failed` | The original tree was red too |
| `flaky` | The third run was green, or no test failed, passed and failed |
| `no_tests` | pytest found no test, or all were skipped |
| `timeout` | The install (300 seconds) or a run (200 seconds) took too long, or there was too little time left to start it |
| `output_capped` | A run printed over 1 MiB, or its JUnit file is over 8 MiB |
| `isolation_failed` | A check of the sandbox failed before the install, or its sandbox did not start |
| `setup_error` | Everything else, such as a failed install, too much memory, or a result that is not clear |

- The repository must have a `requirements.txt` in its root folder. It is installed with `requirements-dev.txt`, `requirements-test.txt` and `requirements-tests.txt`, if they exist, in one call of pip. pytest must be among them. A repository that uses Poetry or uv is a `setup_error`. Python comes from the tool cache of the machine, in the version of the language profile.
- If the install put a copy of a patched file into the virtual environment, the tests could use that copy, so this is a `setup_error`. This holds for a copy of a patched file, and can also hold for an older version of it. A package installed with `-e .` has no such copy.
- `verify/regression/junit.py` reads the JUnit files with the Python of the system, outside the sandbox and without rights. It refuses a file with a document type or an entity. It takes only the counts and, to compare runs, the names and results of the tests.
- No output, name or text of the repository is in the log or in the result.

### Sandbox for customer code

Only the regression run uses the sandbox. `verify/verify.sh sandbox` sets it up and runs its probe.

- `verify/sandbox/sandbox.sh setup|probe|recheck|run|result` starts commands with `systemd-run`, as a user without rights, in a file system that starts empty. `run` refuses every command until root has recorded a finished `setup`, a pass of `probe` and then of `recheck`, and only while the disk image is mounted and `kernel.core_pattern` has the value that `setup` gave it. All three start their process with the same function and the same settings.
- `verify/sandbox/probe.py` makes the five checks of ADR-0036 section 5, inside the sandbox, and their controls outside. Before it gets its input, root reads the blocked and the allowed addresses back from the running sandbox. Both lists must be exact. Before the first command, every failed check, missing control or unexpected end gives `isolation_failed`, and nothing is installed. Once a command has run in the sandbox, a failure gives `setup_error`, because the command could have caused it. If the script itself is killed with `KILL`, it prints no code, but it does not exit with 0. The log has only fixed codes and counts.
- `verify/sandbox/limits.json` holds the limits: memory, processes, the disk image, `/tmp`, `/var/tmp`, `/dev/shm`, and the seconds for the search, the other checks and a stop. It also holds those of the regression run: the seconds for the install and for each run, the time of the job that must stay free, and the sizes of the output and of the JUnit file.

### Runner bundle

A reusable workflow does not bring the other files of its repository along. `runner-bundle/build.sh <out.tar>` therefore packs the fourteen files a verify job needs into one plain tar, with their layout: `verify/verify.sh`, `verify/opengrep/opengrep.sh`, `verify/body/results.py`, `verify/bundle/bundle.py`, `verify/bundle/limits.json`, `verify/bandit/bandit.sh`, `verify/bandit/bandit.ini`, `verify/regression/regression.sh`, `verify/regression/junit.py`, `verify/sandbox/sandbox.sh`, `verify/sandbox/probe.py`, `verify/sandbox/limits.json`, `verify/limits.json` and `requirements/bandit-1.9.4.lock.txt`. The same files always give the same bytes, and `runner-bundle/SHA256` holds the expected hash. The bundle is published as the asset `verifix-runner-<version>.tar` of this repository's `runner-<version>` release. `verify.yml` downloads it and checks the SHA-256 pin baked into the workflow, which must equal `runner-bundle/SHA256`. `docs/RELEASING.md` says how to publish one.

## Verify workflow

`.github/workflows/verify.yml` checks a proposed fix in the customer's own GitHub Actions (Verifix ADR-0030 and ADR-0035). `scan.yml` calls it for a payload of the kind `verify` (see Routing). Verify dispatch is not in use yet. Later, only a repository whose pinned SHA has `verify` in the `kinds` of its allow-list entry may get such a payload. The workflow has two jobs.

**verify** (`contents: read` only, no OIDC access):

1. Checks that the runner is Linux X64, and records when the job started. All engines share one deadline that is counted from then.
2. Reads the nonce and the bundle capability from the dispatch event, checks their exact form and masks both in the job log before it prints anything else. It then checks the event, the eight payload fields (`schema_version` 2, `kind` `verify`, `python-3.11` or `python-3.12`) and that the four inputs equal the dispatched values.
3. Fetches the fix bundle with an empty POST to `https://verifix-cb.protevixinfosec.com/v1/actions/bundle`, a constant baked into the file. It tries again at most 3 times, after 2, 5 and 8 seconds, only when there was no HTTP status or the status was 404 or 5xx, and never after a 200. Redirects are not followed. The bundle is kept only if it is at most 1 MiB and has the dispatched SHA-256.
4. Downloads the runner bundle (see above) and checks its SHA-256 pin before it unpacks it.
5. Checks the fix bundle against its closed format and the path rules.
6. Downloads and checks Opengrep and the rules bundle, with the same script and the same pins as `scan.yml`.
7. Checks out the dispatched commit with `persist-credentials: false`, confirms it, and enforces the same caps as `scan.yml`.
8. Applies the fix to a copy of the checkout.
9. Runs Opengrep and then Bandit on that copy. Beside them it sets up the sandbox and checks it, before any code of the repository runs. The step ends when both have ended.
10. Installs the dependencies of the repository and runs its tests, in the sandbox (see "Regression run").
11. Writes one closed results file and uploads it as `verifix-results-<run attempt>.json`: at most 2 MiB, kept for one day, never overwritten.

Only step 10 runs code of the repository. `differential` is `null` in the results, because no such step exists. The scripts use `sudo` to set up the sandbox, which changes the machine: a system user, a mounted disk image, `kernel.core_pattern`, and some system services that are stopped. They do not undo this, because the machine is used for one job only.

**report** (`id-token: write` only): never checks out code and never gets the fix bundle. It checks its inputs against the event again, downloads the artifact by id, checks its name, size, SHA-256 and closed schema, adds the nonce and the digest, and sends the callback with the same script, URL and audience as `scan.yml`.

A failed job cannot report. So what the results can express is a result, and the job succeeds:

| What happened | Result |
| --- | --- |
| The fix bundle did not arrive, or is not the dispatched one | `verify_status` `failed`, `bundle_fetch_failed` |
| The fix bundle breaks its format, a path rule or the size limit of a patched file | `failed`, `bundle_rejected` |
| The fix does not fit the checked-out commit, or the patched tree is over a limit | `failed`, `apply_failed` |
| Opengrep fails, runs out of time, or cannot scan the tree completely | `ok`, with the engine's status `error`, `timeout` or `incomplete`, and every file `not_scanned` |
| Opengrep does not list a covered file among the files it scanned | `ok`, with that file `not_scanned` |
| Bandit cannot be installed, fails, runs out of time or misses a file | `ok`, with the engine's status and an error code |
| Any end of the regression run, also a sandbox that is not ready or no time left | `ok`, with `regression` and one of its nine statuses (see "Regression run") |

After one of the first three, no later step runs except those that write and upload the results. Everything else fails the job, and nothing is reported: another platform, an invalid payload, a runner bundle, Opengrep or rules file that cannot be fetched or does not match its pin, a failed checkout, another commit, a commit over the caps, a fault of the scripts themselves, a failed upload, or anything the report job refuses. A failure is never reported as clean.

`release-check` fixes the structure of `verify.yml`: its jobs, steps, conditions, expressions, action settings, outputs, URLs, pins and download commands. It does not check what the scripts do otherwise. `tests/verify-workflow.sh` covers that, and `release-check` requires the `unit` job to run it. There the sandbox and the regression run are stand-ins, so the test does not change the machine. `tests/verify-e2e.sh` runs both jobs with the published files and the real engines, and in one case with the real sandbox and the tests of a small project.

## Releasing

The full checklist is in [`docs/RELEASING.md`](docs/RELEASING.md). It includes the **manual cross-repo pin check**: the Opengrep and rules SHA-256 pins and the rule-set versions in `scan.yml` must equal Verifix `packages/scanners/engines.json` and `rules-bundle.json`. Verifix issue #203 tracks automating that check. In short:

1. Merge to `main` through a reviewed pull request, with `release-check` and `fixtures` green.
2. Do the cross-repo pin check on the merged commit and record its full SHA. Customers and Verifix pin this SHA, never the tag.
3. Add the SHA to the Verifix allow-list (`policies/verifix-actions-allowlist.yaml`, owner-approved) **for the local environment only**, naming the planned tag.
4. Pin the SHA in the caller file of the demo repository `verifix-demo-flask`.
5. Pass the tag gate: one real scan run and, for a release that supports verify, one real verify run on that repository, each with status `ok` for every engine, the verify run also with `regression passed`, and each confirmed by Verifix, not only an accepted callback. If one fails, do not tag, and follow the checklist, which says when to withdraw the commit.
6. Tag exactly the allow-listed commit, and record the run in the release notes.

To withdraw a release, remove its allow-list entry, update the Verifix checkout to the merged commit, and restart the API and the worker. Verifix then refuses its callbacks.

`release-check.yml` runs on every push and pull request. It parses the workflows with the runner image's `yq` (v4) and fails when:

- the baked callback hostname and audience do not pair up. A hostname must be in exactly one allow-list in `release-check.yml` and be paired with that list's audience: `local_hosts` (today `verifix-cb.protevixinfosec.com`) with `local`, and `prod_hosts` with `prod`. `prod_hosts` is empty until a production hostname exists, so every prod pairing fails today;
- a workflow has an unexpected shape, for example extra top-level or job keys, flow-style steps, or anchors and aliases;
- `scan.yml` changes in structure:
  - its jobs are not exactly `scan`, `report` and `verify`, or the conditions that route a payload change;
  - the job `verify` is anything but the call of `./.github/workflows/verify.yml` with its two permissions and the four inputs;
  - the permissions, timeouts, concurrency, steps, env, action settings or outputs of the other two change;
  - an expression or a URL is outside its expected place, or a script writes to `GITHUB_ENV`, `GITHUB_PATH`, `GITHUB_STATE` or the summary;
  - a script line that reads the event file or names the nonce is added, changed or removed;
- an action is not `actions/checkout`, `actions/upload-artifact` or `actions/download-artifact`, pinned by full SHA with a version comment;
- a job lacks the expected explicit permissions or a timeout, or `runs-on` is not `ubuntu-24.04`;
- `overwrite: true` is used;
- an expression appears inside a `run:` script;
- a workflow or the caller template uses secrets, in a key or in an expression;
- a workflow or the caller template uses the `github` context other than as `github.<name>`, uses `github.token`, or names the job token's variable in a value or a key (YAML comments are not checked);
- an expression uses the event other than as `github.event.<name>`, or uses the whole `client_payload`, its nonce or its capability;
- a checkout does not have `persist-credentials: false`;
- a workflow or a file under `verify/` names an installer, a download command or a download module of a fixed list outside the exact blocks expected in that file, pipes into a shell or an interpreter, or has a carriage return or a comment that ends in a backslash. Plain comment lines may name these commands;
- `verify/` or `runner-bundle/` holds an unknown file or a link;
- `runner-bundle/build.sh` is not the script pinned by SHA-256 in `release-check.yml`, or `runner-bundle/SHA256` is not exactly 64 lower-case hex digits and a line feed;
- the caller template drifts, or `templates/` holds anything else;
- a job in `fixtures.yml` is added, removed or renamed, does not run exactly its own test scripts, the triggers of `fixtures.yml` change, or a job name in `release-check.yml` changes;
- `.github/workflows` holds an unknown file or a link;
- the scan supply chain drifts:
  - the Opengrep and rules URLs are not the two github.com literals;
  - a pin is not a literal, or the Opengrep pin is not the `engines.json` value;
  - a `chmod` or `tar` comes before the hash check;
  - another scan step downloads, extracts or runs `chmod`;
- the scan job does not start with the platform gate, the timeouts or concurrency change, or the report job checks out code;
- `verify.yml` changes in structure:
  - its jobs are not exactly `verify` and `report`, or their permissions, timeouts, concurrency, steps, conditions, action settings or outputs change;
  - an expression, a URL or a download is outside its expected place;
  - its report job checks out code or names the fix bundle or the runner bundle;
- `verify.yml` differs from `scan.yml` in an action pin, the fetch of Opengrep and the rules, the callback script, the callback URL or the audience, or its bundle URL is not on the callback host;
- the runner bundle in `verify.yml` is not one github.com literal with a literal pin that equals `runner-bundle/SHA256`, or is unpacked before the hash check;
- the script that fetches Opengrep and the rules, or the one that fetches the runner bundle, differs from the text recorded in `release-check.yml` in anything but versions, URLs and pins;
- `scan.yml` names Bandit or pip outside YAML comments, or names a path under `verify/`, the runner bundle, the fix bundle or its capability, also in a comment, or names `verify.yml` anywhere but in the call of the job `verify` and in YAML comments;
- actionlint, which is pinned by version and checksum, reports a problem.

`fixtures.yml` runs the tests in `tests/` against the exact `run:` text of `scan.yml` and `verify.yml`:
- unit tests of `scan.yml` (platform gate, payload and input checks of both jobs, pin refusals, malicious bundles, engine stubs, closed results, parity with the Verifix reference, the report body);
- tests of the `verify.yml` steps, in the same `unit` job: payload and input checks, masking, the downloads, what follows from each failure, the caps, hostile artifacts, the callback body and its sending;
- both jobs of `verify.yml` with the published runner bundle, the real engines and Bandit from PyPI, and in one case the real sandbox with the tests of a small project (`verify-e2e`);
- a real Opengrep scan of `tests/fixtures/repo`, also with `verify/opengrep/opengrep.sh`;
- a self-test that most release-check rules, not all, reject a mutated copy of the repository.

It also tests the Bandit script (`bandit-unit`, `bandit-install`, `bandit-e2e`) and the runner bundle: `verify-unit` checks what is in it, runs the Bandit script from it with a stub engine and tests the other scripts of the verify job with stubs, and `runner-bundle` builds it twice and compares it with the committed SHA-256. `sandbox` tests `verify/sandbox/` and `verify/regression/` with the `systemd` of the real machine, values made up by the test, small projects and suites that attack the run; `verify-unit` runs their tests that need no `systemd`.

**release-check is a guard against mistakes, not the security control.** A pull request can change `release-check.yml` itself. The controls are:

- the reusable-workflow SHA allow-list on the Verifix side. Only a SHA that the owner has reviewed and added is ever accepted;
- the ruleset on `main`: every change goes through a pull request with the required checks green. **It does not require a review.** So the owner's review of a commit before adding its SHA to the allow-list is the review that counts.

Required repository settings:

- a ruleset on `main` that requires a pull request and blocks force pushes and deletion. Required approvals are 0, and review from code owners is not required. `.github/CODEOWNERS` names the code owners for every file (`*`), but no rule requires their approval;
- `unit`, `release-check-selftest`, `policy`, `g4-no-id-token`, `e2e`, `bandit-unit`, `bandit-install`, `bandit-e2e`, `verify-unit` and `runner-bundle` as required checks, with branches up to date before merging. `bandit-install` and `bandit-e2e` need live PyPI, so a PyPI outage blocks merging. `verify-e2e` is not required: it needs downloads, also from PyPI, and a pull request that pins a new runner bundle can only pass it after the release is published. `sandbox` is not required yet: the owner adds it after five green runs in a row;
- tag protection or a ruleset for `v*`;
- private vulnerability reporting enabled.

## Customer setup

1. **Allow these workflows.** If your organization or repository restricts Actions, open Settings > Actions > General and choose to allow actions and reusable workflows created by GitHub. Also allow `Protevix-Infosec/verifix-actions/*`. An entry for `scan.yml` alone may not be enough, because `scan.yml` calls `verify.yml` in the same repository; widen it before you move to a release that has both. The workflows use only `actions/checkout`, `actions/upload-artifact` and `actions/download-artifact`, all pinned by SHA. The jobs also download the pinned Opengrep binary and the Verifix bundles from github.com release assets, so the runner needs outbound access to github.com. A verify job also needs access to `verifix-cb.protevixinfosec.com` for the fix bundle and to PyPI for Bandit and for the dependencies of your repository; every report job sends its callback to that host. Every action in them is pinned to a full-length commit SHA. If you require that with the policy "require actions to be pinned to a full-length commit SHA": it has not been tested whether the policy accepts the call from `scan.yml` to `verify.yml`, which is a local reference to the same commit.
2. **Commit the caller file.** Copy `templates/caller-verifix.yml` to `.github/workflows/verifix.yml` on your default branch, and replace `<FULL_SHA>` with the release SHA Verifix gives you. Do not add triggers, secrets or permissions. Verifix does not compare the whole file with the template. It reads the file on your default branch and looks for exactly one line that pins `scan.yml` by its full SHA, as the `uses` of a job. It sends nothing if it cannot read that line with certainty, or if the SHA is not on its allow-list.
3. **GitHub-hosted runners only.** The workflow uses `ubuntu-24.04`, and Verifix refuses tokens from self-hosted runners.

## Files

- `.github/workflows/scan.yml`: the reusable workflow that the caller file names. It runs scans and routes verify jobs. `tests/unit.sh` and `tests/e2e.sh` test it.
- `.github/workflows/verify.yml`: the verify workflow, which `scan.yml` calls. `tests/verify-workflow.sh` and `tests/verify-e2e.sh` test it; `tests/job.sh` runs its jobs step by step for them.
- `.github/workflows/release-check.yml`: the policy and lint gate for this repository.
- `templates/caller-verifix.yml`: the caller file customers commit.
- `.github/workflows/fixtures.yml` and `tests/`: tests of the workflow scripts, run against the exact `run:` text in `scan.yml` and `verify.yml`.
- `verify/limits.json`: the limits on the files Bandit skips.
- `verify/bandit/`: the Bandit script and its ini. `tests/bandit-unit.sh`, `tests/bandit-install.sh` and `tests/bandit-e2e.sh` test it.
- `verify/verify.sh`, `verify/bundle/`, `verify/opengrep/opengrep.sh` and `verify/body/results.py`: the stages of a verify job, its fix bundle, its Opengrep scan and its results file. `tests/verify-driver.sh`, `tests/verify-bundle.sh`, `tests/verify-opengrep.sh` and `tests/verify-results.sh` test them; `tests/verify-unit.sh` runs all four.
- `verify/regression/`: the regression run and its reader of JUnit files. `tests/regression-unit.sh`, which `tests/verify-unit.sh` runs, and `tests/regression.sh` test it.
- `verify/sandbox/`: the sandbox for customer code, its probe and its limits. Only the regression run uses it. `tests/sandbox-unit.sh`, which `tests/verify-unit.sh` runs, and `tests/sandbox.sh` test it.
- `requirements/`: the hash-locked Bandit requirements and the script that generates them.
- `runner-bundle/build.sh`: builds the runner bundle. `tests/verify-unit.sh` tests it.
- `runner-bundle/SHA256`: the hash the bundle must have. `tests/runner-bundle.sh` checks it.
- `docs/RELEASING.md`: the owner's release checklist, including the manual cross-repo pin check.
- `.github/CODEOWNERS`: code owners for every file.
- `SECURITY.md`: how to report a vulnerability.
