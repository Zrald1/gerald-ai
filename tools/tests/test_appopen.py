"""Pins for app_open — the visible fire-and-forget launcher."""
import os
import sys
import unittest
from unittest import mock

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), '..')))

from gerald_tools.appopen import app_open  # noqa: E402
from gerald_tools.policy import PolicyError  # noqa: E402


class AppOpenValidationTest(unittest.TestCase):
    def test_empty_target_is_invalid(self):
        with self.assertRaises(PolicyError) as ctx:
            app_open(None, '   ')
        self.assertEqual(ctx.exception.code, 'invalid_target')

    def test_overlong_target_is_invalid(self):
        with self.assertRaises(PolicyError):
            app_open(None, 'x' * 600)

    def test_overlong_arguments_are_invalid(self):
        with self.assertRaises(PolicyError):
            app_open(None, 'notepad.exe', arguments='x' * 600)

    def test_envelope_is_honest_fire_and_forget(self):
        if os.name != 'nt':
            self.skipTest('windows-only tool')
        with mock.patch('os.startfile') as startfile:
            out = app_open(None, 'notepad.exe')
        self.assertTrue(out['ok'])
        self.assertTrue(out['launched'])
        self.assertIn('verify', out)
        self.assertIn('win_list', out['verify'])

    def test_startfile_called_visible_with_sw_shownormal(self):
        if os.name != 'nt':
            self.skipTest('windows-only tool')
        with mock.patch('os.startfile') as startfile:
            app_open(None, 'C:/some/folder', arguments='', workdir='C:/')
        args, _ = startfile.call_args
        self.assertEqual(args[0], 'C:/some/folder')
        self.assertEqual(args[1], 'open')
        self.assertEqual(args[4], 1)  # SW_SHOWNORMAL — never hidden

    def test_os_error_surfaces_as_launch_failed(self):
        if os.name != 'nt':
            self.skipTest('windows-only tool')
        with mock.patch('os.startfile', side_effect=OSError('no association')):
            with self.assertRaises(PolicyError) as ctx:
                app_open(None, 'nonexistent.xyz123')
            self.assertEqual(ctx.exception.code, 'launch_failed')

    def test_nonexistent_workdir_falls_back_to_none(self):
        if os.name != 'nt':
            self.skipTest('windows-only tool')
        with mock.patch('os.startfile') as startfile:
            out = app_open(None, 'notepad.exe', workdir='Z:/definitely/not/here')
        self.assertTrue(out['ok'])
        self.assertEqual(startfile.call_args[0][3], '')


if __name__ == '__main__':
    unittest.main()
