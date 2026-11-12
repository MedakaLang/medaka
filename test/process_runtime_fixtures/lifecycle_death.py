"""Measures what survives when the compiled parent is SIGKILLed while it owns an
OwnGroup leader (reading stdin) and that leader's in-group grandchild.

usage: lifecycle_death.py <compiled parent> <scratch dir>
Prints the raw /proc states sampled after the kill, then a verdict line."""
import os, signal, subprocess, sys, time

parent_bin, scratch = sys.argv[1], sys.argv[2]
d = os.path.join(scratch, "death")
os.mkdir(d)


def state(pid):
    try:
        with open("/proc/%d/stat" % pid) as f:
            return f.read().rsplit(")", 1)[1].split()[0]
    except OSError:
        return "gone"


def pid_of(name):
    with open(os.path.join(d, name)) as f:
        return int(f.read().strip())


child = subprocess.Popen([parent_bin, d, "hold"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
for _ in range(1000):
    if os.path.exists(os.path.join(d, "d_ready")):
        break
    time.sleep(0.01)
else:
    child.kill()
    print("death probe: parent never became ready")
    sys.exit(1)

leader, grand = pid_of("d_leader"), pid_of("d_gc")
before = (state(leader), state(grand))
child.send_signal(signal.SIGKILL)
child.wait()
samples = []
for _ in range(50):
    time.sleep(0.1)
    samples.append((state(leader), state(grand)))
after = samples[-1]
first_leader_gone = next((i * 100 + 100 for i, s in enumerate(samples) if s[0] in ("gone", "Z", "X")), None)
print("before kill: leader=%s grandchild=%s" % before)
print("after 5s: leader=%s grandchild=%s" % after)
print("leader exit observed at (ms after kill): %s" % first_leader_gone)
for pid in (leader, grand):
    try:
        os.kill(pid, signal.SIGKILL)
    except OSError:
        pass
print("death measured")
