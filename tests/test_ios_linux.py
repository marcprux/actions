# Copyright © The Daybrite Project
# SPDX-License-Identifier: MPL-2.0
"""iOS on Linux: what `ios-linux` adds to the plan, and what it must never reach."""
import fnmatch
import importlib.util
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
import unittest

import yaml

ROOT = Path(__file__).resolve().parents[1]
DAYAPP = yaml.safe_load((ROOT / '.github/workflows/dayapp.yml').read_text())


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, ROOT / path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


plan_lib = load('plan', '.github/actions/plan-lib/plan.py')
summary = load('summary', '.github/actions/dayscript-report-summary/summary.py')


class IosLinuxTests(unittest.TestCase):
    def plan(self, mode, ref_type='branch', **inputs):
        """The preflight job's own plan step, run as the runner runs it."""
        step = next(s for s in DAYAPP['jobs']['preflight']['steps'] if s.get('id') == 'plan')
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory, 'output')
            env = {**os.environ, **{key: '' for key in step['env']}, 'TARGETS_IN': 'ios-uikit, linux-gtk',
                   'IOS_LINUX_IN': mode, 'PROJECT_PATH': directory, 'GITHUB_OUTPUT': str(output),
                   'GITHUB_REF_TYPE': ref_type, 'GITHUB_REF_NAME': 'v1.2.3' if ref_type == 'tag' else 'main',
                   'GITHUB_EVENT_NAME': 'push', 'GITHUB_WORKSPACE': directory,
                   'HAS_IOS_MATERIAL': 'true', **inputs}
            result = subprocess.run(['bash', '-c', step['run']], env=env, cwd=directory,
                                    capture_output=True, text=True)
            if result.returncode:
                return result.stdout + result.stderr
            outputs = dict(line.split('=', 1) for line in output.read_text().splitlines() if '=' in line)
        return {key: json.loads(outputs[key])['include'] for key in ('matrix', 'pack_matrix', 'sign_matrix')}

    def ios(self, plan):
        return [row for row in plan['matrix'] if row['target'] == 'ios-uikit']

    def test_linux_is_left_out_unless_asked_for(self):
        self.assertEqual({row['os'] for row in self.ios(self.plan(''))}, {'xcode-27'})

    def test_also_adds_a_linux_job_for_each_device_that_does_not_hold_the_run_back(self):
        plan = self.plan('also')
        rows = [(r['os'], r['device_slug'], r['optional'], r['shots_artifact']) for r in self.ios(plan)]
        self.assertEqual(rows, [
            ('xcode-27', 'iphone', False, 'screenshots-ios-uikit'),
            ('ubuntu-26.04', 'iphone', True, 'linux-screenshots-ios-uikit'),
            ('xcode-27', 'ipad', False, 'screenshots-ios-uikit-ipad'),
            ('ubuntu-26.04', 'ipad', True, 'linux-screenshots-ios-uikit-ipad'),
        ])
        labels = [row['label'] for row in plan['matrix']]
        self.assertEqual(len(labels), len(set(labels)), 'two jobs may not share a name')

    def test_only_replaces_the_macos_jobs_and_decides_the_run(self):
        plan = self.plan('only')
        self.assertEqual([(r['os'], r['optional']) for r in self.ios(plan)], [('ubuntu-26.04', False)] * 2)
        self.assertEqual([r['target'] for r in plan['pack_matrix']], ['linux-gtk'])

    def test_a_tag_is_always_built_and_signed_from_the_mac(self):
        plan = self.plan('only', ref_type='tag')
        self.assertEqual([r['os'] for r in self.ios(plan) if r['primary']], ['xcode-27'])
        self.assertIn('ios-uikit', [r['target'] for r in plan['pack_matrix']])
        self.assertEqual(plan['sign_matrix'], [{'target': 'ios-uikit', 'os': 'xcode-27'}])

    def test_what_a_caller_wrote_for_a_mac_stays_there(self):
        plan = self.plan('also', IOS_DEVICES_IN='device=iPhone\ndevice=iPhone, os=iOS 16, optional=true',
                         TARGET_PACKAGES_IN='ios-uikit: jq', TARGET_SETUP_IN='ios-uikit: xcrun simctl list')
        mac = [r for r in self.ios(plan) if r['os'] == 'xcode-27']
        linux = [r for r in self.ios(plan) if r['os'] != 'xcode-27']
        self.assertEqual([r['device_os'] for r in mac], ['', 'iOS 16'])
        self.assertEqual([r['device_os'] for r in linux], [''])
        self.assertTrue(all(r['packages'] and r['setup'] for r in mac))
        self.assertFalse(any(r['packages'] or r['setup'] for r in linux))

    def test_a_flavor_gets_linux_jobs_with_names_of_their_own(self):
        with tempfile.TemporaryDirectory() as directory:
            Path(directory, 'Day-custom.toml').write_text('[app]\n')
            plan = self.plan('also', FLAVORS_IN='custom', PROJECT_PATH=directory)
        names = [r['shots_artifact'] for r in plan['matrix']]
        self.assertIn('flavor-custom-linux-screenshots-ios-uikit', names)
        self.assertEqual(len(names), len(set(names)))

    def test_an_unknown_mode_is_refused(self):
        self.assertIn('::error::ios-linux:', self.plan('yes'))

    def test_no_job_that_ships_or_publishes_downloads_a_linux_capture(self):
        patterns = [step['with']['pattern'] for job in DAYAPP['jobs'].values() for step in job.get('steps', [])
                    if 'download-artifact' in step.get('uses', '') and 'pattern' in step.get('with', {})]
        self.assertTrue(patterns)
        for pattern in patterns:
            # Each expression as nothing, and as each of the names it can choose between.
            choices = [re.sub(r'\$\{\{.*?\}\}', '', pattern), *re.findall(r"'([^'{]*screenshots[^'{]*)'", pattern)]
            for choice in choices:
                with self.subTest(pattern=pattern):
                    self.assertFalse(fnmatch.fnmatch('linux-screenshots-ios-uikit-ipad', choice))

    def test_a_library_cross_checks_ios_on_linux_only_with_only(self):
        packages = {'ios-uikit': 'a-homebrew-package'}
        for mode, runner in (('', 'macos-15'), ('also', 'macos-15'), ('only', 'ubuntu-26.04')):
            row, = plan_lib.cross_rows(['ios-uikit'], ['uikit'], packages, mode)
            self.assertEqual((row['os'], bool(row['packages'])), (runner, runner == 'macos-15'))

    def test_the_report_tells_the_two_hosts_apart(self):
        mac = {'target': 'ios-uikit', 'device_slug': 'ipad', 'os': 'xcode-27', 'label': 'ios-uikit · iPad'}
        linux = {**mac, 'os': 'ubuntu-26.04', 'label': 'ios-uikit · iPad · Linux'}
        report = {'schema_version': 1, 'run_id': 'one', 'script': 'dayscript/demo.yaml', 'target': 'ios-uikit',
                  'device_slug': 'ipad', 'status': 'passed', 'steps': {'passed': 1}, 'memory': {},
                  'hardware': {'ci_profile': linux}}
        with tempfile.TemporaryDirectory() as directory:
            Path(directory, 'report.json').write_text(json.dumps(report))
            text = summary.render(directory, expected={'include': [mac, linux]})
        self.assertIn('| ios-uikit / ipad (Linux) |', text)
        self.assertIn('| ios-uikit · iPad |', text)
        self.assertNotIn('| ios-uikit · iPad · Linux |', text)


if __name__ == '__main__':
    unittest.main()
