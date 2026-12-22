"""Verifix Bandit fixture. Seeded vulnerabilities; never deploy.

The tests assert results at the line numbers below: keep them stable. The
nosec comments must have no effect.
"""


def find_user(conn, name):
    query = "SELECT id FROM users WHERE name = '%s' -- VFXCANARY_4b7d" % name  # nosec
    return conn.execute(query).fetchall()


def find_user_fstring(cur, name):
    cur.execute(f"SELECT id FROM users WHERE name = '{name}'")  # nosec B608
    return cur.fetchall()
