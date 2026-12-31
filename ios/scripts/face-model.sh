#!/usr/bin/env bash
# Loads the model that compares faces and turns it into ios/FaceModel/FaceModel.mlpackage.
# It only gets into the app with APP_FACE_MODEL = YES in Config/Brand.xcconfig. What is known about
# its license is in ios/README.md, read that before you give the app to anybody.
# Needs uv (https://docs.astral.sh/uv/) and about 1.5 GB for the tools, which are deleted afterwards.
set -euo pipefail
cd "$(dirname "$0")/.."

revision=3d7082438a6e4551e840c9b2bb60b71e8da4b524
source="https://huggingface.co/opencv/face_recognition_sface/resolve/$revision/face_recognition_sface_2021dec.onnx"
checksum=0ba9fbfa01b5270c96627c4ef784da859931e02f04419c829e83484087c34e79

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

curl --fail --location --silent --show-error --proto '=https' --proto-redir '=https' --max-filesize 60000000 --output "$work/model.onnx" "$source"
echo "$checksum  $work/model.onnx" | shasum -a 256 --check --status || { echo "The file is not the expected one. Nothing was changed." >&2; exit 1; }

uv venv --quiet --python 3.11 "$work/tools"
uv pip install --quiet --python "$work/tools/bin/python" coremltools==9.0 torch==2.7.0 onnx==1.24.0 numpy==2.4.6 pillow
"$work/tools/bin/python" -I scripts/face-model/convert.py "$work/model.onnx" "$work/FaceModel.mlpackage"

rm -rf FaceModel/FaceModel.mlpackage
mv "$work/FaceModel.mlpackage" FaceModel/FaceModel.mlpackage
du -sh FaceModel/FaceModel.mlpackage
