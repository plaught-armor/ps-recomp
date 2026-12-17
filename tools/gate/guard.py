"""Resource guard for one game run: python3 -I guard.py PID LOG [GPU_MAX CPU_MAX WINDOW MAX_S HOLD_S]

Every 5 s it samples the run's share of GPU engine time (drm fdinfo, all
engines of all its fds), the card's gpu_busy_percent, and the whole
machine's CPU busy share (/proc/stat). One line per sample goes to LOG.
Each line also has the run's own footprint: CPU in cores (utime+stime
over the sample), VmRSS, VmHWM (peak RSS) and its thread count.
When the run's GPU share or the machine's CPU busy share stays above its
cap for WINDOW seconds, the run gets SIGTERM, then SIGKILL 10 s later,
and the guard exits 3. It exits 0 when the run ends by itself, 4 after
MAX_S seconds of the run going. Up to HOLD_S seconds (default 0) of samples
that find the run stopped (state T: the gate holds a booted timing run with
PS_STOP_AT) neither count toward MAX_S nor toward a cap.
"""
import glob, os, signal, sys, time

STEP = 5


def gpu_ns(pid):
    total = 0
    for fd in glob.glob(f'/proc/{pid}/fdinfo/*'):
        try:
            lines = open(fd).read().splitlines()
        except OSError:
            continue
        for line in lines:
            if line.startswith('drm-engine-'):
                total += int(line.split(':', 1)[1].split()[0])
    return total


def cpu_times():
    f = open('/proc/stat').readline().split()[1:]
    v = [int(x) for x in f]
    idle = v[3] + v[4]
    return sum(v), idle


def proc_ticks(pid):
    try:
        f = open(f'/proc/{pid}/stat').read().rsplit(')', 1)[1].split()
    except OSError:
        return 0
    return int(f[11]) + int(f[12])  # utime + stime


def proc_mem(pid):
    v = {}
    try:
        for line in open(f'/proc/{pid}/status'):
            k, _, rest = line.partition(':')
            if k in ('VmRSS', 'VmHWM', 'Threads'):
                v[k] = int(rest.split()[0])
    except OSError:
        pass
    return v


def card_busy():
    vals = []
    for p in glob.glob('/sys/class/drm/card*/device/gpu_busy_percent'):
        try:
            vals.append(int(open(p).read()))
        except (OSError, ValueError):
            pass
    return max(vals) if vals else -1


def stopped(pid):
    try:
        return open(f'/proc/{pid}/stat').read().rsplit(')', 1)[1].split()[0] == 'T'
    except OSError:
        return False


def alive(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    return True


def stop(pid, log):
    log.write(f'{time.strftime("%T")} GUARD STOP pid {pid}: SIGTERM\n')
    log.flush()
    os.kill(pid, signal.SIGTERM)
    for _ in range(10):
        time.sleep(1)
        if not alive(pid):
            return
    log.write(f'{time.strftime("%T")} GUARD SIGKILL pid {pid}\n')
    os.kill(pid, signal.SIGKILL)


def main():
    assert len(sys.argv) >= 3, __doc__
    pid, path = int(sys.argv[1]), sys.argv[2]
    gpu_max = float(sys.argv[3]) if len(sys.argv) > 3 else 60.0
    cpu_max = float(sys.argv[4]) if len(sys.argv) > 4 else 85.0
    window = int(sys.argv[5]) if len(sys.argv) > 5 else 15
    max_s = int(sys.argv[6]) if len(sys.argv) > 6 else 1800
    hold_s = int(sys.argv[7]) if len(sys.argv) > 7 else 0
    need = max(window // STEP, 1)
    log = open(path, 'a')
    log.write(f'{time.strftime("%T")} guard pid {pid} gpu_max {gpu_max}% cpu_max {cpu_max}% window {window}s\n')
    g0, (t0, i0), w0 = gpu_ns(pid), cpu_times(), time.monotonic()
    p0 = proc_ticks(pid)
    tck = os.sysconf('SC_CLK_TCK')
    over = held = active = 0
    for _ in range((max_s + hold_s) // STEP):
        time.sleep(STEP)
        if not alive(pid):
            log.write(f'{time.strftime("%T")} run ended\n')
            return 0
        g1, (t1, i1), w1 = gpu_ns(pid), cpu_times(), time.monotonic()
        p1 = proc_ticks(pid)
        if held < hold_s // STEP and stopped(pid):
            # A held run: start the next sample's measures from here.
            held += 1
            g0, t0, i0, w0, p0 = g1, t1, i1, w1, p1
            continue
        active += 1
        gpu = (g1 - g0) / ((w1 - w0) * 1e7)
        cpu = 100.0 * (1 - (i1 - i0) / max(t1 - t0, 1))
        cores = (p1 - p0) / tck / max(w1 - w0, 1e-9)
        m = proc_mem(pid)
        g0, t0, i0, w0 = g1, t1, i1, w1
        p0 = p1
        hot = gpu > gpu_max or cpu > cpu_max
        over = over + 1 if hot else 0
        log.write(f'{time.strftime("%T")} run gpu {gpu:5.1f}% card {card_busy():3d}% cpu {cpu:5.1f}%  run {cores:4.2f} cores rss {m.get('VmRSS', 0) >> 10} MiB hwm {m.get('VmHWM', 0) >> 10} MiB thr {m.get('Threads', 0)}{"  OVER" if hot else ""}\n')
        log.flush()
        if over >= need:
            stop(pid, log)
            return 3
        if active >= max_s // STEP:
            break
    log.write(f'{time.strftime("%T")} guard max time {max_s}s reached\n')
    return 4


if __name__ == '__main__':
    sys.exit(main())
