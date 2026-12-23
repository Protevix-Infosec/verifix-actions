"""Verifix Bandit fixture. Seeded vulnerabilities; never deploy."""

import os
import subprocess


def ping(host):
    return subprocess.run("ping -c 1 VFXCANARY_4b7d " + host, shell=True)  # nosec


def lookup(host):
    return os.system("nslookup " + host)  # nosec B605
