#!/usr/bin/env bash
# Loads SigLIP 2, which knows what pictures and German or English text mean, and turns it into ios/MeaningModel.
# It gets into the app with APP_MEANING_MODEL = YES in Config/Brand.xcconfig. License and size are in ios/README.md.
# Needs uv (https://docs.astral.sh/uv/), 8 GB of memory and about 5 GB on the disk, which are free again afterwards. Takes up to half an hour.
set -euo pipefail
cd "$(dirname "$0")/.."

revision=75de2d55ec2d0b4efc50b3e9ad70dba96a7b2fa2
source="https://huggingface.co/google/siglip2-base-patch16-224/resolve/$revision"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/source" "$work/MeaningModel"

load() {
  curl --fail --location --silent --show-error --proto '=https' --proto-redir '=https' --max-filesize 1600000000 --output "$work/source/$1" "$source/$1"
  echo "$2  $work/source/$1" | shasum -a 256 --check --status || { echo "$1 is not the expected file. Nothing was changed." >&2; exit 1; }
}
load config.json fe8b5fe6d5734360678fd71c11c21e1ea3364bd8598d34295d9206335973ffd7
load tokenizer.json cb9140fae3ac5122c972d37adf83e1248471a38147ad76f8215c8872c6fd8322
load model.safetensors 612923381c76ec5a9bed335d1c48827e3f2e506ac31b044b63b2031fadee6a0b

uv venv --quiet --python 3.11 "$work/tools"
uv pip install --quiet --python "$work/tools/bin/python" coremltools==9.0 torch==2.7.0 transformers==4.57.6 safetensors==0.8.0 numpy==2.2.6 scikit-learn==1.9.1 kmeans1d==0.5.1 pillow==13.0.0
"$work/tools/bin/python" -I scripts/meaning-model/convert.py "$work/source" scripts/meaning-model/words.txt "$work/MeaningModel"
cp scripts/meaning-model/words.txt "$work/MeaningModel/MeaningWords.txt"

mkdir -p MeaningModel
for part in MeaningTexts.mlpackage MeaningPictures.mlpackage MeaningWords.txt; do
  rm -rf "MeaningModel/$part"
  mv "$work/MeaningModel/$part" "MeaningModel/$part"
done
du -sh MeaningModel
