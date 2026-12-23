"""A module planted by a hostile repository. tests/bandit-e2e.sh copies it under
the names of modules that Python, pip and Bandit import. If any of them ever
runs, it leaves a .ran file next to itself and stops the program.
"""

open(__file__ + ".ran", "w").close()
raise SystemExit("planted module ran")
