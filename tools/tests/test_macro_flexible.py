"""Pins for user-declared macro variables + trigger templates (reflex layer slice A)."""
import os
import sys
import unittest

sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), '..')))
os.environ.setdefault('GERALD_MACRO_DIR', '')  # default resolution; tests use tmp override

from gerald_tools import macros  # noqa: E402


def _recording():
    rec = macros.start_recording(name='flex_test')
    macros.record_step('terminal_launch', {'command': 'notepad.exe'},
                       {'ok': True, 'post_check': {'kind': 'ok'}})
    macros.record_step('type_text', {'text': 'original text'},
                       {'ok': True, 'post_check': {'kind': 'ok'}})
    return macros.stop_recording() or rec


class DeclaredVariablesTest(unittest.TestCase):
    def test_declared_variable_rewrites_literal_and_marks_redacted(self):
        rec = _recording()
        doc = macros.compile_macro(
            rec, 'flex_test',
            variables={'1.text': {'name': 'text', 'description': 'the text'}},
        )
        step = doc['steps'][1]
        self.assertEqual(step['args']['text'], '{{var:1.text}}')
        self.assertIn('1.text', step['redacted_args'])
        self.assertEqual(doc['variables']['1.text']['name'], 'text')

    def test_unknown_seq_is_macro_invalid(self):
        rec = _recording()
        with self.assertRaises(macros.MacroError):
            macros.compile_macro(
                rec, 'flex_test',
                variables={'9.text': {'name': 'text', 'description': 'x'}},
            )

    def test_unknown_arg_is_macro_invalid(self):
        rec = _recording()
        with self.assertRaises(macros.MacroError):
            macros.compile_macro(
                rec, 'flex_test',
                variables={'1.nonexistent': {'name': 'x', 'description': 'x'}},
            )

    def test_malformed_key_is_macro_invalid(self):
        rec = _recording()
        with self.assertRaises(macros.MacroError):
            macros.compile_macro(
                rec, 'flex_test',
                variables={'text': {'name': 'x', 'description': 'x'}},
            )

    def test_triggers_are_bounded_deduped_and_stored(self):
        rec = _recording()
        doc = macros.compile_macro(
            rec, 'flex_test',
            triggers=['open notepad and type {{text}}', 'open notepad and type {{text}}', '  '],
        )
        self.assertEqual(doc['triggers'], ['open notepad and type {{text}}'])

    def test_overlong_trigger_is_macro_invalid(self):
        rec = _recording()
        with self.assertRaises(macros.MacroError):
            macros.compile_macro(rec, 'flex_test', triggers=['x' * 500])

    def test_missing_var_at_replay_fails_closed(self):
        rec = _recording()
        doc = macros.compile_macro(
            rec, 'flex_test_closed',
            variables={'1.text': {'name': 'text', 'description': 'x'}},
        )
        path = macros.save_macro(doc)
        try:
            calls = []
            out = macros.replay_macro(
                'flex_test_closed',
                execute=lambda tool, args: calls.append(tool) or {'ok': True},
                approval_granted=True,
            )
            self.assertFalse(out.get('ok', True))
            self.assertEqual(calls, [])
        finally:
            os.remove(path)

    def test_seq_is_stamped_on_recorded_steps(self):
        rec = _recording()
        seqs = [s.get('seq') for s in rec.steps]
        self.assertNotIn(None, seqs)
        self.assertEqual(len(set(seqs)), len(seqs))


if __name__ == '__main__':
    unittest.main()
