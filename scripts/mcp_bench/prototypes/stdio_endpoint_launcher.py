#!/usr/bin/env python3
"""Answers: which stdio endpoint kinds a client can hand a server, whether stdio_endpoint_probe's repoint keeps stray output off the protocol descriptor, and whether set-and-restore of O_NONBLOCK leaves the launcher's own descriptors unchanged."""
import fcntl, os, pty, select, socket, subprocess, sys, tempfile, tty

HERE = os.path.dirname(os.path.abspath(__file__))
PROTO = b"PROTO-OUT\n"
STRAYS = [b"STRAY-PREBUFFERED", b"STRAY-PRINTF", b"STRAY-PUTS", b"STRAY-FWRITE", b"STRAY-RAW-WRITE",
          b"STRAY-ABORT-STASH-REPLAY", b"STRAY-CHILD-STDOUT", b"STRAY-SYSTEM-STDOUT"]


def flags(fd):
    return fcntl.fcntl(fd, fcntl.F_GETFL)


def drain(fd, idle=0.4):
    out = b""
    while True:
        r, _, _ = select.select([fd], [], [], idle)
        if not r:
            return out
        try:
            chunk = os.read(fd, 65536)
        except OSError:
            return out
        if not chunk:
            return out
        out += chunk


def mk_pipe(nonblock_child=False, retain=False, merge_stderr=False):
    ir, iw = os.pipe()
    orr, ow = os.pipe()
    if nonblock_child:
        os.set_blocking(ir, False)
        os.set_blocking(ow, False)
    return dict(stdin=ir, stdout=ow, stderr=ow if merge_stderr else None, send=iw, recv=orr,
                close_after=[] if retain else [ir, ow], watch={"client_in_w": iw, "client_out_r": orr},
                retained={"child_in_r": ir, "child_out_w": ow} if retain else {}, cleanup=[iw, orr, ir, ow])


def mk_socks(shared=False, retain=False):
    a, a_child = socket.socketpair()
    if shared:
        b = b_child = None
        send = recv = a
        stdin = stdout = a_child.fileno()
        keep = [a, a_child]
        watch = {"client_sock": a.fileno()}
        close_after = [] if retain else [a_child]
        retained = {"child_sock": a_child.fileno()} if retain else {}
    else:
        b, b_child = socket.socketpair()
        send, recv = a, b
        stdin, stdout = a_child.fileno(), b_child.fileno()
        keep = [a, a_child, b, b_child]
        watch = {"client_in_sock": a.fileno(), "client_out_sock": b.fileno()}
        close_after = [] if retain else [a_child, b_child]
        retained = {"child_in_sock": a_child.fileno(), "child_out_sock": b_child.fileno()} if retain else {}
    return dict(stdin=stdin, stdout=stdout, stderr=None, send=send.fileno(), recv=recv.fileno(), close_after=close_after,
                watch=watch, retained=retained, cleanup=keep, sock_keep=keep)


def mk_pty():
    master, slave = pty.openpty()
    tty.setraw(slave)
    return dict(stdin=slave, stdout=slave, stderr=None, send=master, recv=master, close_after=[slave],
                watch={"pty_master": master}, retained={}, cleanup=[master, slave])


CASES = {
    "pipe-blocking": lambda: mk_pipe(),
    "pipe-child-nonblock": lambda: mk_pipe(nonblock_child=True),
    "pipe-shared-ofd-retained": lambda: mk_pipe(retain=True),
    "pipe-stderr-merged": lambda: mk_pipe(merge_stderr=True),
    "socketpair-separate": lambda: mk_socks(),
    "socketpair-shared-0-and-1": lambda: mk_socks(shared=True),
    "socketpair-shared-retained": lambda: mk_socks(shared=True, retain=True),
    "pty-shared-0-and-1": lambda: mk_pty(),
}


def run(case, mode, probe):
    ep = CASES[case]()
    cp, cc = socket.socketpair()
    stderr_arg = ep["stderr"] if ep["stderr"] is not None else subprocess.PIPE
    base = {k: flags(v) for k, v in {**ep["watch"], **ep["retained"]}.items()}
    os.write(ep["send"], b"REQ\n")
    p = subprocess.Popen([probe, mode, str(cc.fileno())], stdin=ep["stdin"], stdout=ep["stdout"], stderr=stderr_arg,
                         pass_fds=[cc.fileno()])
    cc.close()
    for fd in ep["close_after"]:
        try:
            fd.close() if hasattr(fd, "close") else os.close(fd)
        except OSError:
            pass
    samples, lines = {}, []
    cf = cp.makefile("rb")
    for raw in cf:
        line = raw.decode().rstrip("\n")
        lines.append(line)
        if line.startswith("SYNC "):
            samples[line[5:]] = {k: flags(v) for k, v in {**ep["watch"], **ep["retained"]}.items() if _open(v, ep, k)}
            cp.send(b"g")
    p.wait()
    proto = drain(ep["recv"])
    err = p.stderr.read() if p.stderr else b""
    after = {k: flags(v) for k, v in {**ep["watch"], **ep["retained"]}.items() if _open(v, ep, k)}
    return dict(case=case, mode=mode, rc=p.returncode, proto=proto, err=err, lines=lines, base=base, samples=samples,
                after=after, ep=ep)


def _open(fd, ep, key):
    try:
        flags(fd)
        return True
    except OSError:
        return False


def fmt_flags(d):
    return {k: ("NONBLOCK" if v & os.O_NONBLOCK else "blocking") for k, v in d.items()}


def main():
    probe_c = os.path.join(HERE, "stdio_endpoint_probe.c")
    tmp = tempfile.mkdtemp(prefix="endpoint-probe-")
    probe = os.path.join(tmp, "probe")
    subprocess.check_call(["clang", "-O0", "-Wall", "-o", probe, probe_c])
    failures = 0

    def check(label, ok, detail=""):
        nonlocal failures
        print(("  ok   " if ok else "  FAIL ") + label + (("  " + detail) if detail else ""))
        failures += 0 if ok else 1

    print("== census (server-side view of fds 0/1/2) ==")
    for case in CASES:
        r = run(case, "census", probe)
        print(case)
        for ln in r["lines"]:
            print("   ", ln)

    print("== repoint: strays vs protocol descriptor ==")
    for case in CASES:
        for mode in ("repoint", "repoint-flush", "repoint-unbuf", "repoint-abort"):
            r = run(case, mode, probe)
            merged = case == "pipe-stderr-merged"
            print(f"{case} / {mode}: rc={r['rc']} proto={r['proto']!r}")
            # A tty stdout is line-buffered, so the pre-repoint line has already reached the protocol descriptor.
            pre_leaks = mode in ("repoint-flush", "repoint-unbuf") or case.startswith("pty")
            expect = (b"STRAY-PREBUFFERED\n" if pre_leaks else b"") + PROTO
            if merged:
                check("merged stderr: strays reach the protocol pipe (hazard)", b"STRAY-RAW-WRITE" in r["proto"])
                continue
            check("protocol bytes", r["proto"] == expect, f"want {expect!r}")
            seen = [s for s in STRAYS if s in r["err"]]
            want = [s for s in STRAYS if not (pre_leaks and s == b"STRAY-PREBUFFERED")]
            if mode == "repoint-abort":
                want = [s for s in want if s not in (b"STRAY-PRINTF", b"STRAY-PUTS", b"STRAY-FWRITE")]
                want = [s for s in want if s != b"STRAY-PREBUFFERED"]
            check("strays on stderr", all(s in r["err"] for s in want), f"missing {[s for s in want if s not in r['err']]}")
            check("abort report on stderr", b"runtime error [E-TEST]" in r["err"])
            if mode == "repoint":
                check("buffered-at-exit lands on stderr", b"STRAY-AT-EXIT" in r["err"])
            check("fd0 reads EOF after repoint", any(l.startswith("fd0_after_repoint read=0") for l in r["lines"]))
            check("pins are CLOEXEC", any("cloexec=1,1" in l for l in r["lines"]))

    print("== O_NONBLOCK set-and-restore on the dup'd pins ==")
    for case in CASES:
        r = run(case, "repoint-nb", probe)
        print(f"{case}: rc={r['rc']} proto={r['proto']!r}")
        print("    launcher-held flags before :", fmt_flags(r["base"]))
        print("    launcher-held at acquired  :", fmt_flags(r["samples"].get("acquired", {})))
        print("    launcher-held at released  :", fmt_flags(r["samples"].get("released", {})))
        print("    launcher-held after exit   :", fmt_flags(r["after"]))
        if case != "pipe-stderr-merged":
            check("protocol bytes", r["proto"] == (b"STRAY-PREBUFFERED\n" if case.startswith("pty") else b"") + PROTO)
        check("second read EAGAIN via pin", any("second_read" in l and "eagain=1" in l for l in r["lines"]))
        acq = r["samples"].get("acquired", {})
        leaked = sorted(k for k in acq if acq[k] != r["base"][k])
        rel = r["samples"].get("released", {})
        unrestored = sorted(k for k in rel if rel[k] != r["base"][k])
        print(f"    LEAK while acquired: {leaked or 'none'}; NOT RESTORED after release: {unrestored or 'none'}")

    print("failures:", failures)
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
