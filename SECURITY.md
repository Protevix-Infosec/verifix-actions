# Security policy

## Reporting a vulnerability

Please report security issues in this repository privately, through GitHub's private vulnerability reporting: open the repository's **Security** tab and choose **Report a vulnerability**. Do not open a public issue or pull request for a suspected vulnerability.

Include the affected file and release SHA, what an attacker could do, and steps to reproduce. Never include real tokens, nonces or customer data. Redact them.

We will acknowledge your report, investigate, and keep you informed. A confirmed issue in a released workflow is handled by publishing a fixed release and withdrawing the affected SHA from the Verifix allow-list, which stops Verifix accepting its callbacks.

## Scope

In scope: the workflows and templates in this repository and how they handle inputs, tokens, artifacts and the callback. Out of scope: vulnerabilities in GitHub Actions itself or in `actions/*` actions. Report those to GitHub.
