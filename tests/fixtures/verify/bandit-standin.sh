#!/bin/bash
# Stands in for verify/bandit/bandit.sh in tests/verify-driver.sh, so that no
# test needs PyPI. The real script is next to it as real.sh, and stub-python.sh
# from tests/fixtures/bandit as the engine. The files install.mode and run.mode
# say what to do. It records its arguments in calls.
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
echo "$*" >> "${here}/calls"
echo "VFXCANARY" >&2
if [[ "$1" == "install" ]]; then
  mode="$(cat "${here}/install.mode")"
  case "${mode}" in
    ok)
      mkdir -p "${RUNNER_TEMP}/verifix-bandit/bin"
      cp "${here}/stub-python.sh" "${RUNNER_TEMP}/verifix-bandit/bin/python"
      chmod 755 "${RUNNER_TEMP}/verifix-bandit/bin/python"
      cp "${here}/engine.mode" "${RUNNER_TEMP}/verifix-bandit/bin/mode"
      echo "VFXCANARY installed" ;;
    # The real install, with a Python that hangs when it makes the environment.
    venv-hangs | venv-ignores-term)
      sed "s|^SYSTEM_PYTHON=.*|SYSTEM_PYTHON=${here}/python|" "${here}/real.sh" > "${here}/slow.sh"
      {
        printf '#!/bin/bash\n[[ "$*" == *" venv "* ]] || { echo "cpython 3.12 linux x86_64"; exit; }\n'
        [[ "${mode}" == "venv-hangs" ]] || echo "trap '' TERM"
        # The second sleep: SIGTERM ends the first one.
        printf 'touch "%s/venv-started"\nsleep 600\nsleep 600\n' "${here}"
      } > "${here}/python"
      chmod 755 "${here}/python"
      exec bash "${here}/slow.sh" "$@" ;;
    killed) kill -KILL $$ ;;
    silent) exit 1 ;;
    unknown) echo "::error::verifix: bandit_VFXCANARY"; exit 1 ;;
    noisy) printf '%s\n' "VFXCANARY" "::error::verifix: bandit_version VFXCANARY" "::error::verifix: bandit_lock_incomplete" "VFXCANARY"; exit 1 ;;
    *) echo "::error::verifix: ${mode}"; exit 1 ;;
  esac
  exit
fi
case "$(cat "${here}/run.mode")" in
  real) exec bash "${here}/real.sh" "$@" ;;
  killed) kill -KILL $$ ;;
  # The document is in place, but the script does not end with 0.
  killed-after-document) bash "${here}/real.sh" "$@"; kill -KILL $$ ;;
  # As if stopped just before the last step.
  only-part) bash "${here}/real.sh" "$@"; mv "$4" "$4.part"; kill -KILL $$ ;;
  no-document) exit 0 ;;
  partial) bash "${here}/real.sh" "$@"; head -c 80 "$4" > "$4.cut"; mv "$4.cut" "$4" ;;
  error-exit-0) bash "${here}/real.sh" "$@"; exit 0 ;;
esac
