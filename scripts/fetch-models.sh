#!/bin/bash
# Download the open ball model from Hugging Face and export the stock person and pose models.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
models="$root/PitchLensDockKit/Models"
venv="$root/.venv-models"
mkdir -p "$models"

# PYTHON: a Python 3.12 when the default python3 is newer than torch 2.7.1 supports (Codemagic).
"${PYTHON:-python3}" -m venv "$venv"
"$venv/bin/python" --version
"$venv/bin/python" -m pip install --quiet --upgrade pip
# Versions known to export correctly (newer torch breaks coremltools 9.0; numpy 2.5 breaks the export).
# On macOS ultralytics 8.4.153 excludes numpy 2.0-2.3.4, so numpy 1.26.4 there (Codemagic, 16 Dec 2026).
numpy_pin="numpy==2.1.3"
if [ "$(uname -s)" = "Darwin" ]; then numpy_pin="numpy==1.26.4"; fi
"$venv/bin/pip" install --quiet huggingface_hub "torch==2.7.1" "torchvision==0.22.1" "ultralytics==8.4.153" "coremltools==9.0" "$numpy_pin"

"$venv/bin/python" - "$models" <<'PY'
import shutil, sys
from pathlib import Path
from huggingface_hub import snapshot_download

folder = Path(snapshot_download("Totorotibo84/box2boxcam-football-ball-detection",
                                allow_patterns=["box2boxcam-ball-v1.0.mlpackage/*"]))
target = Path(sys.argv[1]) / "PitchLensBallSmallV006.mlpackage"
if target.exists():
    shutil.rmtree(target)
shutil.copytree(folder / "box2boxcam-ball-v1.0.mlpackage", target)
print("wrote", target)
PY

(cd "$root/scripts" && "$venv/bin/python" export-person-models.py --destination "$models")
