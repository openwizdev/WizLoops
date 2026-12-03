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
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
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


if __name__ == '__main__':
    unittest.main()
