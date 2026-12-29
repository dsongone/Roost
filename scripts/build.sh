#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
python3 scripts/local_artifacts.py --prepare
ROOST_DESTINATION="$(python3 scripts/apple_environment.py --destination)"
# Xcode can sync catalog metadata even when compiler extraction is disabled.
finish() {
  local status=$?
  python3 scripts/string_catalogs.py || status=$?
  python3 scripts/local_artifacts.py --check || status=$?
  exit "$status"
}
trap finish EXIT
xcodebuild build -workspace Roost.xcworkspace -scheme Roost -configuration Debug \
  -disableAutomaticPackageResolution \
  -destination "$ROOST_DESTINATION" \
  -derivedDataPath .build/DerivedData CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=-
