#!/bin/bash
# install-agent-sdk.sh: pre-install the Claude Agent SDK for the security-guidance plugin.
#
# The plugin's hooks pick `python3.13` first when it is on PATH, and they skip building their own
# SDK venv when that interpreter can already import `claude_agent_sdk`. uv puts its managed
# Python 3.13 on PATH as ~/.local/bin/python3.13, so this script installs a pinned SDK into that
# interpreter's user site with `uv pip install --target`. It never touches the system Python and
# never installs a Python: without uv, a uv-managed 3.13 that is the `python3.13` on PATH, or an
# enabled user site, it prints why and exits 0. It is idempotent: the pinned version, when it
# imports, is left as is; another version is replaced by the pin, and a pinned install that no
# longer imports is reinstalled. uv config files are ignored (--no-config), so a uv.toml or
# pyproject.toml in the directory this runs in cannot change the install.
# Exit 1 means the install was tried and failed; install.sh treats that as a warning.
set -euo pipefail

SDK_VERSION="0.2.189"
PY_MINOR="3.13"

skip() { echo "agent-sdk: skip: $*"; exit 0; }
fail() { echo "agent-sdk: warning: $*" >&2; exit 1; }

# Exit 0: the pinned version is installed and imports. 4: not installed. 5: another version.
# Anything else (1 on ImportError): the pinned version's metadata is there but the import fails.
SDK_PROBE='import sys
from importlib.metadata import PackageNotFoundError, version
try:
    v = version("claude-agent-sdk")
except PackageNotFoundError:
    sys.exit(4)
if v != sys.argv[1]:
    sys.exit(5)
import claude_agent_sdk'
# -P keeps the working directory off sys.path. PYTHONPATH and PYTHONUSERBASE still apply, as they
# do for the hook when they are set in its environment.
sdk_state() { "$1" -P -c "$SDK_PROBE" "$SDK_VERSION" >/dev/null 2>&1; }

command -v uv >/dev/null 2>&1 || skip "uv not found"
managed="$(uv python find --no-config --managed-python "$PY_MINOR" 2>/dev/null)" ||
  skip "no uv-managed Python $PY_MINOR"
on_path="$(command -v "python$PY_MINOR" 2>/dev/null)" || skip "python$PY_MINOR is not on PATH"
# Reason: the hook runs whatever python3.13 is on PATH; installing for another one would not help.
real_on_path="$(realpath -e -- "$on_path" 2>/dev/null)" || skip "$on_path does not resolve"
real_managed="$(realpath -e -- "$managed" 2>/dev/null)" || skip "$managed does not resolve"
[[ "$real_on_path" == "$real_managed" ]] ||
  skip "python$PY_MINOR on PATH ($on_path) is not the uv-managed one ($managed)"

state=0
sdk_state "$on_path" || state=$?
if [[ "$state" == 0 ]]; then
  echo "agent-sdk: claude-agent-sdk==$SDK_VERSION already importable by $on_path"
  exit 0
fi
# Reason: uv only checks metadata, so a pinned install with missing files needs --reinstall.
reinstall=()
[[ "$state" == 4 || "$state" == 5 ]] || reinstall=(--reinstall)

site="$("$on_path" -P -c 'import site, sys
if not site.ENABLE_USER_SITE:
    sys.exit(3)
print(site.getusersitepackages())' 2>/dev/null)" || skip "the user site of $on_path is disabled"

echo "agent-sdk: installing claude-agent-sdk==$SDK_VERSION into $site${reinstall[*]:+ (reinstall)}"
uv pip install --no-config --no-cache --link-mode=copy "${reinstall[@]}" --python "$managed" \
  --target "$site" "claude-agent-sdk==$SDK_VERSION" || fail "uv pip install failed"
sdk_state "$on_path" ||
  fail "installed, but $on_path still cannot import claude-agent-sdk==$SDK_VERSION"
echo "agent-sdk: installed"
