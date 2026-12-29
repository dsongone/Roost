#!/usr/bin/env python3
"""Manage owned local outputs and protect active runs and archives."""
import argparse
import contextlib
import fcntl
import json
import os
import plistlib
import sqlite3
import subprocess
import sys
import time
import uuid
from pathlib import Path

from verification import ROOT, atomic_json, timestamp

GIB = 1024 ** 3
MAX_SUMMARY_BYTES = 2 * 1024 ** 2
MAX_AGE_SECONDS = 7 * 86400
MAX_UI_RUNS = 50
MAX_UI_BYTES = GIB // 2
CANONICAL_CACHES = {'DerivedData', 'ReleaseDerivedData'}
RESULT_PURPOSES = {'release'}
# Historical reports are readable, but only release builds can open new result slots.
EVIDENCE_FILES = {
    'Roost-Host.json', 'Roost-Host-selected.json', 'Roost-Unit.json', 'Roost-Unit-selected.json',
    'release-source.json', 'release-validation.json', 'performance-current.json',
    'Roost-UI.json', 'Roost-UI-selected.json', 'Roost-Perf.json', 'Roost-Perf-selected.json', 'Roost-Smoke.json'}
LOG_FILES = {name + '.log' for name in [
    'portable', 'build', 'host-tests', 'core', 'lint', 'benchmark']}
BUILD_ITEMS = CANONICAL_CACHES | {
    'results', 'exports', 'evidence', 'logs', 'response-reading-benchmark',
    'artifact-roots.json', 'artifacts.lock'}
PROTECTED_EXPORT_SUFFIXES = {'.ipa', '.pkg', '.mobileprovision', '.p12', '.cer'}
SYNTHETIC_ACCOUNTS = {('x', '100001', 'roost_account', 'Synthetic Account'),
                      ('x', '100002', 'roost_account_two', 'Synthetic Account Two'),
                      # DevelopmentRuntimeObservations seeds these before profile enrichment.
                      ('x', '100001', None, None), ('x', '100002', None, None)}


def read_json(path):
    try:
        value = json.loads(path.read_text())
        return value if isinstance(value, dict) else {}
    except (OSError, ValueError):
        return {}


def size(path):
    """du counts allocated blocks, including sparse files correctly. Never follow links."""
    if path.is_symlink() or not path.exists():
        return 0
    return int(subprocess.check_output(['du', '-sk', str(path)], text=True).split()[0]) * 1024


def remove(path, boundary):
    boundary = boundary.resolve()
    if path.is_symlink() or not path.exists() or path.resolve() != path.absolute() \
            or not path.is_relative_to(boundary) or path == boundary:
        raise ValueError('Refusing an unsafe cleanup path: ' + str(path))
    if path.is_file():
        path.unlink()
        return
    if not path.is_dir():
        raise ValueError('Refusing an unknown filesystem object')
    # Native rm handles millions of small build files without a second Python tree walk.
    # Both variants unlink child symlinks and refuse to traverse mounted filesystems.
    flags = ['-rf', '-x'] if sys.platform == 'darwin' else ['-rf', '--one-file-system']
    for attempt in range(3):
        result = subprocess.run(['/bin/rm', *flags, '--', str(path)])
        if result.returncode == 0 and not path.exists():
            return
        if attempt < 2 and path.exists():
            time.sleep(0.2)
    raise ValueError('A mounted subtree or concurrent metadata prevented complete cleanup: ' + str(path))


@contextlib.contextmanager
def project_lock(root=ROOT):
    directory = root / '.build'
    if directory.is_symlink():
        raise ValueError('.build must not be a symbolic link')
    directory.mkdir(exist_ok=True)
    lock = directory / 'artifacts.lock'
    if lock.is_symlink():
        raise ValueError('Artifact lock must not be a symbolic link')
    with lock.open('a') as stream:
        try:
            fcntl.flock(stream, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as error:
            raise ValueError('Another artifact operation/test run is active') from error
        yield


def result_roots(root=ROOT, extra=()):
    roots = {root / '.build/results', *(Path(p).resolve() for p in extra)}
    roots.update(Path(p) for p in read_json(root / '.build/artifact-roots.json').get('roots', []))
    return {p.resolve() for p in roots if p.is_dir() and not p.is_symlink()}


def register_root(path, root=ROOT):
    if path.is_symlink():
        raise ValueError('Result root must not be a symbolic link')
    path.mkdir(parents=True, exist_ok=True)
    roots = sorted(str(p) for p in result_roots(root, [path]))
    atomic_json(root / '.build/artifact-roots.json', {'roots': roots})


def running(path):
    record = read_json(path / 'artifact-run.json')
    if record.get('state') != 'running':
        return False
    try:
        os.kill(int(record['pid']), 0)
        return True
    except (KeyError, ValueError, ProcessLookupError):
        return False
    except PermissionError:
        return True


def choose_expired(paths, protected=(), count=MAX_UI_RUNS, budget=MAX_UI_BYTES,
                   age=MAX_AGE_SECONDS, now=None):
    now = time.time() if now is None else now
    keep, discard, used = [], [], 0
    ordered = sorted(paths, key=lambda p: p.stat().st_mtime, reverse=True)
    # Pinned/current records consume the budget; they are never silently deleted to meet it.
    pinned = [p for p in ordered if p in protected or running(p)]
    used = sum(size(p) for p in pinned)
    keep.extend(pinned)
    for path in ordered:
        if path in pinned:
            continue
        amount = size(path)
        if now - path.stat().st_mtime > age or len(keep) >= count or used + amount > budget:
            discard.append(path)
        else:
            keep.append(path)
            used += amount
    return discard


def result_paths(root=ROOT, extra=()):
    paths = []
    for directory in result_roots(root, extra):
        for path in directory.iterdir():
            if not path.is_dir() or path.is_symlink():
                continue
            record = read_json(path / 'artifact-run.json')
            if record.get('project') == str(root.resolve()) and record.get('purpose') == path.name:
                paths.append(path)
    return paths


def output_slot(purpose, root=ROOT, output_root=None, pid=None, before_replace=None):
    """Replace this project's one current result for a purpose; never adopt unknown contents."""
    if purpose not in RESULT_PURPOSES | {'release-export'}:
        raise ValueError('Output purpose must be one of the fixed project purposes')
    root = root.resolve()
    base = output_root or root / ('.build/exports' if purpose == 'release-export' else '.build/results')
    if base.is_symlink():
        raise ValueError('Output root must not be a symbolic link')
    base = base.resolve()
    path = base / purpose
    previous = [p for p in result_paths(root, [base]) if p.name == purpose]
    if path.exists() and path not in previous:
        if path.is_symlink() or any(path.iterdir()):
            raise ValueError('Refusing to replace unowned output contents')
    if path.is_symlink() or any(running(p) for p in previous):
        raise ValueError('Output is linked or a run is still active')
    if purpose == 'release':
        for existing in {*(previous), *([path] if path.exists() else [])}:
            assert_unsigned_release_slot(existing, root)
    assert_idle()
    if before_replace:
        before_replace()
    for old in previous:
        remove(old, old.parent)
    path.mkdir(parents=True, exist_ok=True)
    atomic_json(path / 'artifact-run.json', {
        'project': str(root), 'purpose': purpose, 'pid': pid or os.getpid(),
        'state': 'running', 'startedAt': timestamp(),
    })
    if purpose != 'release-export':
        register_root(base, root)
    return path


def owned_output_record(path, root=ROOT):
    record = read_json(path / 'artifact-run.json')
    if path.is_symlink() or record.get('project') != str(root.resolve()) \
            or record.get('purpose') != path.name:
        raise ValueError('Only owned current output can be finalized')
    return record


def finish_output(path, status, root=ROOT):
    record = owned_output_record(path, root)
    record.update(state='finished', finishedAt=timestamp(), passed=status == 0, exitCode=status)
    atomic_json(path / 'artifact-run.json', record)


def configured_bundle_identifiers(root=ROOT):
    identifiers = set()
    for rel in ['Config/Signing.xcconfig', 'Config/Local.xcconfig']:
        path = root / rel
        if not path.is_file():
            continue
        for line in path.read_text(encoding='utf-8').splitlines():
            stripped = line.split('//', 1)[0].strip()
            if not stripped or '=' not in stripped:
                continue
            key, value = (part.strip() for part in stripped.split('=', 1))
            if key == 'ROOST_BUNDLE_ID_PREFIX' and value and '$(' not in value:
                identifiers.add(value)
    return identifiers


def unsigned_archive(path, root=ROOT):
    if path.is_symlink() or (path / 'export').exists():
        return False
    try:
        with (path / 'Roost.xcarchive/Info.plist').open('rb') as stream:
            properties = plistlib.load(stream)['ApplicationProperties']
        bundle_id = properties.get('CFBundleIdentifier')
        return bundle_id in configured_bundle_identifiers(root) \
            and not properties.get('SigningIdentity') and not properties.get('Team')
    except (OSError, ValueError, KeyError):
        return False


def has_protected_archive(path, root=ROOT):
    if not path.is_dir() or path.is_symlink():
        return False
    if (path / 'export').exists() or (path / 'Roost.xcarchive').is_symlink():
        return True
    if (path / 'Roost.xcarchive/Info.plist').exists() and not unsigned_archive(path, root):
        return True
    root_archive = path / 'Roost.xcarchive'
    for directory, names, files in os.walk(path, followlinks=False):
        parent = Path(directory)
        for name in names:
            entry = parent / name
            if name in {'export', 'exports'}:
                return True
            if name.endswith('.xcarchive') and entry != root_archive:
                return True
        for name in files:
            if Path(name).suffix.lower() in PROTECTED_EXPORT_SUFFIXES:
                return True
    return False


def assert_unsigned_release_slot(path, root=ROOT):
    if has_protected_archive(path, root):
        raise ValueError('Signed/exported archives are never removed by validation cleanup')


def has_synthetic_run_marker(path):
    marker = path / 'synthetic-run-v1.json'
    if marker.is_symlink() or not marker.is_file():
        return False
    try:
        data = json.loads(marker.read_text())
    except (OSError, ValueError):
        return False
    return (
        isinstance(data, dict)
        and data.get('kind') == 'synthetic-ui-test'
        and isinstance(data.get('runID'), str)
        and data['runID'].upper() == path.name.upper()
    )


def synthetic_store(path):
    try:
        identifier = uuid.UUID(path.name)
        if identifier.version != 4:
            return False
        store = path / 'roost.store'
        if store.is_symlink() or not store.is_file():
            return False
        with contextlib.closing(sqlite3.connect(store.as_uri() + '?mode=ro', uri=True, timeout=0)) as db:
            db.execute('PRAGMA query_only=ON')
            accounts = db.execute(
                'SELECT ZPROVIDER,ZUSERID,ZUSERNAME,ZDISPLAYNAME FROM ZACCOUNTRECORD').fetchall()
        return all(tuple(row) in SYNTHETIC_ACCOUNTS for row in accounts) and (
            bool(accounts) or has_synthetic_run_marker(path)
        )
    except (ValueError, OSError, sqlite3.Error):
        return False


def processes():
    return subprocess.check_output(['ps', '-axww', '-o', 'comm='], text=True).splitlines()


def assert_idle(*, simulator=False):
    for executable in processes():
        name = Path(executable.strip()).name
        if name in {'xcodebuild', 'swift-frontend', 'swift-build', 'swift-test'}:
            raise ValueError('A build/test process is active; do not clean its artifacts')
        if simulator and name == 'Roost':
            raise ValueError('Roost is active; do not clean simulator data')


def simulator_candidates(home=Path.home(), udid=None, root=ROOT):
    if udid is None:
        import apple_environment
        try:
            udid = apple_environment.inspect()['udid']
        except (ValueError, KeyError, OSError, subprocess.CalledProcessError):
            return []
    base = home / f'Library/Developer/CoreSimulator/Devices/{udid}/data/Containers/Data/Application'
    assert_idle(simulator=True)
    bundle_ids = configured_bundle_identifiers(root)
    candidates = []
    for container in base.glob('*'):
        try:
            with (container / '.com.apple.mobile_container_manager.metadata.plist').open('rb') as stream:
                if plistlib.load(stream).get('MCMMetadataIdentifier') not in bundle_ids:
                    continue
        except (OSError, ValueError):
            continue
        data = container / 'Library/Application Support/Roost-UI-Tests'
        paths = [p for p in data.glob('*') if p.is_dir() and not p.is_symlink()
                 and synthetic_store(p)]
        for path in choose_expired(paths, count=MAX_UI_RUNS, budget=MAX_UI_BYTES):
            candidates.append((path, data, 'synthetic UI test data'))
            cache = container / 'Library/Caches/Roost-UI-Tests' / path.name
            if cache.is_dir() and not cache.is_symlink():
                candidates.append((cache, cache.parent, 'synthetic UI test cache'))
    return candidates


def clean(candidates, apply=False):
    counts = {}
    progress = time.monotonic()
    for path, boundary, reason in candidates:
        counts[reason] = counts.get(reason, 0) + 1
        if apply:
            remove(path, boundary)
            if time.monotonic() - progress >= 15:
                print('Cleanup progress: ' + json.dumps(counts), flush=True)
                progress = time.monotonic()
    return counts


def check_output(path, purposes, root):
    record = read_json(path / 'artifact-run.json')
    purpose = path.name
    if purpose not in purposes or path.is_symlink() or not path.is_dir() \
            or record.get('project') != str(root.resolve()) or record.get('purpose') != purpose:
        raise ValueError('Unowned or unexpected output slot: ' + str(path))
    files = {'artifact-run.json', 'release-source.json', 'release-validation.json', 'archive.log',
             'release-export-validation.json', 'export.log'}
    directories = {'Roost.xcarchive'} | ({'export'} if purpose == 'release-export' else set())
    for child in path.iterdir():
        if child.name == '.DS_Store':
            continue
        valid = child.is_file() and child.name in files or child.is_dir() and child.name in directories
        if child.is_symlink() or not valid:
            raise ValueError('Unexpected work layer inside output: ' + str(child))
    if purpose == 'release':
        assert_unsigned_release_slot(path, root)


def check_layout(root=ROOT):
    """Validate managed output slots without traversing caches."""
    build = root / '.build'
    if build.is_symlink():
        raise ValueError('.build must be a real directory')
    if not build.exists():
        return
    if not build.is_dir():
        raise ValueError('.build must be a real directory')
    for path in build.iterdir():
        if path.name not in BUILD_ITEMS:
            continue
        if path.is_symlink():
            raise ValueError('Local artifact slots must not be symbolic links: ' + path.name)
        directory = path.name in BUILD_ITEMS - {'artifact-roots.json', 'artifacts.lock'}
        if not (path.is_dir() if directory else path.is_file()):
            raise ValueError('Invalid artifact slot type: ' + path.name)
    for name, allowed in [('evidence', EVIDENCE_FILES), ('logs', LOG_FILES),
                          ('response-reading-benchmark', {'main.swift', 'benchmark'})]:
        for path in (build / name).glob('*'):
            if path.name == '.DS_Store':
                continue
            if path.name not in allowed or not path.is_file() or path.is_symlink():
                raise ValueError('Unexpected retained record: ' + str(path.relative_to(root)))
            if name == 'evidence':
                if path.stat().st_size > MAX_SUMMARY_BYTES or not isinstance(json.loads(path.read_text()), dict):
                    raise ValueError('Verification summaries must be JSON objects of at most 2 MiB: ' + path.name)
    for name, purposes in [('results', RESULT_PURPOSES),
                           ('exports', {'release-export'})]:
        for path in (build / name).glob('*'):
            if path.name == '.DS_Store':
                continue
            check_output(path, purposes, root)
    retained = result_paths(root)
    if len({p.name for p in retained}) != len(retained):
        raise ValueError('A purpose has more than one current output directory')
    for path in retained:
        check_output(path, RESULT_PURPOSES, root)


def finish_task(root=ROOT, apply=False):
    """Discard temporary records after their useful conclusions have been consolidated."""
    check_layout(root)
    assert_idle()
    paths = result_paths(root)
    exports = list((root / '.build/exports').glob('*'))
    if any(running(path) for path in paths + exports):
        raise ValueError('A verification run is active; its records cannot be discarded')
    build = root / '.build'
    for release_slot in {*(p for p in paths if p.name == 'release'), build / 'results/release'}:
        if release_slot.exists():
            assert_unsigned_release_slot(release_slot, root)
    candidates = [(path, path.parent, 'temporary external result') for path in paths
                  if not path.is_relative_to(build)]
    for name in ['results', 'logs', 'response-reading-benchmark',
                 'artifact-roots.json']:
        path = build / name
        if path.exists():
            candidates.append((path, build, 'completed task records'))
    for name in CANONICAL_CACHES:
        path = build / name / 'Logs'
        if path.exists():
            candidates.append((path, path.parent, 'compiler run logs'))
    for directory in [root / 'scripts']:
        path = directory / '__pycache__'
        if path.exists():
            if path.is_symlink() or any(p.name != '.DS_Store' and (p.is_symlink() or not p.is_file() or p.suffix != '.pyc')
                                        for p in path.iterdir()):
                raise ValueError('Unknown contents in Python cache: ' + str(path))
            candidates.append((path, directory, 'Python bytecode cache'))
    return clean(candidates, apply)


def prepare(root=ROOT):
    assert_idle()
    check_layout(root)


def finish_archive(path, status, root=ROOT):
    if path != root.resolve() / '.build/results/release' or path.is_symlink():
        raise ValueError('Only the current unsigned release output can be finalized')
    assert_unsigned_release_slot(path, root)
    owned_output_record(path, root)
    source = read_json(path / 'release-source.json')
    if status == 0:
        if not unsigned_archive(path, root):
            raise ValueError('Refusing to remove a signed, exported or unknown archive')
        validation = read_json(path / 'release-validation.json')
        source_digest = source.get('sourceDigest')
        validation_digest = validation.get('sourceDigest')
        if validation.get('status') != 'passed' \
                or not isinstance(source_digest, str) or not source_digest \
                or not isinstance(validation_digest, str) or validation_digest != source_digest:
            raise ValueError('Release validation/source summary must exist and match before removing an archive')
        for name, data in [('release-source.json', source), ('release-validation.json', validation)]:
            atomic_json(root / '.build/evidence' / name, data)
        remove(path / 'Roost.xcarchive', path)
    else:
        atomic_json(root / '.build/evidence/release-validation.json', {
            'sourceDigest': source.get('sourceDigest'), 'status': 'failed', 'exitCode': status,
            'recordedAt': timestamp(),
        })
    finish_output(path, status, root)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--apply', action='store_true', help='delete the listed eligible artifacts')
    parser.add_argument('--simulator-ui', action='store_true', help='include proven synthetic data; never boot a device')
    parser.add_argument('--result-root', type=Path, action='append', default=[])
    parser.add_argument('--check', '--check-layout', action='store_true', help='validate owned output slots')
    parser.add_argument('--finish-task', action='store_true', help='discard temporary records after updating owning docs; add --apply to delete')
    parser.add_argument('--prepare', action='store_true', help='check active tasks and output slots before a build')
    parser.add_argument('--start-output', metavar='PURPOSE', help='replace one current output by purpose')
    parser.add_argument('--pid', type=int, help='owner process for a shell output slot')
    parser.add_argument('--finish-output', type=Path)
    parser.add_argument('--finish-archive', type=Path)
    parser.add_argument('--status', type=int, default=0)
    args = parser.parse_args()
    try:
        if args.check:
            check_layout()
            print('PASS: local artifact slots')
            return 0
        with project_lock():
            if args.finish_task:
                counts = finish_task(apply=args.apply)
                print(('Removed' if args.apply else 'Dry run') + ': ' + json.dumps(counts))
            elif args.start_output:
                if len(args.result_root) > 1:
                    raise ValueError('One output root is allowed')
                prepare()
                def invalidate_release():
                    if args.start_output == 'release':
                        atomic_json(ROOT / '.build/evidence/release-validation.json', {
                            'status': 'running', 'recordedAt': timestamp(),
                        })
                print(output_slot(args.start_output, output_root=next(iter(args.result_root), None),
                                  pid=args.pid, before_replace=invalidate_release))
            elif args.finish_output:
                finish_output(args.finish_output.resolve(), args.status)
            elif args.finish_archive:
                finish_archive(args.finish_archive.resolve(), args.status)
            elif args.prepare:
                for directory in args.result_root:
                    register_root(directory)
                prepare()
            elif args.simulator_ui:
                candidates = simulator_candidates()
                if args.apply:
                    assert_idle(simulator=True)
                counts = clean(candidates, apply=args.apply)
                print(('Removed' if args.apply else 'Dry run') + ': ' + json.dumps(counts))
            else:
                parser.error('select a check, output operation, --finish-task or --simulator-ui')
        return 0
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        print('FAIL: ' + str(error))
        return 1


if __name__ == '__main__':
    raise SystemExit(main())
