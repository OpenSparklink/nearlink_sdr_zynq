#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
import importlib.util
from pathlib import Path
import unittest
from unittest.mock import patch
from subprocess import CompletedProcess

spec = importlib.util.spec_from_file_location(
    'gate', Path(__file__).parents[1] / 'tools/conformance_gate.py'
)
gate = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gate)


class GateTest(unittest.TestCase):
    def setUp(self):
        self.policy = dict(
            expected='XFAIL',
            issue='TEST',
            evidence='synthetic',
            failure_sha256=gate.fingerprint('CASE FAIL\n', 'old defect'),
        )
        self.manifest = dict(
            version=1, suites={'s': dict(case_args=['--case'], cases={'CASE': self.policy})}
        )

    def test_pass(self):
        self.assertEqual(
            gate.evaluate('CASE', {'expected': 'PASS'}, 0, 'CASE PASS\n', '')[0], 'PASS'
        )

    def test_known_failure(self):
        self.assertEqual(
            gate.evaluate('CASE', self.policy, 1, 'CASE FAIL\n', 'old defect')[0], 'XFAIL'
        )

    def test_changed_failure(self):
        self.assertEqual(
            gate.evaluate('CASE', self.policy, 1, 'CASE FAIL\n', 'new defect')[0], 'FAIL'
        )

    def test_unexpected_pass(self):
        self.assertEqual(gate.evaluate('CASE', self.policy, 0, 'CASE PASS\n', '')[0], 'XPASS')

    def test_crash(self):
        self.assertEqual(
            gate.evaluate('CASE', self.policy, -11, 'CASE FAIL\n', 'old defect')[0], 'ERROR'
        )

    def test_unregistered_failure(self):
        self.assertEqual(
            gate.evaluate('CASE', {'expected': 'PASS'}, 1, 'CASE FAIL\n', '')[0], 'FAIL'
        )

    def test_missing_and_duplicate_result(self):
        for stdout in ('', 'CASE SKIP\n', 'CASE PASS\nCASE PASS\n'):
            self.assertEqual(gate.evaluate('CASE', self.policy, 0, stdout, '')[0], 'ERROR')

    def test_missing_extra_and_duplicate_cases(self):
        for stdout in ('', 'CASE\nEXTRA\n', 'CASE\nCASE\n'):
            with patch.object(
                gate.subprocess, 'run', return_value=CompletedProcess([], 0, stdout, '')
            ):
                with self.assertRaises(ValueError):
                    gate.run(self.manifest, {'s': '/synthetic'})

    def test_missing_suite(self):
        with self.assertRaises(ValueError):
            gate.run(self.manifest, {})

    def test_integration(self):
        responses = [
            CompletedProcess([], 0, 'CASE\n', ''),
            CompletedProcess([], 1, 'CASE FAIL\n', 'old defect'),
        ]
        with patch.object(gate.subprocess, 'run', side_effect=responses):
            self.assertEqual(gate.run(self.manifest, {'s': '/synthetic'})[0]['status'], 'XFAIL')


if __name__ == '__main__':
    unittest.main()
