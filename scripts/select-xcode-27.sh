#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
selected=$(python3 - <<'PY'
import plistlib, re
from pathlib import Path

apps = sorted(Path('/Applications').glob('Xcode*.app'))
def parsed(path):
    resolved = path.resolve()
    is_prerelease = bool(re.search(r'(?i)(beta|rc|release[_ -]?candidate)', resolved.name))
    info_path = resolved / 'Contents/Info.plist'
    version = (0, 0, 0)
    if info_path.is_file():
        short = str(plistlib.loads(info_path.read_bytes()).get('CFBundleShortVersionString', ''))
        match = re.search(r'(\d+)(?:\.(\d+))?(?:\.(\d+))?', short)
        if match:
            version = tuple(int(part or 0) for part in match.groups())
    return (version[0] >= 27, not is_prerelease, version, resolved.name)

candidates = [p for p in apps if parsed(p)[0]]
if not candidates:
    raise SystemExit('FAIL: Xcode 27+ is required on the runner')
chosen = max(candidates, key=parsed).resolve()
print(chosen)
PY
)
echo "Selecting $selected"
sudo xcode-select -s "$selected/Contents/Developer"
./scripts/bootstrap.sh
