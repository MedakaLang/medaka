import argparse
import json
import unittest

import evaluate
import paired


def row(task, arm, wall, tokens=1000, **more):
    return {'task': task, 'arm': arm, 'wall_seconds': wall, 'input_tokens': 1, 'cache_write_tokens': tokens - 1,
            'cache_read_tokens': tokens * 10, 'output_tokens': tokens, 'ended': 'success', 'correct': True, **more}


class PairedTests(unittest.TestCase):
    def test_a_result_without_settings_has_what_it_ran_with(self):
        old = row('a', 'shell', 1)
        new = row('a', 'shell', 1, model='claude-haiku-5-5', tool_search='true')
        self.assertEqual(paired.settings(old), ('claude-sonnet-5-6', 'false'))
        self.assertEqual(list(paired.by_settings([new, old])),
                         [('claude-haiku-5-5', 'true'), ('claude-sonnet-5-6', 'false')])

    def test_medians_leave_out_unknown_values(self):
        rows = [row('a', 'shell', 10), row('a', 'shell', 30), row('a', 'shell', 1000),
                row('b', 'shell', 5, input_tokens=None)]
        cells = paired.medians(rows)
        self.assertEqual(cells['a', 'shell'], [30, 1000, 10000, 1000])
        self.assertEqual(cells['b', 'shell'], [5, None, 10000, 1000])

    def test_paired_differences_and_wins(self):
        rows = [row('a', 'shell', 10), row('a', 'tree', 4), row('b', 'shell', 100), row('b', 'tree', 130),
                row('c', 'shell', 1000), row('c', 'tree', 998), row('d', 'shell', 7), row('d', 'tree', 7),
                row('e', 'shell', 1)]
        cells = paired.medians(rows)
        # Differences -6, +30, -2, 0; `e` ran in one arm only.
        self.assertEqual(paired.paired(cells, 'abcde', 'shell', 'tree', 0), (-1, 2, 1, 4))
        self.assertEqual(paired.paired(cells, 'e', 'shell', 'tree', 0), (None, 0, 0, 0))
        self.assertEqual(paired.typical(cells, 'abcd', 'shell', 0), 55)

    def test_tables(self):
        rows = [row('a', 'shell', 10), row('a', 'tree', 4, correct=False, ended='no result'), row('b', 'shell', 100)]
        out = paired.lines(rows, {'m0': ['a', 'b'], 'harder': ['z']}, ['shell', 'tree'])
        self.assertIn('| a, tree | 0/1 | 1 | 4 | 1.0 | 10 | 1.0 |', out)
        # A set's figures are over the task both arms ran.
        self.assertIn('| m0 (1 tasks), shell | 1/1 | 0 | 10 | 1.0 | 10 | 1.0 |', out)
        self.assertIn('| m0, tree - shell | 1 | -6 (1:0) | +0.0 (0:0) | +0 (0:0) | +0.0 (0:0) |', out)


class SettingsTests(unittest.TestCase):
    def options(self, line):
        return {name: line[line.index(name) + 1] for name in ('--model', '--tools', '--allowed-tools')}

    def test_the_default_command_offers_no_tool_search(self):
        given = self.options(evaluate.claude('p', [], 'shell'))
        self.assertEqual(given, {'--model': 'claude-sonnet-5-6', '--tools': evaluate.BUILTIN,
                                 '--allowed-tools': evaluate.BUILTIN + ',mcp__medaka'})

    def test_tool_search_and_model(self):
        line = evaluate.claude('p', [], 'tree', 'claude-haiku-5-5', 'auto:5')
        given = self.options(line)
        self.assertEqual(given['--model'], 'claude-haiku-5-5')
        self.assertEqual(given['--tools'], evaluate.BUILTIN + ',ToolSearch')
        self.assertIn('ToolSearch', given['--allowed-tools'].split(','))
        servers = json.loads(line[line.index('--mcp-config') + 1])['mcpServers']
        self.assertEqual(servers['medaka'], {'command': '/opt/medaka-tree/medaka', 'args': ['mcp']})

    def test_tool_search_values(self):
        for value in ('true', 'false', 'auto', 'auto:0', 'auto:100'):
            self.assertEqual(evaluate.tool_search_value(value), value)
        for value in ('1', 'auto:', 'auto:101', 'True'):
            with self.assertRaises(argparse.ArgumentTypeError):
                evaluate.tool_search_value(value)


if __name__ == '__main__':
    unittest.main()
