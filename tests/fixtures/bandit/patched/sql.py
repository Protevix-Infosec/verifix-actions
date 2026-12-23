"""Verifix Bandit fixture: the patched counterpart of vulnerable/sql.py."""


def find_user(conn, name):
    return conn.execute("SELECT id FROM users WHERE name = ?", (name,)).fetchall()


def find_user_fstring(cur, name):
    cur.execute("SELECT id FROM users WHERE name = ?", (name,))
    return cur.fetchall()
