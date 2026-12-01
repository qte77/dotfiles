#!/bin/bash
# install-agent-sdk.sh: pre-install the Claude Agent SDK for the security-guidance plugin.
#
# The plugin's hooks pick `python3.13` first when it is on PATH, and they skip building their own
# SDK venv when that interpreter can already import `claude_agent_sdk`. uv puts its managed
# Python 3.13 on PATH as ~/.local/bin/python3.13, so this script installs a pinned SDK into that
# interpreter's user site with `uv pip install --target`. It never touches the system Python and
# never installs a Python: without uv, a uv-managed 3.13 that is the `python3.13` on PATH, or an
# enabled user site, it prints why and exits 0. It is idempotent: an importable SDK is left as is.
# Exit 1 means the install was tried and failed; install.sh treats that as a warning.
set -euo pipefail

SDK_VERSION="0.2.189"
PY_MINOR="3.13"

skip() { echo "agent-sdk: skip: $*"; exit 0; }
fail() { echo "agent-sdk: warning: $*" >&2; exit 1; }

# -P keeps the working directory off sys.path, so only the interpreter's own paths count.
sdk_imports() { "$1" -P -c 'import claude_agent_sdk' >/dev/null 2>&1; }

command -v uv >/dev/null 2>&1 || skip "uv not found"
managed="$(uv python find --managed-python "$PY_MINOR" 2>/dev/null)" ||
  skip "no uv-managed Python $PY_MINOR"
on_path="$(command -v "python$PY_MINOR" 2>/dev/null)" || skip "python$PY_MINOR is not on PATH"
# Reason: the hook runs whatever python3.13 is on PATH; installing for another one would not help.
real_on_path="$(realpath -e -- "$on_path" 2>/dev/null)" || skip "$on_path does not resolve"
real_managed="$(realpath -e -- "$managed" 2>/dev/null)" || skip "$managed does not resolve"
[[ "$real_on_path" == "$real_managed" ]] ||
  skip "python$PY_MINOR on PATH ($on_path) is not the uv-managed one ($managed)"

if sdk_imports "$on_path"; then
  echo "agent-sdk: already importable by $on_path"
  exit 0
fi

site="$("$on_path" -P -c 'import site, sys
if not site.ENABLE_USER_SITE:
    sys.exit(3)
print(site.getusersitepackages())' 2>/dev/null)" || skip "the user site of $on_path is disabled"

echo "agent-sdk: installing claude-agent-sdk==$SDK_VERSION into $site"
uv pip install --no-cache --link-mode=copy --python "$managed" --target "$site" \
  "claude-agent-sdk==$SDK_VERSION" || fail "uv pip install failed"
sdk_imports "$on_path" || fail "installed, but $on_path still cannot import claude_agent_sdk"
echo "agent-sdk: installed"
