"""Shared provenance helpers for local verification. No credentials or environment dump."""
import hashlib
import json
from datetime import datetime, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def digest_files(paths, root):
    files = {p.relative_to(root).as_posix(): hashlib.sha256(p.read_bytes()).hexdigest()
             for p in sorted(set(paths))}
    return hashlib.sha256(json.dumps(files, sort_keys=True).encode()).hexdigest()


def fingerprint(root=None):
    root = root or ROOT
    paths = []
    for directory in ['Roost', 'RoostShareExtension', 'RoostActionExtension',
                      'Packages/RoostKit/Sources',
                      'Roost.xcodeproj/xcshareddata']:
        for path in (root / directory).rglob('*'):
            if path.is_file() and '__pycache__' not in path.parts and path.name != '.DS_Store':
                paths.append(path)
    paths += [root / p for p in ['Packages/RoostKit/Package.swift', 'Roost.xcodeproj/project.pbxproj',
                                '.ci-destination']]
    for relative in ('Config/Signing.xcconfig', 'Config/Local.xcconfig',
                     'Roost.xcworkspace/contents.xcworkspacedata',
                     'Packages/RoostKit/Package.resolved',
                     'Roost.xcworkspace/xcshareddata/swiftpm/Package.resolved',
                     'Roost.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved'):
        config = root / relative
        if config.is_file():
            paths.append(config)
    paths += list((root / 'Contracts').rglob('*.json'))
    paths += [p for p in (root / 'scripts').glob('*') if p.suffix in {'.py', '.sh'}]
    return digest_files(paths, root)


def timestamp():
    return datetime.now(timezone.utc).isoformat(timespec='seconds')


def atomic_json(path, value):
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_suffix(path.suffix + '.tmp')
    temporary.write_text(json.dumps(value, indent=2, ensure_ascii=False) + '\n')
    temporary.replace(path)
