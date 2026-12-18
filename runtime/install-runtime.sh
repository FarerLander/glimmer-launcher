#!/bin/zsh
# Installs Meta's muse-inference runtime into ~/Muse-Glimmer for Glimmer Launcher.
#
#   1. creates a Python 3.12 virtual environment (needs `uv`: https://docs.astral.sh/uv/)
#   2. downloads Meta's official macOS wheel from github.com/meta-models/muse-inference
#      and verifies its build provenance with `gh attestation verify` if `gh` is installed
#   3. copies glimmer.toml and start.sh (existing files are kept)
#   4. optionally downloads the recommended model (~16 GB): pass --pull
#
# Override the wheel with MUSE_WHEEL_URL=... if Meta publishes a newer release.
set -euo pipefail

TARGET="$HOME/Muse-Glimmer"
HERE="${0:A:h}"
WHEEL_URL="${MUSE_WHEEL_URL:-https://github.com/meta-models/muse-inference/releases/download/v0.1.0rc5/muse_inference-0.1.0rc5-py3-none-macosx_26_0_arm64.whl}"
WHEEL="${WHEEL_URL:t}"

[[ "$(uname -m)" == "arm64" ]] || { echo "Apple silicon required."; exit 1; }
MACOS_MAJOR_MINOR=$(sw_vers -productVersion | awk -F. '{printf "%d%02d", $1, $2}')
(( MACOS_MAJOR_MINOR >= 2602 )) || { echo "macOS 26.2 or newer required."; exit 1; }
command -v uv >/dev/null || { echo "uv not found. Install: curl -LsSf https://astral.sh/uv/install.sh | sh"; exit 1; }

mkdir -p "$TARGET/wheel"
cd "$TARGET"

echo "→ Python environment"
[[ -d .venv ]] || uv venv --python 3.12 .venv

echo "→ Downloading $WHEEL"
curl -fL --progress-bar -o "wheel/$WHEEL" "$WHEEL_URL"
shasum -a 256 "wheel/$WHEEL"

if command -v gh >/dev/null; then
  echo "→ Verifying build provenance"
  gh attestation verify "wheel/$WHEEL" --repo meta-models/muse-inference \
    || { echo "Provenance check failed – aborting."; exit 1; }
else
  echo "! gh not installed – skipping provenance check."
fi

echo "→ Installing muse-inference"
uv pip install --python .venv/bin/python "wheel/$WHEEL"

for f in glimmer.toml start.sh; do
  if [[ -e "$f" ]]; then echo "  keeping existing $f"; else cp "$HERE/$f" "$f"; fi
done
chmod +x start.sh

if [[ "${1:-}" == "--pull" ]]; then
  echo "→ Downloading the recommended model (~16 GB)"
  .venv/bin/muse-inference pull glimmer
fi

echo "Done. Runtime: $TARGET"
echo "Open Glimmer Launcher and pick or download a model."
