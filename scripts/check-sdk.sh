#!/bin/sh
# macOS SDK 헤더에서 어댑터(Sources/MediaCore/ImageCaptureAdapter.swift)가 사용하는 API를 확인한다.
set -eu
SDK="$(xcrun --sdk macosx --show-sdk-path)"
ICC="$SDK/System/Library/Frameworks/ImageCaptureCore.framework/Headers"
echo "SDK: $SDK"
for pat in \
  'requestDownload' 'requestDeleteFiles' 'requestReadData' 'ICDownloadSidecarFiles' \
  'ICDeleteSuccessful' 'isAccessRestrictedAppleDevice' 'fingerprint' 'exifCreationDate' 'pairedRawImage' \
  'sidecarFiles' 'deviceDidBecomeReadyWithCompleteContentCatalog' \
  'cameraDeviceDidEnableAccessRestriction' 'didReceiveThumbnail' 'ICCameraDeviceCanDeleteOneFile' \
  'browsedDeviceTypeMask' 'UUIDString'; do
  printf '\n== %s\n' "$pat"
  out=$(grep -n "$pat" "$ICC"/*.h | head -5 || true)
  [ -n "$out" ] && echo "$out" || echo "  (not found — adapter needs updating)"
done
