import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]


def audit(root):
    return subprocess.run(
        [sys.executable, '-I', str(HERE / 'audit.py'), '--root', str(root)],
        capture_output=True, text=True, check=False,
    )


class Audit(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.catalog = self.root / 'catalog'
        self.catalog.mkdir()
        audit_dir = self.root / 'tools' / 'egress-audit'
        audit_dir.mkdir(parents=True)
        self.policy = audit_dir / 'telemetry-policy.md'
        self.policy.write_bytes((HERE / self.policy.name).read_bytes())
        self.ledger = audit_dir / 'allowed.json'
        self.ledger.write_text('[]\n', encoding='utf-8')

    def assert_clean(self, root, count):
        result = audit(root)
        self.assertEqual((result.returncode, result.stdout, result.stderr),
                         (0, f'egress audit: {count} call sites checked\n', ''))

    def test_planted_timeout_wrapped_gh_is_unlisted(self):
        self.assert_clean(self.root, 0)
        (self.catalog / 'sample.sh').write_text(
            '#!/bin/sh\nresult=$(timeout 40 gh pr list --repo example-org/example-repo)\n',
            encoding='utf-8',
        )
        result = audit(self.root)
        self.assertEqual(result.returncode, 1, 'audit accepted an unlisted timeout-wrapped gh call')
        self.assertEqual(result.stdout, '')
        self.assertRegex(result.stderr, r'\Aunlisted: catalog/sample\.sh:2 gh pr [0-9a-f]{16}-1\n\Z')

    def test_multiline_shell_arguments_and_configured_helper(self):
        (self.catalog / 'sample.sh').write_text(
            "#!/bin/sh\n"
            "result=$(gh api graphql -f 'query=\n"
            "query { viewer { login } }')\n"
            "facts=$($deadline sh \"$helper\" inspect)\n"
            "printf '%s' 'gh api example'\n",
            encoding='utf-8',
        )
        result = audit(self.root)
        self.assertEqual((result.returncode, result.stdout), (1, ''))
        lines = result.stderr.splitlines()
        self.assertEqual(len(lines), 2)
        self.assertRegex(lines[0], r'^unlisted: catalog/sample\.sh:2 gh api [0-9a-f]{16}-1$')
        self.assertRegex(lines[1], r'^unlisted: catalog/sample\.sh:4 sh \(configured helper\) [0-9a-f]{16}-1$')

    def assert_unlisted(self, script, line, call):
        (self.catalog / 'sample.sh').write_text(script, encoding='utf-8')
        result = audit(self.root)
        self.assertEqual((result.returncode, result.stdout), (1, ''), result.stdout)
        self.assertRegex(result.stderr, rf'\Aunlisted: catalog/sample\.sh:{line} {call} [0-9a-f]{{16}}-1\n\Z')

    def test_configured_helper_with_shell_options(self):
        for command, shell in (
            ('due=$(sh -- "$helper" spec "$spec" </dev/null)', 'sh'),
            ('sh "${helper}" spec "$spec"', 'sh'),
            ('sh -e "$helper" spec "$spec"', 'sh'),
            ('bash -eu -- "$helper" spec "$spec"', 'bash'),
            ('dash -o errexit "$helper" spec "$spec"', 'dash'),
            ('ksh "$helper" spec "$spec"', 'ksh'),
            ('zsh -- "$helper" spec "$spec"', 'zsh'),
            ('/bin/sh -- "$helper" spec "$spec"', 'sh'),
        ):
            with self.subTest(command=command):
                self.assert_unlisted(command + '\n', 1, rf'{shell} \(configured helper\)')

    def test_iterated_timeout_and_variable_wrappers(self):
        for command in (
            'timeout -k 5 40 gh pr list',
            'timeout -s TERM 40 gh pr list',
            'timeout -vk5 -sTERM 40 gh pr list',
            'timeout --signal TERM --kill-after 5 --foreground 40 gh pr list',
            'timeout --signal=TERM --kill-after=5 --preserve-status -- 1.5m gh pr list',
            'timeout 40 env FOO=1 gh pr list',
            'timeout "$t" gh pr list',
            'timeout "${t}" gh pr list',
            '$deadline gh pr list',
            '"${deadline}" gh pr list',
            'env -i -u EXAMPLE command -p timeout 40 exec gh pr list',
            'timeout 40 timeout 30 gh pr list',
            'timeout "$t" sh -- "$helper" spec "$spec"',
        ):
            with self.subTest(command=command):
                call = r'sh \(configured helper\)' if ' "$helper"' in command else 'gh pr'
                self.assert_unlisted(command + '\n', 1, call)

    def test_inline_python_uses_the_python_scanner_and_shell_line_numbers(self):
        for script, line, call in (
            ("printf '%s' '{}' | python3 -I -c '\n"
             'import urllib.request\n'
             'urllib.request.urlopen("https://example.invalid/")\n'
             "'\n", 3, r'urllib\.request\.urlopen'),
            ("printf '%s' '{}' | env EXAMPLE=1 python3 -I \\\n"
             "  -c '\n"
             'import subprocess\n'
             'subprocess.run(["git", "fetch"])\n'
             "' example\n", 4, 'git fetch'),
            ('/usr/bin/python3.12 -Ic \'import socket; socket.socket()\'\n', 1, r'socket\.socket'),
            ('python -c\'import urllib.request; urllib.request.urlopen("https://example.invalid/")\'\n',
             1, r'urllib\.request\.urlopen'),
        ):
            with self.subTest(script=script):
                self.assert_unlisted(script, line, call)

    def test_malformed_inline_python_is_refused_at_the_shell_line(self):
        (self.catalog / 'sample.sh').write_text(
            "python3 -I \\\n  -c '\nimport sys\ndef broken(\n'\n", encoding='utf-8',
        )
        result = audit(self.root)
        self.assertEqual((result.returncode, result.stdout, result.stderr),
                         (1, '', 'egress audit: catalog/sample.sh: invalid Python source at line 4\n'))

    def test_wrapper_arguments_that_do_not_execute_a_helper_or_inline_python(self):
        (self.catalog / 'sample.sh').write_text(
            'command -v gh pr list\n'
            'sh -c \'printf "%s" "$1"\' "$helper"\n'
            'sh -s "$helper"\n'
            'python3 -m example -c "not Python source"\n'
            'python3 -- example.py -c "not Python source"\n'
            'printf "%s" "python3 -c" "not Python source"\n',
            encoding='utf-8',
        )
        self.assert_clean(self.root, 0)

    def test_runner_root_absent_present_and_unsafe(self):
        runners = self.root / 'runners'
        self.assert_clean(self.root, 0)
        runners.mkdir()
        (runners / 'sample.sh').write_text('curl https://example.invalid/\n', encoding='utf-8')
        result = audit(self.root)
        self.assertEqual((result.returncode, result.stdout, result.stderr),
                         (1, '', 'unlisted: runners/sample.sh:1 curl a439ff9acb69e1a0-1\n'))
        runners.rename(self.root / 'parked')
        runners.symlink_to(self.root / 'absent')
        self.assert_unsafe_runner()
        runners.unlink()
        runners.write_text('not a directory\n', encoding='utf-8')
        self.assert_unsafe_runner()

    def assert_unsafe_runner(self):
        result = audit(self.root)
        self.assertEqual((result.returncode, result.stdout, result.stderr),
                         (1, '', 'egress audit: missing or unsafe source root: runners\n'))

    def test_required_root_and_malformed_inputs_are_refused(self):
        self.catalog.rmdir()
        result = audit(self.root)
        self.assertEqual((result.returncode, result.stdout, result.stderr),
                         (1, '', 'egress audit: missing or unsafe source root: catalog\n'))
        self.catalog.mkdir()
        source = self.catalog / 'sample.sh'
        source.write_text("value='unterminated\n", encoding='utf-8')
        result = audit(self.root)
        self.assertEqual((result.returncode, result.stdout, result.stderr),
                         (1, '', 'egress audit: catalog/sample.sh: incomplete shell statement at line 1\n'))
        source.unlink()
        self.ledger.write_text('[', encoding='utf-8')
        result = audit(self.root)
        self.assertEqual((result.returncode, result.stdout, result.stderr),
                         (1, '', 'egress audit: cannot read the audit inputs\n'))

    def test_incomplete_read_preserves_existing_ledger_and_retry(self):
        source = self.catalog / 'sample.sh'
        script = b'curl https://example.invalid/\n'
        source.write_bytes(script)
        row = dict(path='catalog/sample.sh', call='curl', site='a439ff9acb69e1a0-1',
                   reason='owner-started: run the example operation')
        self.ledger.write_text(json.dumps([row]), encoding='utf-8')
        original = self.ledger.read_bytes()
        policy = self.policy.read_bytes()
        self.assert_clean(self.root, 1)

        unreadable = self.catalog / 'unreadable.sh'
        unreadable.write_bytes(b'\xff')
        result = audit(self.root)
        self.assertEqual((result.returncode, result.stdout, result.stderr),
                         (1, '', 'egress audit: catalog/unreadable.sh: cannot read source\n'))
        self.assertEqual(self.ledger.read_bytes(), original)
        self.assertEqual(self.policy.read_bytes(), policy)
        self.assertEqual(source.read_bytes(), script)
        self.assertEqual(unreadable.read_bytes(), b'\xff')
        unreadable.unlink()
        self.assert_clean(self.root, 1)
        self.assertEqual(self.ledger.read_bytes(), original)

        self.ledger.write_text(json.dumps([row, row]), encoding='utf-8')
        result = audit(self.root)
        self.assertEqual((result.returncode, result.stdout, result.stderr),
                         (1, '', 'egress audit: duplicate inventory row\n'))
        self.ledger.write_bytes(original)
        source.unlink()
        result = audit(self.root)
        self.assertEqual((result.returncode, result.stdout, result.stderr),
                         (1, '', 'stale: catalog/sample.sh curl a439ff9acb69e1a0-1\n'))

    def test_contract_limits_opt_ins_and_reports_breaches(self):
        (self.catalog / 'sample.sh').write_text('curl https://example.invalid/\n', encoding='utf-8')
        row = dict(path='catalog/sample.sh', call='curl', site='a439ff9acb69e1a0-1')
        for reason, expected in (
            ('opt-in: telemetry', (0, 'egress audit: 1 call sites checked\n', '')),
            ('opt-in: share_aggregates', (1, '', 'invalid reason: catalog/sample.sh curl\n')),
            ('breach: #9001', (0, 'breach: #9001 catalog/sample.sh curl\negress audit: 1 call sites checked\n', '')),
        ):
            with self.subTest(reason=reason):
                self.ledger.write_text(json.dumps([dict(row, reason=reason)]), encoding='utf-8')
                result = audit(self.root)
                self.assertEqual((result.returncode, result.stdout, result.stderr), expected)


if __name__ == '__main__':
    tests = unittest.main(exit=False)
    if not tests.result.wasSuccessful():
        sys.exit(1)
    sys.exit(subprocess.call([sys.executable, '-I', str(HERE / 'audit.py')], cwd=ROOT))
