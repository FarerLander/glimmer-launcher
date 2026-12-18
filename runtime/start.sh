#!/bin/zsh
# Starts Meta's muse-inference server with the selected Glimmer model.
# Settings: glimmer.toml (same folder)
# API (OpenAI-compatible): http://127.0.0.1:8000/v1
# Stop: Ctrl+C
cd "${0:A:h}"
source .venv/bin/activate
exec muse-inference serve --config "$PWD/glimmer.toml" "$@"
