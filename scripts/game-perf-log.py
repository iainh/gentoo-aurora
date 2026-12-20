#!/usr/bin/env python3
"""Log a game's GPU load and per-thread CPU time, and say which one limits it.

    game-perf-log.py [--match REGEX] [--interval S] [--duration S] [--out DIR]

Waits for a process whose name matches --match (default: RDR2.exe), then
samples once per interval until the game exits, --duration passes or Ctrl-C:

  GPU    busy time from the Aurora GPU driver's agx_stats (busy_ns), and the
         firmware's utilisation, P-state and clock when it reports them
  CPU    every thread of every matching process: share of one core, and
         whether it ran on a P or an E core (from cpuinfo_max_freq)

Writes samples.csv (one row per interval) and threads.csv (one row per busy
thread per interval) to --out, then prints a summary. A game held back by
one translated thread shows the GPU well below 100 % busy while its busiest
thread stays near a full core.
"""
import argparse
import csv
import glob
import os
import re
import signal
import statistics
import sys
import time
from pathlib import Path


def agx_stats_path():
    paths = sorted(glob.glob('/sys/class/drm/card*/device/agx_stats'))
    if not paths:
        sys.exit('no agx_stats: this needs the Aurora GPU driver')
    return paths[0]


def read_agx(path):
    values = {}
    for line in Path(path).read_text().splitlines():
        key, _, value = line.partition(' ')
        values[key] = value.strip()
    return values


def number(values, key):
    try:
        return int(values.get(key, ''))
    except ValueError:
        return None


def core_kinds():
    """'P' or 'E' per CPU: the CPUs within 10 % of the fastest are P cores."""
    kinds = {}
    freqs = {}
    for path in glob.glob('/sys/devices/system/cpu/cpu[0-9]*/cpufreq/cpuinfo_max_freq'):
        cpu = int(re.search(r'cpu(\d+)/cpufreq', path).group(1))
        freqs[cpu] = int(Path(path).read_text())
    top = max(freqs.values(), default=0)
    for cpu, freq in freqs.items():
        kinds[cpu] = 'P' if freq * 1.1 >= top else 'E'
    return kinds


def cpu_times():
    """Busy and total jiffies per CPU from /proc/stat."""
    times = {}
    for line in Path('/proc/stat').read_text().splitlines():
        m = re.match(r'cpu(\d+) (.*)', line)
        if m:
            fields = [int(v) for v in m.group(2).split()]
            idle = fields[3] + fields[4]
            times[int(m.group(1))] = (sum(fields) - idle, sum(fields))
    return times


def matching_pids(pattern):
    pids = []
    for proc in Path('/proc').iterdir():
        if not proc.name.isdigit():
            continue
        try:
            comm = (proc / 'comm').read_text().strip()
            argv0 = (proc / 'cmdline').read_bytes().split(b'\0', 1)[0].decode(errors='replace')
        except OSError:
            continue
        name = re.split(r'[\\/]', argv0)[-1]
        if pattern.search(comm) or pattern.search(name):
            pids.append(int(proc.name))
    return pids


def thread_samples(pids):
    """{tid: (name, ns on CPU, last CPU)} for every thread of pids."""
    threads = {}
    for pid in pids:
        for task in glob.glob(f'/proc/{pid}/task/*'):
            try:
                stat = Path(task, 'stat').read_text()
                ns = int(Path(task, 'schedstat').read_text().split()[0])
            except (OSError, ValueError, IndexError):
                continue
            name = stat[stat.index('(') + 1:stat.rindex(')')]
            fields = stat[stat.rindex(')') + 2:].split()
            threads[int(os.path.basename(task))] = (name, ns, int(fields[36]))
    return threads


def summarise(rows, thread_totals, kinds, elapsed):
    if not rows:
        print('No samples: the game never ran while logging.')
        return
    busy = [r['gpu_busy_pct'] for r in rows]
    game = [r['game_cpu_cores'] for r in rows]
    top = [r['top_thread_pct'] for r in rows]
    e_share = sum(r['game_e_core_ns'] for r in rows) / max(1, sum(r['game_ns'] for r in rows))
    print(f'\n{len(rows)} samples over {elapsed:.0f} s')
    print(f'GPU busy:        median {statistics.median(busy):5.1f} %   mean {statistics.mean(busy):5.1f} %')
    print(f'Game CPU:        mean {statistics.mean(game):5.2f} cores   max {max(game):5.2f}')
    print(f'Busiest thread:  median {statistics.median(top):5.1f} % of a core')
    print(f'Game CPU time on E cores: {100 * e_share:.1f} %')
    print('\nBusiest threads (mean and peak share of one core):')
    ranked = sorted(thread_totals.items(), key=lambda item: -sum(item[1]['pcts']))
    for tid, total in ranked[:10]:
        mean = sum(total['pcts']) / len(rows)
        print(f'  {total["name"]:<18} {tid:>8}  {mean:5.1f} %  peak {max(total["pcts"]):5.1f} %')
    gpu = statistics.median(busy)
    thread = statistics.median(top)
    if gpu >= 90:
        verdict = 'GPU-bound: lower resolution or GPU-heavy settings.'
    elif thread >= 85:
        verdict = ('CPU-bound on one thread: the GPU waits for it. Graphics settings will help '
                   'little; look at FEX, core placement and CPU-heavy settings.')
    else:
        verdict = 'Neither saturated: look at frame pacing, synchronisation or I/O.'
    print(f'\nVerdict: {verdict}')


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument('--match', default=r'^RDR2\.exe$',
                        help='regex for the process name (default: ^RDR2\\.exe$)')
    parser.add_argument('--interval', type=float, default=1.0)
    parser.add_argument('--duration', type=float, help='stop after this many seconds')
    parser.add_argument('--out', type=Path,
                        default=Path.home() / 'game-perf' / time.strftime('%Y%m%d-%H%M%S'))
    args = parser.parse_args()
    pattern = re.compile(args.match, re.I)
    agx = agx_stats_path()
    kinds = core_kinds()

    stop = False

    def request_stop(*_):
        nonlocal stop
        stop = True
    signal.signal(signal.SIGINT, request_stop)
    signal.signal(signal.SIGTERM, request_stop)

    pids = matching_pids(pattern)
    if not pids:
        print(f'Waiting for a process matching {args.match} ...', file=sys.stderr)
    while not pids and not stop:
        time.sleep(1)
        pids = matching_pids(pattern)
    if stop:
        return

    args.out.mkdir(parents=True, exist_ok=True)
    print(f'Logging {", ".join(map(str, pids))} to {args.out}; Ctrl-C to stop', file=sys.stderr)
    columns = ['time_s', 'gpu_busy_pct', 'gpu_util_device_pct', 'gpu_util_tiler_pct',
               'gpu_util_renderer_pct', 'gpu_pstate', 'gpu_mhz', 'game_cpu_cores',
               'p_cluster_busy_pct', 'e_cluster_busy_pct', 'top_thread', 'top_thread_pct',
               'game_ns', 'game_e_core_ns']
    samples = (args.out / 'samples.csv').open('w', newline='')
    threads_file = (args.out / 'threads.csv').open('w', newline='')
    sample_writer = csv.DictWriter(samples, columns)
    sample_writer.writeheader()
    thread_writer = csv.writer(threads_file)
    thread_writer.writerow(['time_s', 'tid', 'name', 'cpu_pct', 'cpu', 'core'])

    start = last_wall = time.monotonic()
    last_agx = read_agx(agx)
    last_cpu = cpu_times()
    last_threads = thread_samples(pids)
    rows, totals = [], {}
    while not stop and not (args.duration and time.monotonic() - start >= args.duration):
        time.sleep(args.interval)
        now = time.monotonic()
        wall_ns = (now - last_wall) * 1e9
        stats = read_agx(agx)
        cpu = cpu_times()
        pids = [p for p in pids if os.path.exists(f'/proc/{p}')] or matching_pids(pattern)
        if not pids:
            break
        current = thread_samples(pids)

        busy_ns = (number(stats, 'busy_ns') or 0) - (number(last_agx, 'busy_ns') or 0)
        cluster = {'P': [0, 0], 'E': [0, 0]}
        for n, (b, t) in cpu.items():
            pb, pt = last_cpu.get(n, (b, t))
            cluster[kinds.get(n, 'P')][0] += b - pb
            cluster[kinds.get(n, 'P')][1] += t - pt
        game_ns = e_ns = 0
        top_name, top_pct = '', 0.0
        for tid, (name, ns, on) in current.items():
            delta = ns - last_threads.get(tid, (name, ns, on))[1] if tid in last_threads else 0
            if delta <= 0:
                continue
            pct = 100 * delta / wall_ns
            game_ns += delta
            if kinds.get(on) == 'E':
                e_ns += delta
            if pct > top_pct:
                top_name, top_pct = name, pct
            entry = totals.setdefault(tid, {'name': name, 'pcts': [0.0] * len(rows)})
            entry['pcts'].append(pct)
            thread_writer.writerow([f'{now - start:.1f}', tid, name, f'{pct:.1f}', on, kinds.get(on, '?')])
        for entry in totals.values():
            if len(entry['pcts']) == len(rows):
                entry['pcts'].append(0.0)

        freq = number(stats, 'achieved_frequency_hz')
        row = {
            'time_s': round(now - start, 1),
            'gpu_busy_pct': round(min(100.0, 100 * busy_ns / wall_ns), 1),
            'gpu_util_device_pct': number(stats, 'util_device_percent'),
            'gpu_util_tiler_pct': number(stats, 'util_tiler_percent'),
            'gpu_util_renderer_pct': number(stats, 'util_renderer_percent'),
            'gpu_pstate': number(stats, 'pstate'),
            'gpu_mhz': round(freq / 1e6) if freq else None,
            'game_cpu_cores': round(game_ns / wall_ns, 2),
            'p_cluster_busy_pct': round(100 * cluster['P'][0] / max(1, cluster['P'][1]), 1),
            'e_cluster_busy_pct': round(100 * cluster['E'][0] / max(1, cluster['E'][1]), 1),
            'top_thread': top_name,
            'top_thread_pct': round(top_pct, 1),
            'game_ns': game_ns,
            'game_e_core_ns': e_ns,
        }
        sample_writer.writerow(row)
        samples.flush()
        rows.append(row)
        print(f'{row["time_s"]:7.1f}s  GPU {row["gpu_busy_pct"]:5.1f} %  game {row["game_cpu_cores"]:5.2f} cores  '
              f'top {top_name} {top_pct:5.1f} %', file=sys.stderr)
        last_wall, last_agx, last_cpu, last_threads = now, stats, cpu, current

    samples.close()
    threads_file.close()
    summarise(rows, totals, kinds, time.monotonic() - start)
    print(f'\nFiles: {args.out}')


if __name__ == '__main__':
    main()
