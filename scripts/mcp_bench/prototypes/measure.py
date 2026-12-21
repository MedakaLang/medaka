"""Cost of the installed Medaka supervisor beside the compiler it delegates to.

    measure.py <installation> <output.json> [repetitions]

Both arms run the M0 interactive cases through the M0 collector, alternating
order, with the same compiler and library. An installation is what `current`
points at after `agent-service/install.sh`, and must be readable by other users:
the collector drops to an unprivileged one. A repetition whose arms answer
differently, or could not read their input, is an error rather than a sample.
Payloads are not written to the output.
"""
import json
from pathlib import Path
import statistics
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from operations import cases, measure_interactive_case

BENCH = Path(__file__).resolve().parent.parent


def answers(sample):
    """What each call said, without the supervisor's own `_meta`."""
    said = []
    for response in sample['responses'][1:]:
        result = response['result']
        content = [item['text'] for item in result['content']]
        assert not any('ermission denied' in text for text in content), content
        said.append((result.get('isError', False), content))
    return said


def measure(install, repetitions):
    install = Path(install).resolve()
    arms = {'compiler': install / 'toolchain/medaka', 'supervisor': install / 'supervisor'}
    tasks = json.loads((BENCH / 'tasks.json').read_text())
    samples = []
    for index in range(repetitions):
        for case in cases(tasks, install / 'toolchain'):
            pair = {}
            for name in list(arms) if index % 2 == 0 else list(arms)[::-1]:
                arm = {'name': name, 'trace': False, 'binary': str(arms[name]), 'environment': {}}
                pair[name] = got = measure_interactive_case(case, arm, index)
                samples.append({
                    'arm': name, 'case': case['id'], 'repetition': index,
                    'outcome': got['record']['outcome'],
                    'calls': len(case['requests']) - 1,
                    'cold_init_ns': next((e['received_ns'] for e in got['exchanges'] if e['id'] == 0), None),
                    'query_ns': [e['round_trip_ns'] for e in got['exchanges'] if e['id'] != 0],
                    'cpu_ns': got['resources'][0]['cpu_ns'],
                    'peak_memory_charge_bytes': got['resources'][0]['peak_memory_charge_bytes'],
                })
            if all(got['record']['outcome'] == 'success' for got in pair.values()):
                assert answers(pair['compiler']) == answers(pair['supervisor']), case['id']
    return samples


def summary(samples):
    limits = {name: metric['limit'] for name, metric in
              json.loads((BENCH / 'budgets.json').read_text())['metrics'].items()}
    out = {}
    for arm in ('compiler', 'supervisor'):
        mine = [sample for sample in samples if sample['arm'] == arm]
        good = [sample for sample in mine if sample['outcome'] == 'success']
        values = {
            'cold_init_ns': [sample['cold_init_ns'] for sample in good],
            'first_query_ns': [sample['query_ns'][0] for sample in good],
            'later_query_ns': [t for sample in good for t in sample['query_ns'][1:]],
            'query_latency_ns': [t for sample in good for t in sample['query_ns']],
            'peak_memory_charge_bytes': [sample['peak_memory_charge_bytes'] for sample in good],
            'cpu_ns': [sample['cpu_ns'] for sample in good],
        }
        out[arm] = {'sessions': len(mine), 'failed': len(mine) - len(good)}
        for name, seen in values.items():
            out[arm][name] = {'samples': len(seen), 'median': statistics.median(seen), 'max': max(seen)}
            if name in limits:
                out[arm][name].update(limit=limits[name], within=max(seen) <= limits[name])
    return out


if __name__ == '__main__':
    found = measure(sys.argv[1], int(sys.argv[3]) if len(sys.argv) > 3 else 5)
    report = {'schema_version': 1, 'summary': summary(found), 'samples': found}
    Path(sys.argv[2]).write_text(json.dumps(report, indent=1) + '\n')
    print(json.dumps(report['summary'], indent=1))
