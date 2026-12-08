#!/usr/bin/env bash
# Prepares a local CocoaPods `onnxruntime-c` pod directory from Microsoft's
# signed Microsoft.ML.OnnxRuntime NuGet package. Use this with
# `ORT_C_LOCAL_POD_PATH` when download.onnxruntime.ai fails TLS verification
# (https://github.com/microsoft/onnxruntime/issues/34408).
set -euo pipefail

VERSION="1.22.0"
NUPKG_URL="https://api.nuget.org/v3-flatcontainer/microsoft.ml.onnxruntime/${VERSION}/microsoft.ml.onnxruntime.${VERSION}.nupkg"
NUPKG_SHA256="d571e63a2329baacb713f441e65ad75284de354db6e1ac435fe4bebbb417986a"

OUT_DIR="${1:-${ORT_C_LOCAL_POD_PATH:-${TMPDIR:-/tmp}/conduit-onnxruntime-c-${VERSION}}}"
STAMP_FILE="${OUT_DIR}/.onnxruntime-c-stamp"
EXPECTED_STAMP="${VERSION}:${NUPKG_SHA256}"

if [ -f "${STAMP_FILE}" ] && [ "$(cat "${STAMP_FILE}")" = "${EXPECTED_STAMP}" ] && [ -f "${OUT_DIR}/onnxruntime-c.podspec.json" ]; then
  echo "${OUT_DIR}"
  exit 0
fi

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/conduit-ort-XXXXXX")"
trap 'rm -rf "${WORK_DIR}"' EXIT

NUPKG_FILE="${WORK_DIR}/ort.nupkg"
curl -fsSL --retry 3 -o "${NUPKG_FILE}" "${NUPKG_URL}"

ACTUAL_SHA256="$(shasum -a 256 "${NUPKG_FILE}" | awk '{print $1}')"
if [ "${ACTUAL_SHA256}" != "${NUPKG_SHA256}" ]; then
  echo "error: SHA-256 mismatch for ${NUPKG_URL}" >&2
  echo "  expected: ${NUPKG_SHA256}" >&2
  echo "  actual:   ${ACTUAL_SHA256}" >&2
  exit 1
fi

unzip -qo "${NUPKG_FILE}" runtimes/ios/native/onnxruntime.xcframework.zip LICENSE -d "${WORK_DIR}"
unzip -qo "${WORK_DIR}/runtimes/ios/native/onnxruntime.xcframework.zip" -d "${WORK_DIR}"

rm -rf "${OUT_DIR}"
mkdir -p "${OUT_DIR}/Headers"
cp -R "${WORK_DIR}/onnxruntime.xcframework" "${WORK_DIR}/LICENSE" "${OUT_DIR}/"
cp "${WORK_DIR}"/onnxruntime.xcframework/ios-arm64/onnxruntime.framework/Headers/*.h "${OUT_DIR}/Headers/"

cat > "${OUT_DIR}/onnxruntime-c.podspec.json" <<JSON
{
  "name": "onnxruntime-c",
  "version": "${VERSION}",
  "authors": {
    "ONNX Runtime": "onnxruntime@microsoft.com"
  },
  "license": {
    "type": "MIT",
    "file": "LICENSE"
  },
  "homepage": "https://github.com/microsoft/onnxruntime",
  "source": {
    "http": "file:///dev/null"
  },
  "summary": "ONNX Runtime C/C++ Pod",
  "platforms": {
    "ios": "15.1",
    "osx": "13.3"
  },
  "vendored_frameworks": "onnxruntime.xcframework",
  "static_framework": true,
  "weak_frameworks": [
    "CoreML"
  ],
  "source_files": "Headers/*.h",
  "preserve_paths": [
    "LICENSE"
  ],
  "description": "A pod for the ONNX Runtime C/C++ library.",
  "libraries": "c++",
  "pod_target_xcconfig": {
    "OTHER_CPLUSPLUSFLAGS": "-fvisibility=hidden -fvisibility-inlines-hidden"
  }
}
JSON

printf '%s\n' "${EXPECTED_STAMP}" > "${STAMP_FILE}"
echo "${OUT_DIR}"
