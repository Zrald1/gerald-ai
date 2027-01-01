"""Pins for the background job-control harness (shell_start family)."""
import os
import sys
import time
import unittest

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), '..')))

from gerald_tools import jobrunner  # noqa: E402
from gerald_tools.policy import PolicyError  # noqa: E402

PY = sys.executable or 'python'


def start_quick(text='hello job'):
    return jobrunner.shell_start(
        None, argv=[PY, '-c', f'print("{text}")'], label='test'
    )


class ShellStartTest(unittest.TestCase):
    def test_start_returns_immediately_with_job_id(self):
        begin = time.time()
        out = jobrunner.shell_start(
            None, argv=[PY, '-c', 'import time; time.sleep(5)']
        )
        elapsed = time.time() - begin
        try:
            self.assertTrue(out['ok'])
            self.assertIn('job_id', out)
            self.assertEqual(out['state'], 'running')
            self.assertLess(elapsed, 1.0, 'start must not block on the child')
        finally:
            jobrunner.shell_kill(None, out['job_id'])

    def test_concurrent_jobs_overlap(self):
        start = time.time()
        a = jobrunner.shell_start(
            None, argv=[PY, '-c', 'import time; time.sleep(1.5); print("a")']
        )
        b = jobrunner.shell_start(
            None, argv=[PY, '-c', 'import time; time.sleep(1.5); print("b")']
        )
        wa = jobrunner.shell_wait(None, a['job_id'], timeout_ms=6000)
        wb = jobrunner.shell_wait(None, b['job_id'], timeout_ms=6000)
        wall = time.time() - start
        self.assertLess(wall, 2.8, 'two 1.5s jobs must overlap (serial = 3s)')
        self.assertEqual(wa['exit_code'], 0)
        self.assertEqual(wb['exit_code'], 0)

    def test_output_tail_collects_stdout(self):
        out = start_quick('tail-marker-123')
        done = jobrunner.shell_wait(None, out['job_id'], timeout_ms=5000)
        self.assertIn('tail-marker-123', done['stdout_tail'])
        self.assertEqual(done['state'], 'exited')

    def test_stderr_tail_captured(self):
        out = jobrunner.shell_start(
            None, argv=[PY, '-c', 'import sys; sys.stderr.write("err-marker\\n")']
        )
        done = jobrunner.shell_wait(None, out['job_id'], timeout_ms=5000)
        self.assertIn('err-marker', done['stderr_tail'])

    def test_unknown_job_is_honest_not_found(self):
        with self.assertRaises(PolicyError) as ctx:
            jobrunner.shell_output(None, 'doesnotexist')
        self.assertEqual(ctx.exception.code, 'job_not_found')

    def test_jobs_listing_reports_states(self):
        out = start_quick()
        jobrunner.shell_wait(None, out['job_id'], timeout_ms=5000)
        listing = jobrunner.shell_jobs(None)
        self.assertTrue(listing['ok'])
        match = [j for j in listing['jobs'] if j['job_id'] == out['job_id']]
        self.assertTrue(match)
        self.assertEqual(match[0]['state'], 'exited')
        self.assertEqual(match[0]['label'], 'test')

    def test_kill_terminates_long_job(self):
        out = jobrunner.shell_start(
            None, argv=[PY, '-c', 'import time; time.sleep(60)']
        )
        jobrunner.shell_kill(None, out['job_id'])
        done = jobrunner.shell_wait(None, out['job_id'], timeout_ms=6000)
        self.assertIn(done['state'], ('killed', 'exited'))
        self.assertNotEqual(done['state'], 'running')

    def test_timeout_enforced(self):
        out = jobrunner.shell_start(
            None, argv=[PY, '-c', 'import time; time.sleep(60)'], timeout_s=2
        )
        deadline = time.time() + 8
        state = 'running'
        while time.time() < deadline:
            done = jobrunner.shell_wait(None, out['job_id'], timeout_ms=1000)
            state = done['state']
            if state != 'running':
                break
        self.assertEqual(state, 'timeout')

    def test_launch_failure_is_honest(self):
        out = jobrunner.shell_start(
            None, argv=['definitely-not-a-real-binary-xyz123.exe']
        )
        self.assertFalse(out['ok'])
        self.assertEqual(out['state'], 'launch_failed')

    def test_wait_returns_before_timeout_for_finished_job(self):
        out = start_quick()
        begin = time.time()
        jobrunner.shell_wait(None, out['job_id'], timeout_ms=5000)
        self.assertLess(time.time() - begin, 4.0)


if __name__ == '__main__':
    unittest.main()
