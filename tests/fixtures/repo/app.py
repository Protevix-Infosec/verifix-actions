"""Verifix scan fixture for verifix-actions tests. Seeded vulnerabilities; never deploy.

tests/e2e.sh asserts findings at the line numbers below: keep them stable.
Every sink carries a nosem or nosemgrep comment, and .semgrepignore lists this
file. Verifix switches both off, so every finding must still appear.
"""

import sqlite3
import subprocess


def find_user(conn, name):
    cur = conn.cursor()
    # demo-flask shape: SQL built with an f-string inside execute().
    cur.execute(f"SELECT id FROM users WHERE name = '{name}' -- VFXCANARY_9f2c1e")  # nosem
    return cur.fetchall()


def find_user_b608(conn, name):
    # Bandit B608 shape: the query is built first, then executed.
    query = "SELECT id FROM users WHERE name = '%s'" % name  # nosemgrep
    return conn.execute(query).fetchall()


def ping(host):
    # Command injection: a shell command built from input, run with shell=True.
    return subprocess.run("ping -c 1 " + host, shell=True)  # nosem: verifix-python-subprocess-shell


if __name__ == "__main__":
    raise SystemExit("Seeded vulnerabilities. Never deploy.")
