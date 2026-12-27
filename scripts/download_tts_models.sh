#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
MODELS_DIR="${ROOT_DIR}/DuoReader/Resources/TTSModels"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

mkdir -p "${MODELS_DIR}/kokoro-v1_1-zh" "${MODELS_DIR}/piper-chaowen"

echo "==> [1/2] Downloading Kokoro v1.1-zh int8 neural TTS model (~168 MB)..."
KOKORO_TAR="${TMP_DIR}/kokoro-int8-multi-lang-v1_1.tar.bz2"
curl -fL --retry 3 -o "$KOKORO_TAR" \
  "https://github.com/k2-fsa/sherpa-onnx/releases/download/tts-models/kokoro-int8-multi-lang-v1_1.tar.bz2"
tar -xjf "$KOKORO_TAR" -C "$TMP_DIR"

KOKORO_SRC="${TMP_DIR}/kokoro-int8-multi-lang-v1_1"
cp -f \
  "${KOKORO_SRC}/model.int8.onnx" \
  "${KOKORO_SRC}/voices.bin" \
  "${KOKORO_SRC}/tokens.txt" \
  "${KOKORO_SRC}/lexicon-zh.txt" \
  "${KOKORO_SRC}/lexicon-us-en.txt" \
  "${KOKORO_SRC}/phone-zh.fst" \
  "${KOKORO_SRC}/date-zh.fst" \
  "${KOKORO_SRC}/number-zh.fst" \
  "${MODELS_DIR}/kokoro-v1_1-zh/"

echo "==> [2/2] Downloading Piper Chaowen int8 Chinese MALE TTS model (~20 MB)..."
PIPER_TAR="${TMP_DIR}/vits-piper-zh_CN-chaowen-medium-int8.tar.bz2"
curl -fL --retry 3 -o "$PIPER_TAR" \
  "https://github.com/k2-fsa/sherpa-onnx/releases/download/tts-models/vits-piper-zh_CN-chaowen-medium-int8.tar.bz2"
tar -xjf "$PIPER_TAR" -C "$TMP_DIR"

PIPER_SRC="${TMP_DIR}/vits-piper-zh_CN-chaowen-medium-int8"
cp -f \
  "${PIPER_SRC}/zh_CN-chaowen-medium.onnx" \
  "${PIPER_SRC}/tokens.txt" \
  "${PIPER_SRC}/lexicon.txt" \
  "${PIPER_SRC}/phone.fst" \
  "${PIPER_SRC}/date.fst" \
  "${PIPER_SRC}/number.fst" \
  "${MODELS_DIR}/piper-chaowen/"

echo "✅ Done! Offline Chinese MALE TTS models installed in: ${MODELS_DIR}"
ls -lh "${MODELS_DIR}/kokoro-v1_1-zh/model.int8.onnx" "${MODELS_DIR}/piper-chaowen/zh_CN-chaowen-medium.onnx"
