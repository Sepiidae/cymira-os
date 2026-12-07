#!/usr/bin/env python3
"""Boot Cymira under QEMU and drive the console like a user would.

Usage: tests/boot.py [--keep] [CMD ...]
With no CMDs, runs the default acceptance checks. Exits non-zero on failure.
Only uses the standard library (pty-based expect).
"""
import functools, os, pty, socket, re, select, signal, subprocess, sys, time

os.environ.setdefault("CYMIRA_FWD", "8081")   # outer host -> machine, for port routing
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
# CYMIRA_QUICK=nucleus: test the nucleus alone. The session is told not to wait
# for the primary personality (cymira.wait=0), so it drops to the nucleus
# shell. For hosts without KVM (arm64 CI), where a personality would be
# emulated inside an emulated nucleus and takes far too long to boot.
NUCLEUS_ONLY = os.environ.get("CYMIRA_QUICK") == "nucleus"
if NUCLEUS_ONLY:
    os.environ["CYMIRA_CMDLINE"] = "cymira.wait=0 " + os.environ.get("CYMIRA_CMDLINE", "")
PROMPT = re.compile(os.environ.get("CYMIRA_PROMPT",
                                   r"(?m)^cymira:[^\r\n]*# " if NUCLEUS_ONLY else r"root@cymira:[^\r\n]*[#$] ").encode())
print = functools.partial(print, flush=True)
ANSI = re.compile(rb"\x1b\[[0-9;?]*[a-zA-Z]")


class Console:
    def __init__(self, log):
        self.pid, self.fd = pty.fork()
        if self.pid == 0:
            os.execv(os.path.join(ROOT, "scripts/run.sh"), ["run.sh"])
        self.buf = b""
        self.log = open(log, "wb")

    def expect(self, pattern, timeout):
        rx = re.compile(pattern) if isinstance(pattern, bytes) else pattern
        end = time.time() + timeout
        while True:
            m = rx.search(ANSI.sub(b"", self.buf))
            if m:
                clean = ANSI.sub(b"", self.buf)
                out, self.buf = clean[: m.start()], clean[m.end():]
                return out
            left = end - time.time()
            if left <= 0:
                raise TimeoutError(f"timeout waiting for {rx.pattern!r}; tail={self.buf[-400:]!r}")
            r, _, _ = select.select([self.fd], [], [], min(left, 1))
            if r:
                try:
                    data = os.read(self.fd, 65536)
                except OSError:
                    raise EOFError("console closed")
                self.log.write(data)
                self.log.flush()
                # busybox ash asks for the cursor position (DSR) before each
                # prompt and waits for the answer; reply like a terminal would.
                if b"\x1b[6n" in data:
                    os.write(self.fd, b"\x1b[1;1R")
                self.buf += data

    def run(self, cmd, timeout=60):
        # Bracket the output with markers whose echoed form differs from their
        # printed form (__S''__ vs __S__), so line wrapping and prompt redraws
        # in the echo can't be mistaken for output.
        wrapped = f"printf '%s\\n' __S''__; {cmd}; printf '%s\\n' __E''__"
        os.write(self.fd, wrapped.encode() + b"\r")
        out = self.expect(re.compile(rb"__E__\r*\n"), timeout).decode(errors="replace")
        self.expect(PROMPT, 30)
        # Our cursor-position replies can be echoed by the tty as ^[[r;cR.
        out = re.sub(r"\^\[\[\d+;\d+R", "", out).replace("\r", "")
        return out.rsplit("__S__\n", 1)[-1].strip()

    def poweroff(self, timeout=180):
        """Machine-level poweroff from the session; True if QEMU exited cleanly."""
        try:
            os.write(self.fd, b"poweroff\r")
        except OSError:
            return False
        end = time.time() + timeout
        while time.time() < end:
            r, _, _ = select.select([self.fd], [], [], 1)
            if r:
                try:
                    data = os.read(self.fd, 65536)
                except OSError:
                    data = b""
                if data:
                    self.log.write(data)
                    self.log.flush()
            pid, _ = os.waitpid(self.pid, os.WNOHANG)
            if pid:
                self.pid = None
                return True
        return False

    def close(self):
        if self.pid is None:
            return
        for sig in (signal.SIGTERM, signal.SIGKILL):
            try:
                os.kill(self.pid, sig)
            except OSError:
                return
            for _ in range(50):
                if os.waitpid(self.pid, os.WNOHANG) != (0, 0):
                    return
                time.sleep(0.1)


CHECKS = [
    # (command, regex the output must match, description)
    ("cat /etc/alpine-release", r"^\d+\.\d+", "session lands in the Alpine personality"),
    ("hostname", r"^cymira$", "unified machine identity"),
    ("cat /run/cymira/personalities/alpine/state", r"^up$", "registry visible from personality"),
    ("pwd", r"^/home/root$", "shared home"),
    ("cym ls", r"alpine\s+up\s+(vsock:3:5555|tcp:127\.0\.0\.1:6003)", "cym lists personalities"),
    ("cym exec alpine sh -c 'echo via-portd; exit 3'; echo rc=$?", r"via-portd\s+rc=3", "guest->nucleus->guest round trip through portd"),
    ("ls /run/cymira/routes | wc -l", r"^[1-9]\d*$", "routes published"),
    ("echo shared > /home/root/.cymira-test && cat /home/root/.cymira-test", r"^shared$", "home is writable"),
    ("CYMIRA_DIRECT=tcp:127.0.0.1:5555 cym exec x id -u 2>/dev/null; echo rc=$?", r"^rc=[1-9]",
     "agent refuses local (non-nucleus) peers"),
    # portd policy (#10): deny alpine->alpine, check, then restore via the nucleus.
    ("cym exec nucleus sh -c 'cp /cymira/policy /tmp/p; echo deny alpine alpine >> /cymira/policy';"
     " cym exec alpine true 2>&1; cym exec nucleus cp /tmp/p /cymira/policy; cym exec alpine echo restored",
     r"denied by policy\s+restored", "portd policy denies and allows"),
]

# Run only if the FreeBSD personality is in the store. First boot provisions
# the guest (compiles cym, reboots), so allow a generous wait.
FREEBSD_CHECKS = [
    ("cym exec freebsd uname -s", r"^FreeBSD$", "freebsd: cym exec reaches FreeBSD"),
    ("freebsd-version | tr a-z A-Z", r"^\d+\.\d+-RELEASE", "freebsd: transparent command + cross-OS pipe"),
    ("echo a2f > /home/root/.t1; cym exec freebsd cat /home/root/.t1", r"^a2f$", "freebsd: shared home (alpine->freebsd)"),
    ("cym exec freebsd sh -c 'echo f2a > /home/root/.t2'; cat /home/root/.t2", r"^f2a$", "freebsd: shared home (freebsd->alpine)"),
    ("cd /home/root && cym exec freebsd pwd", r"^/home/root$", "freebsd: cwd propagates"),
    ("cym exec freebsd hostname", r"^cymira$", "freebsd: unified machine identity"),
    ("cym exec freebsd sh -c 'apk --version'", r"^apk-tools", "freebsd: reverse route FreeBSD->Alpine via portd"),
    ("cym exec freebsd sh -c 'exit 42'; echo rc=$?", r"rc=42", "freebsd: exit status"),
    ("cym exec freebsd sh -c 'CYMIRA_DIRECT=tcp:127.0.0.1:5555 cym exec x id -u 2>/dev/null; echo rc=$?'", r"^rc=[1-9]",
     "freebsd: agent refuses local (non-nucleus) peers"),
    # First boot upgrades base and reboots; that is "provisioning", never "stopped" (#15).
    ("grep -c 'freebsd: stopped' /run/cymira/cymd.log", r"^0$", "freebsd: no spurious stop while provisioning"),
]

UBUNTU_CHECKS = [
    ("cym exec ubuntu sh -c '. /etc/os-release; echo $ID'", r"^ubuntu$", "ubuntu: container personality answers"),
    ("dpkg --version | head -1", r"Debian .dpkg. package management program", "ubuntu: transparent command (dpkg)"),
    ("cym exec ubuntu hostname", r"^cymira$", "ubuntu: unified machine identity"),
    ("echo a2u > /home/root/.t3; cym exec ubuntu cat /home/root/.t3", r"^a2u$", "ubuntu: shared home"),
    ("cym exec ubuntu sh -c 'freebsd-version'", r"^\d+\.\d+-RELEASE", "ubuntu: route container->FreeBSD via portd"),
    ("cym exec ubuntu sh -c 'exit 5'; echo rc=$?", r"rc=5", "ubuntu: exit status"),
    ("cym exec ubuntu stat -c %a /tmp", r"^1777$", "ubuntu: /tmp is 1777 (apt runs gpgv as _apt)"),
]

# Need FreeBSD and Ubuntu up.
MERGED_CHECKS = [
    ("cym ps | awk 'NR>1{print int($1/1000000)}' | sort -u | tr '\\n' ' '", r"^3 4 6 ?$", "cym ps: one table across alpine, freebsd, ubuntu"),
    ("cym exec freebsd sleep 600 </dev/null & sleep 3; g=$(cym ps | awk '$3==\"sleep\" && $4==\"600\" && int($1/1000000)==4 {print $1}'); cym kill $g; wait $!; echo rc=$?",
     r"rc=143", "cym kill: terminate a FreeBSD process from Alpine by global PID"),
]

# Unified users (#6): one user, same UID everywhere, identity enforced.
USER_CHECKS = [
    ("cym useradd alice >/dev/null 2>&1; id -u alice", r"^\d{4}$", "users: cym useradd creates a machine-wide user"),
    ("su alice -c 'id -u; cym exec freebsd id -u; cym exec ubuntu id -u' | sort -u | wc -l", r"^1$",
     "users: same UID in Alpine, FreeBSD and Ubuntu"),
    ("su alice -c 'cym exec freebsd id -un; cym exec ubuntu id -un' | tr '\\n' ' '", r"^alice alice ?$",
     "users: commands in other OSes run as the calling user"),
    ("su alice -c 'echo hi > /home/alice/f'; cym exec freebsd stat -f %Su /home/alice/f", r"^alice$",
     "users: file ownership consistent across OSes"),
    ("su alice -c 'CYMIRA_PORTD=vsock:2:5554 cym exec freebsd id -un' 2>&1", r"^nobody$",
     "users: bypassing the relay gives no identity (nobody)"),
    ("su alice -c 'cym exec nucleus true' 2>/dev/null; echo rc=$?", r"rc=126",
     "users: only root may operate the nucleus"),
]

# One network identity (#5): a server in FreeBSD is reachable at the machine.
PORT_CHECKS = [
    ("cym exec freebsd daemon -f sh -c 'while :; do echo hello-from-freebsd | nc -N -l 8081; done'; "
     "i=0; until [ -f /run/cymira/ports/8081 ] || [ $i -ge 30 ]; do sleep 1; i=$((i+1)); done; cat /run/cymira/ports/8081",
     r"^freebsd$", "ports: FreeBSD listener gets a machine port route"),
    ("nc -w 5 10.0.2.2 8081 </dev/null", r"hello-from-freebsd", "ports: Alpine reaches it at the machine address"),
    # One loopback: the agent's forwarder serves other personalities' ports on 127.0.0.1.
    ("sleep 3; nc -w 5 127.0.0.1 8081 </dev/null", r"hello-from-freebsd", "ports: Alpine reaches FreeBSD's server at localhost"),
]
PORT_CLOSE_CHECK = ("cym exec freebsd sh -c 'pkill -f hello-from-freebsd; pkill -f \"nc -N -l 8081\"'; "
                    "i=0; while [ -f /run/cymira/ports/8081 ] && [ $i -lt 30 ]; do sleep 1; i=$((i+1)); done; "
                    "ls /run/cymira/ports/8081 2>&1",
                    r"No such file", "ports: route removed when the server stops")


# Snapshots (#9): live create on Alpine; full rollback cycle on FreeBSD.
SNAPSHOT_CHECKS = [
    ("cym snapshot create alpine a1 && cym snapshot list alpine | grep -c ' a1 '; cym snapshot delete alpine a1",
     r"^1\s+alpine: snapshot 'a1' deleted", "snapshot: live create/list/delete on the running Alpine"),
    ("cym snapshot rollback alpine a1 2>&1; cym snapshot create ubuntu x 2>&1",
     r"no snapshot 'a1'[\s\S]*container", "snapshot: refuses unknown tags and containers"),
    ("cym exec freebsd rm -f /root/snap.t; cym snapshot create freebsd t1 >/dev/null;"
     " cym exec freebsd sh -c 'echo x > /root/snap.t; sync';"
     " cym snapshot rollback freebsd t1 | tail -1; cym exec freebsd sh -c 'test -e /root/snap.t; echo rc=$?';"
     " cym snapshot delete freebsd t1",
     r"freebsd: up\s+rc=1\s+freebsd: snapshot 't1' deleted", "snapshot: FreeBSD rolled back (later write undone)", 600),
]


NUCLEUS_CHECKS = [
    ("cat /etc/cymira/nucleus.conf | grep PRIMARY; cat /run/cymira/personalities/nucleus/state", r"PRIMARY=alpine\s+up",
     "nucleus: registry and nucleus personality"),
    ("cym ls", r"alpine\s+(booting|up)", "nucleus: cymd is booting the primary personality"),
    ("cym exec nucleus sh -c 'echo via-portd; exit 4'; echo rc=$?", r"via-portd\s+rc=4", "nucleus: portd -> nucleus agent round trip"),
    ("cym exec nucleus id -un", r"^root$", "nucleus: identity stamped by portd (root)"),
    ("ls /run/cymira/lib", r"cym\.c[\s\S]*users-sync\.sh", "nucleus: agent + scripts published for personalities"),
    ("ls -l /run/cymira-priv/policy | grep -c /cymira/policy", r"^1$", "nucleus: session policy in place"),
]


def host_fetch(port, timeout=10):
    try:
        with socket.create_connection(("127.0.0.1", port), timeout=timeout) as s:
            s.settimeout(timeout)
            return s.recv(256).decode(errors="replace")
    except OSError as e:
        return f"error: {e}"


def wait_up(c, name, limit=900):
    st = c.run(f"i=0; while [ \"$(cat /run/cymira/personalities/{name}/state)\" != up ] && [ $i -lt {limit} ]; do sleep 2; i=$((i+2)); done; cat /run/cymira/personalities/{name}/state", timeout=limit + 60)
    return st.strip().endswith("up")


def run_checks(c, checks):
    failed = 0
    for cmd, rx, desc, *timeout in checks:
        out = c.run(cmd, timeout=timeout[0] if timeout else float(os.environ.get("CYMIRA_CMD_TIMEOUT", 60)))
        ok = re.search(rx, out, re.M) is not None
        failed += not ok
        print(f"[{'PASS' if ok else 'FAIL'}] {desc}")
        if not ok:
            print(f"    $ {cmd}\n    {out!r}")
    return failed


# Windows is opt-in (make windows); these run only when it was built.
WINDOWS_BUILT = os.path.isfile(os.path.join(ROOT, "out/store/personalities/windows/disk.qcow2"))
WINDOWS_TIMEOUT = float(os.environ.get("CYMIRA_WINDOWS_TIMEOUT", 1200))
WINDOWS_CHECKS = [
    ("cat /run/cymira/routes/cmd", r"^windows$", "windows routes published before boot (ROUTES)"),
    ("cat /run/cymira/personalities/windows/state", r"^(ondemand|booting|up)$", "windows registered on demand"),
    # First use boots it: allow for a full Windows boot (minutes under TCG).
    ("cmd /c echo hello-windows", r"hello-windows", "first route use boots windows", WINDOWS_TIMEOUT),
    ("cat /run/cymira/personalities/windows/state", r"^up$", "windows up after first use"),
    ("cmd /c exit 3; echo rc=$?", r"rc=3", "exit status from windows"),
    ("cmd /c hostname", r"(?i)^cymira\s*$", "windows hostname unified"),
    ("printf 'abc\\n' | cmd /c findstr b", r"abc", "stdin into windows"),
]


def main():
    # An outer `timeout` sends SIGTERM: exit through `finally` so QEMU is
    # killed too, instead of being left running (holding the forwarded port).
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(124))
    args = [a for a in sys.argv[1:] if a != "--keep"]
    log = os.path.join(ROOT, "out", "boot-test.log")
    c = Console(log)
    failed = 0
    try:
        t0 = time.time()
        c.expect(PROMPT, timeout=float(os.environ.get("CYMIRA_BOOT_TIMEOUT", 600)))
        print(f"booted to personality shell in {time.time() - t0:.1f}s")
        if args:
            for cmd in args:
                print(f"$ {cmd}\n{c.run(cmd, timeout=300)}")
        else:
            if not WINDOWS_BUILT:
                print("[SKIP] windows personality not built (make windows)")
            if NUCLEUS_ONLY:
                failed += run_checks(c, NUCLEUS_CHECKS)
                raise StopIteration
            if os.environ.get("CYMIRA_QUICK") == "1":
                # No KVM (e.g. arm64 CI runners): every command is double-
                # emulated, so check the core path only (plus poweroff).
                failed += run_checks(c, CHECKS[:4])
                raise StopIteration
            failed += run_checks(c, CHECKS + (WINDOWS_CHECKS if WINDOWS_BUILT else []))
            up = set()
            if c.run("cat /run/cymira/personalities/freebsd/type 2>/dev/null") == "bsd-vm":
                t1 = time.time()
                st = c.run("i=0; while [ \"$(cat /run/cymira/personalities/freebsd/state)\" != up ] && [ $i -lt 900 ]; do sleep 2; i=$((i+2)); done; cat /run/cymira/personalities/freebsd/state", timeout=960)
                if st.strip().endswith("up"):
                    print(f"freebsd up after {time.time() - t1:.0f}s more")
                    up.add("freebsd")
                    failed += run_checks(c, FREEBSD_CHECKS)
                else:
                    print(f"[FAIL] freebsd never came up: {st!r}")
                    failed += 1
            else:
                print("[SKIP] freebsd personality not built")
            if c.run("cat /run/cymira/personalities/ubuntu/type 2>/dev/null") == "container":
                if wait_up(c, "ubuntu"):
                    up.add("ubuntu")
                    failed += run_checks(c, UBUNTU_CHECKS)
                else:
                    print("[FAIL] ubuntu never came up")
                    failed += 1
            else:
                print("[SKIP] ubuntu personality not built")
            if up == {"freebsd", "ubuntu"}:
                failed += run_checks(c, MERGED_CHECKS)
                failed += run_checks(c, USER_CHECKS)
                failed += run_checks(c, PORT_CHECKS)
                got = host_fetch(8081)
                ok = "hello-from-freebsd" in got
                failed += not ok
                print(f"[{'PASS' if ok else 'FAIL'}] ports: the outside world reaches FreeBSD at machine:8081")
                if not ok:
                    print(f"    {got!r}")
                failed += run_checks(c, [PORT_CLOSE_CHECK])
                failed += run_checks(c, SNAPSHOT_CHECKS)
    except StopIteration:
        pass
    except (TimeoutError, EOFError) as e:
        print(f"[FAIL] {e}")
        failed += 1
    finally:
        if "--keep" not in sys.argv:
            if not args and not failed:
                t2 = time.time()
                ok = c.poweroff(timeout=600 if NUCLEUS_ONLY else 180)
                failed += not ok
                print(f"[{'PASS' if ok else 'FAIL'}] machine poweroff from the session ({time.time() - t2:.0f}s)")
            elif args:
                c.poweroff(timeout=120)
            c.close()
    print(f"console log: {log}")
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
