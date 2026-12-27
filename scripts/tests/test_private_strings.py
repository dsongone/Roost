import importlib.util
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

SCRIPTS = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('private_strings', SCRIPTS / 'check-private-strings.py')
checker = importlib.util.module_from_spec(spec)
spec.loader.exec_module(checker)

# Built at runtime so this file never contains a value the rules would flag.
SECRET = 'maintainer-' + 'only-' + 'marker'
ADDRESS = '.'.join(['192', '168', '7', '20'])
GIT_ENV = {'GIT_CONFIG_NOSYSTEM': '1', 'GIT_CONFIG_GLOBAL': os.devnull,
           'GIT_AUTHOR_NAME': 'Roost', 'GIT_AUTHOR_EMAIL': 'roost@example.invalid',
           'GIT_COMMITTER_NAME': 'Roost', 'GIT_COMMITTER_EMAIL': 'roost@example.invalid'}


def clean_git_env(**extra):
    env = {name: value for name, value in os.environ.items() if not name.startswith('GIT_')}
    env.update(GIT_ENV)
    env.update(extra)
    return env


class PrivateStringTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.root = Path(self.directory.name) / 'repo'
        self.root.mkdir()
        self.env = patch.dict(os.environ, clean_git_env(), clear=True)
        self.env.start()
        self.git('init', '-q', '--initial-branch=main')
        self.listing = Path(self.directory.name) / 'private-strings.txt'
        self.listing.write_text('# comment\n\n' + SECRET.upper() + '\nre:case-[0-9]{4}\n')

    def tearDown(self):
        self.env.stop()
        self.directory.cleanup()

    def git(self, *args):
        return subprocess.run(['git', *args], cwd=self.root, check=True, capture_output=True, text=True)

    def commit(self, name, text, message='change'):
        (self.root / name).write_text(text)
        self.git('add', name)
        self.git('commit', '-q', '-m', message)
        return self.git('rev-parse', 'HEAD').stdout.strip()

    def rules(self):
        return checker.load_private_rules(self.listing, self.root)[0]

    def test_tree_reports_private_and_builtin_hits_by_label_only(self):
        self.commit('notes.md', f'clean\nsee {SECRET}\nmirror http://{ADDRESS}:3000\ncase-2048\n')
        hits = list(checker.scan_tree(self.rules(), self.root))
        self.assertEqual(hits, [('notes.md:2', 'private list line 3'),
                                ('notes.md:3', 'private-ipv4'),
                                ('notes.md:4', 'private list line 4')])

    def test_synthetic_credentials_versions_and_missing_list_pass(self):
        self.commit('Source.swift', 'let header = "Bearer AAAAAAAAAAAAAAAAAAAAASYNTHETIC%3DSyntheticWebClientToken0123"\n'
                    'let version = "110.192.168.1.4"\nlet cookie = "auth_token=[redacted]"\n')
        self.assertEqual(list(checker.scan_tree([], self.root)), [])
        self.assertEqual(checker.load_private_rules(Path(self.directory.name) / 'missing', self.root), ([], False))

    def test_ignored_env_file_values_become_private_rules(self):
        (self.root / '.env.local-test').write_text('ACCOUNT_EMAIL="person@example.org"\nSHORT=abc\n')
        (self.root / '.env.example').write_text('ACCOUNT_EMAIL=placeholder@example.org\n')
        rules, found = checker.load_private_rules(Path(self.directory.name) / 'missing', self.root)
        self.assertTrue(found)
        self.assertEqual([label for label, _ in rules], ['.env.local-test line 1'])
        self.commit('README.md', 'contact person@example.org\n')
        self.assertEqual(list(checker.scan_tree(rules, self.root)), [('README.md:1', '.env.local-test line 1')])

    def test_commit_scan_catches_values_removed_before_the_push_and_messages(self):
        base = self.commit('a.txt', 'clean\n')
        self.commit('a.txt', f'clean\n{SECRET}\n')
        self.commit('a.txt', 'clean\n', message=f'Verified on {SECRET}')
        self.assertEqual(list(checker.scan_tree(self.rules(), self.root)), [])
        hits = [label for _, label in checker.scan_commits([f'{base}..HEAD'], self.rules(), self.root)]
        self.assertEqual(hits, ['private list line 3', 'private list line 3'])
        locations = [location for location, _ in checker.scan_commits([f'{base}..HEAD'], self.rules(), self.root)]
        self.assertTrue(locations[0].endswith(' message') and locations[1].endswith(' a.txt'))

    def test_pre_push_rejects_a_private_value_in_any_pushed_commit(self):
        scripts = self.root / 'scripts'
        scripts.mkdir()
        for name in ['pre-push', 'check-private-strings.py']:
            shutil.copy2(SCRIPTS / name, scripts / name)
        self.git('add', 'scripts')
        self.git('commit', '-q', '-m', 'scripts')
        self.commit('a.txt', f'{SECRET}\n')
        head = self.commit('a.txt', 'clean\n')
        result = subprocess.run(['bash', str(scripts / 'pre-push'), 'origin', 'https://example.invalid/r.git'],
                                input=f'refs/heads/main {head} refs/heads/main {"0" * 40}\n', cwd=self.root,
                                capture_output=True, text=True,
                                env={**os.environ, 'ROOST_PRIVATE_STRINGS': str(self.listing)})
        self.assertEqual(result.returncode, 1)
        self.assertIn('private list line 3', result.stderr)
        self.assertNotIn(SECRET, result.stdout + result.stderr)


    def test_commit_msg_hook_rejects_private_values_in_the_message_or_staged_changes(self):
        scripts = self.root / 'scripts'
        scripts.mkdir()
        for name in ['commit-msg', 'check-private-strings.py']:
            shutil.copy2(SCRIPTS / name, scripts / name)
        message = self.root / '.git' / 'COMMIT_EDITMSG'

        def hook(text):
            message.write_text(text)
            return subprocess.run(['bash', str(scripts / 'commit-msg'), '.git/COMMIT_EDITMSG'], cwd=self.root,
                                  capture_output=True, text=True,
                                  env={**os.environ, 'ROOST_PRIVATE_STRINGS': str(self.listing)})

        self.git('add', 'scripts')
        self.assertEqual(hook('Add scripts\n# ' + SECRET + ' in a comment line is ignored\n').returncode, 0)
        rejected = hook(f'Verified on {SECRET}\n')
        self.assertEqual(rejected.returncode, 1)
        self.assertIn('commit message line 1: private list line 3', rejected.stderr)
        (self.root / 'b.txt').write_text(f'mirror {ADDRESS}\n')
        self.git('add', 'b.txt')
        staged = hook('Add notes\n')
        self.assertEqual(staged.returncode, 1)
        self.assertIn('staged b.txt: private-ipv4', staged.stderr)
        self.assertNotIn(SECRET, rejected.stdout + rejected.stderr + staged.stdout + staged.stderr)

    def test_secret_matching_paths_are_redacted_across_tree_staged_and_commit_scans(self):
        scripts = self.root / 'scripts'
        scripts.mkdir()
        for name in ['commit-msg', 'pre-push', 'check-private-strings.py']:
            shutil.copy2(SCRIPTS / name, scripts / name)
        self.git('add', 'scripts')
        base = self.commit('safe.txt', 'clean\n')

        # 1. Both filename and content hit, filename-only hit, and safe path content-only hit.
        secret_file = f'dir-{SECRET}.txt'
        ip_file = f'host-{ADDRESS}.txt'
        name_only_file = f'only-name-{SECRET}.txt'
        (self.root / secret_file).write_text(f'body {SECRET}\n')
        (self.root / ip_file).write_text(f'mirror {ADDRESS}\n')
        (self.root / name_only_file).write_text('completely clean body\n')
        (self.root / 'safe.txt').write_text(f'safe file hit {SECRET}\n')
        self.git('add', secret_file, ip_file, name_only_file, 'safe.txt')

        # Staged scan via commit-msg hook.
        message = self.root / '.git' / 'COMMIT_EDITMSG'
        message.write_text('Add files\n')
        staged = subprocess.run(
            ['bash', str(scripts / 'commit-msg'), '.git/COMMIT_EDITMSG'],
            cwd=self.root, capture_output=True, text=True,
            env={**os.environ, 'ROOST_PRIVATE_STRINGS': str(self.listing)},
        )
        self.assertEqual(staged.returncode, 1)
        self.assertIn('staged <redacted-path #1>: private list line 3', staged.stderr)
        self.assertIn('staged <redacted-path #2>: private-ipv4', staged.stderr)
        self.assertIn('staged path: private list line 3', staged.stderr)
        self.assertIn('staged safe.txt: private list line 3', staged.stderr)
        for sensitive in (SECRET, ADDRESS):
            self.assertNotIn(sensitive, staged.stdout + staged.stderr)

        # Commit the staged files, then verify tree scan and commit scan (including CLI output).
        self.git('commit', '-q', '-m', 'add sensitive paths')
        head = self.git('rev-parse', 'HEAD').stdout.strip()

        tree_hits = list(checker.scan_tree(self.rules(), self.root))
        self.assertIn(('<redacted-path #1>:1', 'private list line 3'), tree_hits)
        self.assertIn(('<redacted-path #2>:1', 'private-ipv4'), tree_hits)
        self.assertIn(('safe.txt:1', 'private list line 3'), tree_hits)
        self.assertGreaterEqual(sum(1 for loc, _ in tree_hits if loc.startswith('tracked path #')), 3)
        tree_cli = subprocess.run(
            ['python3', str(scripts / 'check-private-strings.py')],
            cwd=self.root, capture_output=True, text=True,
            env={**os.environ, 'ROOST_PRIVATE_STRINGS': str(self.listing)},
        )
        self.assertEqual(tree_cli.returncode, 1)
        self.assertIn('safe.txt:1: private list line 3', tree_cli.stderr)
        for sensitive in (SECRET, ADDRESS):
            self.assertNotIn(sensitive, tree_cli.stdout + tree_cli.stderr)

        commit_cli = subprocess.run(
            ['python3', str(scripts / 'check-private-strings.py'), '--commits', f'{base}..{head}'],
            cwd=self.root, capture_output=True, text=True,
            env={**os.environ, 'ROOST_PRIVATE_STRINGS': str(self.listing)},
        )
        self.assertEqual(commit_cli.returncode, 1)
        self.assertIn('<redacted-path #1>: private list line 3', commit_cli.stderr)
        self.assertIn('<redacted-path #2>: private-ipv4', commit_cli.stderr)
        self.assertIn('safe.txt: private list line 3', commit_cli.stderr)
        for sensitive in (SECRET, ADDRESS):
            self.assertNotIn(sensitive, commit_cli.stdout + commit_cli.stderr)

        # Also verify a standalone filename-only commit (clean content) is rejected without echoing.
        before_name_only = self.commit(f'clean-name-{ADDRESS}.txt', 'nothing secret in body\n')
        name_only_tree = list(checker.scan_tree(self.rules(), self.root))
        self.assertTrue(any(loc.startswith('tracked path #') and label == 'private-ipv4'
                            for loc, label in name_only_tree))
        name_only_commit = subprocess.run(
            ['python3', str(scripts / 'check-private-strings.py'), '--commits', f'{head}..{before_name_only}'],
            cwd=self.root, capture_output=True, text=True,
            env={**os.environ, 'ROOST_PRIVATE_STRINGS': str(self.listing)},
        )
        self.assertEqual(name_only_commit.returncode, 1)
        self.assertIn('path: private-ipv4', name_only_commit.stderr)
        self.assertNotIn(ADDRESS, name_only_commit.stdout + name_only_commit.stderr)

    def test_added_lines_starting_with_double_plus_are_scanned_and_do_not_overwrite_path(self):
        base = self.commit('notes.txt', '-- old header-like line\n')
        # Replace with lines that become `--- ` and `+++ ` in unified diff hunks.
        (self.root / 'notes.txt').write_text(f'++ {SECRET}\n++ {ADDRESS}\nplain {SECRET}\n')
        self.git('add', 'notes.txt')

        message = self.root / '.git' / 'COMMIT_EDITMSG'
        message.write_text('Update notes\n')
        staged_hits = list(checker.scan_pending_commit(message, self.rules(), self.root))
        self.assertEqual(staged_hits, [
            ('staged notes.txt', 'private list line 3'),
            ('staged notes.txt', 'private-ipv4'),
            ('staged notes.txt', 'private list line 3'),
        ])
        for location, _ in staged_hits:
            self.assertNotIn(SECRET, location)
            self.assertNotIn(ADDRESS, location)

        self.git('commit', '-q', '-m', 'add double-plus lines')
        self.commit('notes.txt', 'cleaned again\n')
        commit_hits = list(checker.scan_commits([f'{base}..HEAD'], self.rules(), self.root))
        self.assertEqual(len(commit_hits), 3)
        self.assertEqual([label for _, label in commit_hits],
                         ['private list line 3', 'private-ipv4', 'private list line 3'])
        for location, _ in commit_hits:
            self.assertTrue(location.endswith(' notes.txt'), location)
            self.assertNotIn(SECRET, location)
            self.assertNotIn(ADDRESS, location)

    def test_clean_git_env_isolates_from_external_git_index_and_worktree_vars(self):
        with tempfile.TemporaryDirectory() as outer_dir:
            outer = Path(outer_dir)
            ext_repo = outer / 'external-repo'
            ext_repo.mkdir()
            ext_env = clean_git_env()
            subprocess.run(['git', 'init', '-q', '--initial-branch=main', str(ext_repo)],
                           check=True, env=ext_env)
            (ext_repo / 'tracked.txt').write_text('external\n')
            subprocess.run(['git', 'add', 'tracked.txt'], cwd=ext_repo, check=True, env=ext_env)
            subprocess.run(['git', 'commit', '-q', '-m', 'external initial'], cwd=ext_repo,
                           check=True, env=ext_env)
            ext_head_before = subprocess.check_output(
                ['git', 'rev-parse', 'HEAD'], cwd=ext_repo, text=True, env=ext_env).strip()
            ext_index_before = (ext_repo / '.git/index').read_bytes()
            ext_config_before = (ext_repo / '.git/config').read_bytes()
            alt_index = outer / 'alternate.index'
            self.assertFalse(alt_index.exists())

            polluted = {
                'GIT_INDEX_FILE': str(alt_index),
                'GIT_DIR': str(ext_repo / '.git'),
                'GIT_WORK_TREE': str(ext_repo),
            }
            with patch.dict(os.environ, polluted):
                # Re-run actual PrivateStringTests setUp/commit/tearDown inside a polluted parent env.
                nested = PrivateStringTests('test_tree_reports_private_and_builtin_hits_by_label_only')
                nested.setUp()
                try:
                    nested.test_tree_reports_private_and_builtin_hits_by_label_only()
                finally:
                    nested.tearDown()

            self.assertFalse(alt_index.exists())
            ext_head_after = subprocess.check_output(
                ['git', 'rev-parse', 'HEAD'], cwd=ext_repo, text=True, env=ext_env).strip()
            self.assertEqual(ext_head_after, ext_head_before)
            self.assertEqual((ext_repo / '.git/index').read_bytes(), ext_index_before)
            self.assertEqual((ext_repo / '.git/config').read_bytes(), ext_config_before)

if __name__ == '__main__':
    unittest.main()
