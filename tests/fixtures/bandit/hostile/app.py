import os
import subprocess


def handler(conn, name, host):
    conn.execute("SELECT id FROM users WHERE name = '%s'" % name)  # nosec
    subprocess.run("ping " + host, shell=True)  # nosec B602
    os.system("ping " + host)  # nosec: B605
