# Measurements for the limits on skipped files

`verify/limits.json` limits the Python files that Bandit skips by default (see "Bandit for verify jobs" in the README). This file records what the limits were measured against, with Bandit 1.9.4 from the lock. Unless another date is given, that was on 2026-12-23, with the script at the change that added the limits.

Environment: Ubuntu 24.04 in Docker on a 12-core laptop, not a GitHub runner. Times on a runner will differ.

## Public repositories

The repositories were only scanned. No code from them was run, and nothing from them is copied here.

| Repository               | Commit                                     | Licence                 | Python files | Skipped | Longest name | All names   | Listing, median and highest of 5 |
| ------------------------ | ------------------------------------------ | ----------------------- | ------------ | ------- | ------------ | ----------- | -------------------------------- |
| `psf/requests`           | `76dfda3dbbe33933fa68700320ad889a3b97aa6a` | Apache-2.0              | 37           | 0       | -            | 0 bytes     | 37 ms, 40 ms                     |
| `pallets/flask`          | `49943b5a94413a530761350f04e896f76e8d620e` | BSD-3-Clause            | 83           | 0       | -            | 0 bytes     | 39 ms, 40 ms                     |
| `adeyosemanputra/pygoat` | `2aa4cc14f251e4a780e94e200aed6b36a5b15c21` | MIT                     | 116          | 0       | -            | 0 bytes     | 38 ms, 51 ms                     |
| `fportantier/vulpy`      | `5249cc8b05a1c37f6b2f757b1cf16a509c327122` | MIT                     | 57           | 0       | -            | 0 bytes     | 33 ms, 34 ms                     |
| `django/django`          | `bb4be85f88aa6535bcebf2cf2f7ea5661d8b45b5` | BSD-3-Clause            | 2,943        | 0       | -            | 0 bytes     | 130 ms, 171 ms                   |
| `pytorch/pytorch`        | `40769101ec3e1170ce9ecbda5a26c64edb2d8823` | BSD-3-Clause style text | 5,070        | 57      | 59 bytes     | 2,223 bytes | 150 ms, 179 ms                   |

"All names" is each escaped name plus one byte, which is what `skipped_total_bytes` limited on that day. It now limits the whole lines in the log: the 25 bytes of `verifix: bandit skipped: `, the escaped name and a line feed. For `pytorch/pytorch` that is 3,648 bytes, calculated from the measured list (57 × 25 more). The repositories were not measured again. The listing step was run on its own, on Bandit's real output for each repository, and its list matched a separate count.

The whole script ends with `ok` for the first four. For the last two it ends with an error before the listing step, whatever the limits are:

- `django/django`: `bandit_file_skipped`. Bandit cannot parse `tests/test_runner_apps/tagged/tests_syntax_error.py`.
- `pytorch/pytorch`: `bandit_internal_error`. One of Bandit's checks fails on `test/cpython/v3_13/test_fstring.py`.

## Generated folders

The whole script with real Bandit, except for the time limit:

| Limit                                     | Just below     | At the limit | Just above                                       |
| ----------------------------------------- | -------------- | ------------ | ------------------------------------------------ |
| `skipped_files`, 1,000                    | 999: ok        | 1,000: ok    | 1,001: `bandit_skipped_limit`                    |
| `skipped_name_bytes`, 1,024               | 1,023: ok      | 1,024: ok    | 1,025: `bandit_skipped_limit`                    |
| `skipped_total_bytes`, 262,144            | 262,143: ok    | 262,144: ok  | 262,145: `bandit_skipped_limit`                  |
| `skipped_seconds`, 30 (listing step only) | 28 s delay: ok | Not measured | 32 s delay: over the limit, stopped after 30.0 s |

The first three rows were measured again on 2026-12-25, in the same kind of environment, with the script that counts whole lines and prints the names in the log. The results are the same. Each `ok` run printed every skipped file. Each run over a limit printed none.

For the time limit, `find` was held up on purpose, because no real tree came close: walking a tree of 1,000,000 other files took 0.7 to 0.8 s.

## The two walks before Bandit starts

The script also walks the target twice before it starts Bandit: once to see that every directory can be read, and once to look for special files. Each walk has 30 seconds (`BANDIT_WALK_TIMEOUT_S` in the script). On 2026-12-25, in a tree of 1,000,000 other files, the first took 0.6 to 0.8 s and the second 0.6 to 1.1 s, in three runs.
