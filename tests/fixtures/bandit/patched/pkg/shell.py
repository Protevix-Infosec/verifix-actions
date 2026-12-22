"""Verifix Bandit fixture: the patched counterpart of vulnerable/pkg/shell.py."""

import subprocess


def ping(host):
    return subprocess.run(["/usr/bin/ping", "-c", "1", "--", host], check=False)


def lookup(host):
    return subprocess.run(["/usr/bin/nslookup", "--", host], check=False)
