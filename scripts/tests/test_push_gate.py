import importlib.util
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

SCRIPTS = Path(__file__).resolve().parents[1]
if str(SCRIPTS) not in sys.path:
    sys.path.insert(0, str(SCRIPTS))
spec = importlib.util.spec_from_file_location('install_hooks', SCRIPTS / 'install-hooks.py')
installer = importlib.util.module_from_spec(spec)
spec.loader.exec_module(installer)

ORIGIN = 'https://example.invalid/owner/Roost.git'
OID = 'a' * 40


def clean_git_env(**extra):
    env = {name: value for name, value in os.environ.items() if not name.startswith('GIT_')}
    env.update(GIT_CONFIG_NOSYSTEM='1', GIT_CONFIG_GLOBAL=os.devnull)
    env.update(extra)
    return env


class PushGateTests(unittest.TestCase):
    def push(self, remote, url, update):
        # Only rejections are exercised: an accepted push would run the portable checks recursively.
        return subprocess.run(['bash', str(SCRIPTS / 'pre-push'), remote, url], input=update + '\n',
                              cwd=SCRIPTS.parent, capture_output=True, text=True, env=clean_git_env())

    def test_deleting_main_is_rejected(self):
        result = self.push('origin', ORIGIN, f'(delete) {"0" * 40} refs/heads/main {OID}')
        self.assertEqual(result.returncode, 1)
        self.assertIn('FAIL', result.stderr)

    def test_installation_is_idempotent_and_preserves_existing_user_hooks(self):
        with tempfile.TemporaryDirectory() as directory, \
                patch.dict(os.environ, clean_git_env(), clear=True):
            root = Path(directory)
            subprocess.run(['git', 'init', '-q', '--initial-branch=main', str(root)], check=True)
            (root / 'scripts').mkdir()
            for name in installer.HOOKS:
                target = root / 'scripts' / name
                target.write_text('#!/bin/bash\nexit 0\n')
                target.chmod(0o755)
            hook = root / '.git/hooks/pre-push'
            hook.write_text('existing user hook')
            with self.assertRaises(ValueError):
                installer.install(root)
            self.assertEqual(hook.read_text(), 'existing user hook')
            self.assertFalse((root / '.git/hooks/commit-msg').is_symlink())
            hook.unlink()
            self.assertEqual(installer.install(root), 'installed')
            self.assertEqual(installer.install(root), 'already installed')
            for name in installer.HOOKS:
                self.assertEqual((root / '.git/hooks' / name).resolve(), (root / 'scripts' / name).resolve())
            subprocess.run(['git', 'config', 'core.hooksPath', 'user-hooks'], cwd=root, check=True)
            with self.assertRaises(ValueError):
                installer.install(root)
            self.assertFalse((root / 'user-hooks').exists())

    def test_installation_test_is_isolated_from_inherited_git_dir_and_index_env(self):
        with tempfile.TemporaryDirectory() as outer_dir:
            outer = Path(outer_dir)
            ext_repo = outer / 'external-repo'
            ext_repo.mkdir()
            ext_env = clean_git_env(
                GIT_AUTHOR_NAME='Roost', GIT_AUTHOR_EMAIL='roost@example.invalid',
                GIT_COMMITTER_NAME='Roost', GIT_COMMITTER_EMAIL='roost@example.invalid',
            )
            subprocess.run(['git', 'init', '-q', '--initial-branch=main', str(ext_repo)],
                           check=True, env=ext_env)
            (ext_repo / 'tracked.txt').write_text('external\n')
            subprocess.run(['git', 'add', 'tracked.txt'], cwd=ext_repo, check=True, env=ext_env)
            subprocess.run(['git', 'commit', '-q', '-m', 'external'], cwd=ext_repo,
                           check=True, env=ext_env)
            ext_hook = ext_repo / '.git/hooks/pre-push'
            ext_hook.write_text('external hook\n')
            ext_index_before = (ext_repo / '.git/index').read_bytes()
            ext_config_before = (ext_repo / '.git/config').read_bytes()
            ext_head_before = subprocess.check_output(
                ['git', 'rev-parse', 'HEAD'], cwd=ext_repo, text=True, env=ext_env).strip()
            alt_index = outer / 'alternate.index'

            with patch.dict(os.environ, {
                'GIT_DIR': str(ext_repo / '.git'),
                'GIT_WORK_TREE': str(ext_repo),
                'GIT_INDEX_FILE': str(alt_index),
            }):
                self.test_installation_is_idempotent_and_preserves_existing_user_hooks()

            self.assertFalse(alt_index.exists())
            self.assertEqual(ext_hook.read_text(), 'external hook\n')
            self.assertFalse((ext_repo / '.git/hooks/commit-msg').exists())
            self.assertEqual((ext_repo / '.git/index').read_bytes(), ext_index_before)
            self.assertEqual((ext_repo / '.git/config').read_bytes(), ext_config_before)
            ext_head_after = subprocess.check_output(
                ['git', 'rev-parse', 'HEAD'], cwd=ext_repo, text=True, env=ext_env).strip()
            self.assertEqual(ext_head_after, ext_head_before)


if __name__ == '__main__':
    unittest.main()
