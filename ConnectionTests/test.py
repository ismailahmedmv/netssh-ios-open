#!/usr/bin/env python3
"""Tests connecting, Port Forwarding, SFTP, keys, Keep Alive and Charset against a real OpenSSH server, on a Mac or Linux (about a minute).

    python3 ConnectionTests/test.py [path of a built Probe]

It starts its own sshd on 127.0.0.1 with throwaway keys and touches no other server. Needs Swift 6.4 or newer,
sshd and curl.
"""
import hashlib, os, shutil, signal, socket, subprocess, sys, tempfile, threading, time

HERE = os.path.dirname(os.path.abspath(__file__))
BIG = os.urandom(1 << 20) * 24
work = tempfile.mkdtemp(prefix="netssh-test-")
failures = []


def check(name, ok, detail=""):
    print(("PASS  " if ok else "FAIL  ") + name + (f"  ({detail})" if detail and not ok else ""), flush=True)
    if not ok: failures.append(name)


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0)); return s.getsockname()[1]


def wait_open(port, seconds=5):
    end = time.time() + seconds
    while time.time() < end:
        try: socket.create_connection(("127.0.0.1", port), 1).close(); return True
        except OSError: time.sleep(0.05)
    return False


def is_open(port, host="127.0.0.1"):
    try: socket.create_connection((host, port), 1).close(); return True
    except OSError: return False


class Sshd:
    """One SSH server on a free port."""
    def __init__(self, extra=""):
        self.port = free_port()
        key = os.path.join(work, f"host{self.port}")
        subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", key], check=True)
        conf = key + ".conf"
        open(conf, "w").write(f"Port {self.port}\nListenAddress 127.0.0.1\nHostKey {key}\nPidFile none\nStrictModes no\nUsePAM no\n"
                              f"AuthorizedKeysFile {work}/authorized_keys\nPermitRootLogin yes\nLogLevel DEBUG1\n{extra}")
        self.log_path = key + ".log"
        self.proc = subprocess.Popen([shutil.which("sshd") or "/usr/sbin/sshd", "-D", "-e", "-f", conf], stderr=open(self.log_path, "w"), stdin=subprocess.DEVNULL)
        assert wait_open(self.port), "sshd did not start: " + self.log()

    def log(self): return open(self.log_path).read()

    def children(self):
        """The processes that serve open connections (sshd starts a few for each)."""
        out, todo = [], [self.proc.pid]
        rows = [tuple(map(int, l.split())) for l in subprocess.run(["ps", "-axo", "pid=,ppid="], capture_output=True, text=True).stdout.splitlines()]
        while todo:
            parent = todo.pop(); new = [p for p, pp in rows if pp == parent]; out += new; todo += new
        return out

    def stop(self): self.proc.terminate()


class Probe:
    """The app's connection code, connected to a server."""
    def __init__(self, server, jump=None, keep_alive=0):
        self.p = subprocess.Popen([PROBE, "connect", str(server.port), f"{work}/key", str(jump.port if jump else 0), str(keep_alive)],
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, bufsize=1)
        self.lines, self.more = [], threading.Condition()
        threading.Thread(target=self._read, daemon=True).start()
        first = self.line(20)
        assert first == "connected", f"could not connect: {first}\n{server.log()}"

    def _read(self):
        for l in self.p.stdout:
            with self.more: self.lines.append(l.rstrip("\n")); self.more.notify()

    def line(self, seconds=15):
        with self.more:
            return self.lines.pop(0) if self.more.wait_for(lambda: self.lines, seconds) else None

    def do(self, command, seconds=15):
        self.p.stdin.write(command + "\n"); return self.line(seconds)

    def alive(self): return self.p.poll() is None

    def quit(self):
        try: self.p.stdin.write("quit\n"); self.p.wait(5)
        except Exception: self.p.kill()


def service(handler):
    """A TCP server on a free port that runs handler(connection) for each connection."""
    s = socket.create_server(("127.0.0.1", 0), backlog=64)
    def loop():
        while True:
            c, _ = s.accept()
            def run(c=c):
                try: handler(c)
                except OSError: pass
                finally: c.close()
            threading.Thread(target=run, daemon=True).start()
    threading.Thread(target=loop, daemon=True).start()
    return s.getsockname()[1]


def read_all(c):
    out = bytearray()
    while chunk := c.recv(1 << 16): out += chunk
    return bytes(out)


def digest_after_eof(c):
    """Reads until the other side says it is done, then answers. Works only if half-closed connections survive."""
    c.sendall(hashlib.sha256(read_all(c)).digest())


def send_big(c): c.sendall(BIG); c.shutdown(socket.SHUT_WR); c.recv(1)
def hello_first(c): c.sendall(b"220 hello\r\n"); c.sendall(b"echo " + c.recv(100))


def echo(c):
    while d := c.recv(1 << 16): c.sendall(d)


def exchange_checks(name, connect):
    """What has to hold for every kind of tunnel. connect(service_port) returns a connected socket."""
    with connect(HELLO) as c:
        got = c.recv(100); c.sendall(b"x"); check(f"{name}: a service that speaks first", got == b"220 hello\r\n" and c.recv(100) == b"echo x", got)
    with connect(DIGEST) as c:
        c.sendall(BIG); c.shutdown(socket.SHUT_WR); check(f"{name}: 24 MB up, then an answer after end of data", read_all(c) == hashlib.sha256(BIG).digest())
    with connect(SEND) as c:
        c.settimeout(20); time.sleep(0.5)   # a slow reader must not lose anything
        got = read_all(c); check(f"{name}: 24 MB down to a slow reader", got == BIG, len(got))
    results = []
    def one(i):
        with connect(ECHO) as c:
            data = os.urandom(200_000); threading.Thread(target=lambda: (c.sendall(data), c.shutdown(socket.SHUT_WR)), daemon=True).start()
            results.append(read_all(c) == data)
    threads = [threading.Thread(target=one, args=(i,)) for i in range(30)]
    [t.start() for t in threads]; [t.join(30) for t in threads]
    check(f"{name}: 30 connections at once", results == [True] * 30, results.count(True))


def tcp(port): return socket.create_connection(("127.0.0.1", port), 10)


def hello(c):
    """The length of what an SSH program says first: its version text and its list of algorithms."""
    c.sendall(b"SSH-2.0-x\r\n"); f = c.makefile("rb")
    version = f.readline().rstrip(); size = int.from_bytes(f.read(4), "big"); packet = f.read(size)
    return len(version) + size - packet[0] - 1


def test_handshake_sizes():
    """The library collects both hellos in a buffer of 1024 bytes. It crashed when they left fewer than 4 bytes free,
    see Packages/swift-nio-ssh/NETSSH.md. This makes a server's hello end exactly there."""
    with socket.create_server(("127.0.0.1", 0)) as s:
        p = subprocess.Popen([PROBE, "connect", str(s.getsockname()[1]), f"{work}/key", "0", "0"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        c, _ = s.accept(); client = hello(c); c.close(); p.wait(10)
    lists = "Ciphers aes256-gcm@openssh.com\nKexAlgorithms curve25519-sha256\nMACs hmac-sha2-256"
    plain = Sshd(lists + "\n")
    with tcp(plain.port) as c: room = 1024 - 4 * 4 - client - hello(c)   # 4 bytes of length in front of each of the 4 parts
    plain.stop()
    for mac in subprocess.run(["ssh", "-Q", "mac"], capture_output=True, text=True).stdout.split():
        cost = 2 * (len(mac) + 1)   # listed once for each direction
        if mac != "hmac-sha2-256" and cost < room - 10: lists += "," + mac; room -= cost
    for free in range(4):
        exact = Sshd(f"{lists}\nVersionAddendum {'x' * (room - free - 1)}\n")   # and a space in front of it
        with tcp(exact.port) as c: length = 4 * 4 + client + hello(c)
        try: p = Probe(exact); ok = p.do("exec echo hi") == "ok hi"; p.quit()
        except AssertionError: ok = False
        check(f"Connects when {free} bytes are free", ok and length == 1024 - free, f"connected: {ok}, length {length}"); exact.stop()


def test_local(server, jump=None):
    name = "Local through a jump host" if jump else "Local"
    p = Probe(server, jump)
    ports = {}
    for s in (HELLO, DIGEST, SEND, ECHO):
        ports[s] = free_port(); r = p.do(f"start Local - {ports[s]} 127.0.0.1 {s}")
        assert r and r.startswith("ok"), r
    exchange_checks(name, lambda s: tcp(ports[s]))
    if jump: p.quit(); return
    gone = free_port(); nowhere = free_port(); p.do(f"start Local 127.0.0.1 {gone} 127.0.0.1 {nowhere}")
    with tcp(gone) as c:
        c.settimeout(5)
        try: got = c.recv(10)
        except ConnectionResetError: got = b""
        check("Local: closes when the destination can't be reached", got == b"")
    check("Local: an empty address stays on this device", not is_open(ports[ECHO], socket.gethostbyname(socket.gethostname())) or socket.gethostbyname(socket.gethostname()).startswith("127."))
    r = p.do(f"start Local 127.0.0.1 {ports[ECHO]} 127.0.0.1 {ECHO}"); check("Local: says that a port is in use", "already in use" in r, r)
    r = p.do(f"start Local 203.0.113.9 {free_port()} 127.0.0.1 {ECHO}"); check("Local: says that an address isn't local", "isn't an address" in r, r)
    r = p.do("start Local - 0 127.0.0.1 80"); check("Local: rejects port 0", "between 1 and 65535" in r, r)
    # Open the port again, as after the app was suspended. A connection made before keeps working.
    with tcp(ports[ECHO]) as before:
        before.sendall(b"a"); assert before.recv(1) == b"a"
        r = p.do("reopen 3")
        before.sendall(b"b"); same = before.recv(1) == b"b"
        with tcp(ports[ECHO]) as after: after.sendall(b"c"); check("Local: opens its port again on return", r == "ok" and same and after.recv(1) == b"c", r)
    p.do("stop 3"); check("Local: stop closes the port", not is_open(ports[ECHO]) and is_open(ports[HELLO]))
    with tcp(ports[HELLO]) as c:
        c.recv(100); p.quit(); c.settimeout(5)
        try: ended = c.recv(10) == b""
        except ConnectionResetError: ended = True
        check("Local: ends with the session", ended and not is_open(ports[HELLO]))


def test_remote(server):
    p = Probe(server)
    ports = {}
    for s in (HELLO, DIGEST, SEND, ECHO):
        ports[s] = free_port(); r = p.do(f"start Remote - {ports[s]} 127.0.0.1 {s}")
        assert r and r.startswith("ok"), r
    exchange_checks("Remote", lambda s: tcp(ports[s]))
    r = p.do(f"start Remote 127.0.0.1 {ports[ECHO]} 127.0.0.1 {ECHO}"); check("Remote: says when the server refuses", "refused to open port" in r, r)
    nowhere = free_port(); dead = free_port(); p.do(f"start Remote 127.0.0.1 {dead} 127.0.0.1 {nowhere}")
    with tcp(dead) as c:
        c.settimeout(5)
        try: got = c.recv(10)
        except ConnectionResetError: got = b""
        check("Remote: closes when the destination can't be reached", got == b"")
    p.do("stop 3"); time.sleep(0.3); check("Remote: stop closes the port on the server", not is_open(ports[ECHO]) and is_open(ports[HELLO]))
    p.quit(); time.sleep(0.5); check("Remote: ends with the session", not is_open(ports[HELLO]))
    strict = Sshd("AllowTcpForwarding no\n"); p = Probe(strict)
    r = p.do(f"start Remote - {free_port()} 127.0.0.1 {ECHO}"); check("Remote: says when forwarding is turned off", "refused to open port" in r, r)
    r = p.do("exec echo hi"); check("Remote: the session goes on after a refusal", r == "ok hi", r); p.quit(); strict.stop()


def socks(proxy, port, address=b"\x01\x7f\x00\x00\x01", slow=False):
    c = socket.create_connection(("127.0.0.1", proxy), 10)
    def put(b):
        for i in range(0, len(b), 1 if slow else len(b)): c.sendall(b[i:i + (1 if slow else len(b))]); time.sleep(0.01 if slow else 0)
    put(b"\x05\x02\x00\x02"); assert c.recv(2) == b"\x05\x00"
    put(b"\x05\x01\x00" + address + port.to_bytes(2, "big")); r = c.recv(10, socket.MSG_WAITALL)
    if r[1]: c.close(); raise ConnectionError(r[1])
    return c


def test_dynamic(server):
    p = Probe(server); proxy = free_port(); assert p.do(f"start Dynamic - {proxy}").startswith("ok")
    exchange_checks("Dynamic", lambda s: socks(proxy, s))
    with socks(proxy, ECHO, slow=True) as c: c.sendall(b"hi"); check("Dynamic: a request that arrives byte by byte", c.recv(2) == b"hi")
    with socks(proxy, ECHO, b"\x03\x09localhost") as c: c.sendall(b"hi"); check("Dynamic: a host name", c.recv(2) == b"hi")
    try: six = socket.create_server(("::1", 0), family=socket.AF_INET6)
    except OSError: print("SKIP  Dynamic: an IPv6 address  (no IPv6 here)", flush=True)
    else:
        with socks(proxy, six.getsockname()[1], b"\x04" + b"\0" * 15 + b"\x01"): check("Dynamic: an IPv6 address", True)
    # Data sent together with the request, before the answer.
    with tcp(proxy) as c:
        c.sendall(b"\x05\x01\x00" + b"\x05\x01\x00\x01\x7f\x00\x00\x01" + ECHO.to_bytes(2, "big") + b"early"); c.shutdown(socket.SHUT_WR)
        got = read_all(c); check("Dynamic: data and end of data sent before the answer", got == b"\x05\x00" + b"\x05\0\0\x01" + b"\0" * 6 + b"early", got)
    try: socks(proxy, free_port()); code = 0
    except ConnectionError as e: code = e.args[0]
    check("Dynamic: reports a refused connection", code == 5, code)
    with tcp(proxy) as c: c.sendall(b"\x05\x01\x02"); check("Dynamic: refuses an app that needs a password", c.recv(2) == b"\x05\xff" and c.recv(1) == b"")
    with tcp(proxy) as c: c.sendall(b"\x05\x01\x00"); c.recv(2); c.sendall(b"\x05\x03\x00\x01\0\0\0\0\0\0"); check("Dynamic: refuses UDP", c.recv(10)[:2] == b"\x05\x07" and c.recv(1) == b"")
    with tcp(proxy) as c: c.sendall(b"GET / HTTP/1.1\r\n\r\n"); check("Dynamic: closes on anything that isn't SOCKS5", read_all(c) in (b"\x05\xff", b""))
    web = service(lambda c: (c.recv(1000), c.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello")))
    for scheme, name in (("socks5", "127.0.0.1"), ("socks5h", "localhost")):   # the second lets the server look the name up
        r = subprocess.run(["curl", "-sS", "--noproxy", "", "-m", "10", "-x", f"{scheme}://127.0.0.1:{proxy}", f"http://{name}:{web}/"], capture_output=True, text=True)
        check(f"Dynamic: curl with {scheme}", r.stdout == "hello", r.stderr)
    p.quit()


def test_keep_alive(server, jump=None):
    where = " through a jump host" if jump else ""
    p = Probe(server, jump, keep_alive=1)
    time.sleep(6); check(f"Keep Alive{where}: an answering server stays connected", p.do("exec echo hi") == "ok hi")
    if not jump: check("Keep Alive: asks once per interval and opens nothing on the server", 4 <= server.log().count("rtype cancel-tcpip-forward") <= 8 and "direct-tcpip" not in server.log(), server.log().count("rtype cancel-tcpip-forward"))
    # A frozen server keeps its side of the connection open but no longer answers, as when the network is gone.
    frozen = server.children(); [os.kill(x, signal.SIGSTOP) for x in frozen]
    began = time.time(); got = p.line(12); took = time.time() - began
    [os.kill(x, signal.SIGCONT) for x in frozen]
    check(f"Keep Alive{where}: gives up on a silent server after 3 questions", got == "closed" and 2 <= took <= 7, f"{got} after {took:.1f} s"); p.quit()


def test_keep_alive_off(server):
    p = Probe(server, keep_alive=0); before = server.log().count("cancel-tcpip-forward")
    time.sleep(4); check("Keep Alive: off sends nothing", server.log().count("cancel-tcpip-forward") == before and p.do("exec echo hi") == "ok hi"); p.quit()


def test_answers(server):
    """The question on return to the app: is the connection still there?"""
    p = Probe(server); check("Return: an answering server", p.do("answers 3 now") == "ok true true 0"); p.quit()
    for name, sig, seconds in (("a silent server", signal.SIGSTOP, "2"), ("a closed connection", signal.SIGKILL, "0")):
        p = Probe(server); got = p.do("answers 2 wait"); there = server.children(); [os.kill(x, sig) for x in there]
        time.sleep(0.3); got = [got, p.do("go")]
        if got[1] == "closed": got[1] = p.line()
        if sig == signal.SIGSTOP: [os.kill(x, signal.SIGCONT) for x in there]
        check(f"Return: {name}", got == ["asked", f"ok true false {seconds}"], got); p.quit()


def test_ends(server):
    """What the card says when a session stops."""
    def end(line, before=None, keep_alive=0):
        p = Probe(server, keep_alive=keep_alive); p.do(f"end {line}")
        if before: time.sleep(1); there = server.children(); [os.kill(x, before) for x in there]
        got = p.line(20)
        if got == "closed": got = p.line()
        if before == signal.SIGSTOP: [os.kill(x, signal.SIGCONT) for x in there]
        p.quit(); return got
    for name, want, got in (("exit", "Session ended|You were connected for less than a minute.", lambda: end("exit")),
                            ("exit after a failed command", "Session ended|You were connected for less than a minute.", lambda: end("exit 3")),
                            ("the connection breaks", "Connection lost|The connection was closed after less than a minute.", lambda: end("sleep 60", signal.SIGKILL)),
                            ("the server goes silent", "Connection lost|The server stopped answering after less than a minute.", lambda: end("sleep 60", signal.SIGSTOP, 1))):
        r = got(); check(f"End: {name}", r == want, r)
    for seconds, want in ((0, "less than a minute"), (59, "less than a minute"), (60, "1 minute"), (14 * 60 + 40, "14 minutes"), (3600, "1 hour"), (7300, "2 hours"), (47 * 3600, "47 hours"), (49 * 3600, "2 days")):
        r = subprocess.run([PROBE, "duration", str(seconds)], capture_output=True, text=True).stdout.strip(); check(f"End: {seconds} seconds", r == want, r)


def test_charset():
    def run(name, way, data): return subprocess.run([PROBE, "charset", name, way], input=data, capture_output=True).stdout
    for name, codec in (("iso-8859-1", "latin-1"), ("windows-1252", "cp1252")):
        every = bytes(b for b in range(256) if codec == "latin-1" or b not in (0x81, 0x8d, 0x8f, 0x90, 0x9d))
        check(f"Charset {name}: every byte shows the right character", run(name, "decode", every) == every.decode(codec).encode())
        check(f"Charset {name}: every character is sent as the right byte", run(name, "encode", every.decode(codec).encode()) == every)
        check(f"Charset {name}: characters it doesn't have", run(name, "encode", "a日b👩‍👩‍👧c\r\n".encode()) == b"a?b?c\r\n")
        check(f"Charset {name}: an accent as a separate mark", run(name, "encode", "e\u0301".encode()) == b"\xe9")
        check(f"Charset {name}: control sequences and raw bytes stay", run(name, "encode", b"\x1b[M \xff\xf0") == b"\x1b[M \xff\xf0" and run(name, "decode", b"\x1b[1;5H") == b"\x1b[1;5H")
    check("Charset utf-8: unchanged", run("utf-8", "encode", "é日".encode()) == "é日".encode() == run("utf-8", "decode", "é日".encode()))


def test_why():
    """The reason a server can't be reached, in words for the user."""
    def why(host, port): return subprocess.run([PROBE, "why", host, str(port)], capture_output=True, text=True, timeout=100).stdout.strip()
    r = why("127.0.0.1", free_port()); check("Why: nothing listens", r == "Connection refused. Is SSH running on that port?", r)
    r = why("nothing.invalid", 22); check("Why: no such address", r == "Could not find a server with this address. Check the address and your internet connection.", r)
    r = subprocess.run([PROBE, "slow"], capture_output=True, text=True).stdout.splitlines(); check("Why: too slow, or not allowed", r == ["The server took too long to answer. Try again.", "The server doesn't allow this for your user."], r)
    closes = socket.create_server(("127.0.0.1", 0)); threading.Thread(target=lambda: closes.accept()[0].close(), daemon=True).start()
    r = why("127.0.0.1", closes.getsockname()[1]); check("Why: the server hangs up", r == "The server closed the connection.", r)
    if sys.platform != "linux": return   # only there a full queue makes a server silent
    silent = socket.create_server(("127.0.0.1", 0), backlog=0); waiting = []
    for _ in range(4): s = socket.socket(); s.setblocking(False); s.connect_ex(silent.getsockname()); waiting.append(s)
    r = why("127.0.0.1", silent.getsockname()[1]); check("Why: no answer", r == "The server doesn't answer. Check the address and that the server is on and reachable.", r)


def test_addresses():
    cases = {"ssh admin@192.0.2.1": "admin|192.0.2.1|22", "admin@192.0.2.1:2222": "admin|192.0.2.1|2222", "ssh -p 2222 a@b.example": "a|b.example|2222",
             "ssh a@b.example -p2222": "a|b.example|2222", "ssh -i ~/.ssh/key a@b.example": "a|b.example|22", "ssh -vA -l bob b.example uptime": "bob|b.example|22",
             "2001:db8::1": "|2001:db8::1|22", "a@[2001:db8::1]:2200": "a|2001:db8::1|2200", "ssh://a@b.example:2200/": "a|b.example|2200",
             "SSH b.example": "|b.example|22", "a@b@c.example": "a@b|c.example|22", "192.0.2.1 -p 70000": "none", "192.0.2.1:0": "none", "b.example:x": "none",
             "ssh": "none", "-p": "none", "a@": "none", "b example;rm": "|b|22", "b;rm": "none"}
    got = subprocess.run([PROBE, "address"], input="\n".join(cases) + "\n", capture_output=True, text=True).stdout.splitlines()
    for (text, want), g in zip(cases.items(), got): check(f"Address: {text}", g == want, g)
    check("Address: every line answered", len(got) == len(cases))


def test_keys():
    def read(*a): return subprocess.run([PROBE, "key", *a], capture_output=True, text=True).stdout.strip()
    for name, make, passphrase, works in (("ED25519", ["ed25519"], "", True), ("ED25519 with a passphrase", ["ed25519"], "open sesame", True), ("RSA", ["rsa", "-b", "2048"], "", True),
                                          ("RSA with a passphrase", ["rsa", "-b", "2048"], "open sesame", True), ("ECDSA", ["ecdsa"], "", False), ("RSA in PEM", ["rsa", "-b", "2048", "-m", "PEM"], "", False)):
        f = f"{work}/k-{name.replace(' ', '-')}"
        subprocess.run(["ssh-keygen", "-q", "-t", *make, "-N", passphrase, "-C", "", "-f", f], check=True)
        got = read(f, *([passphrase] if passphrase else []))
        check(f"Key: {name}", got == open(f + ".pub").read().strip() if works else got.startswith("error This key"), got)
        if passphrase: check(f"Key: {name}, wrong", read(f, "nope").startswith("error This key can't be read. Check the passphrase"))


def test_files():
    server = Sshd("Subsystem sftp internal-sftp\n"); p = Probe(server); there = f"{work}/there"; os.mkdir(there)
    for size in (0, 1, 31_999, 32_000, 32_001, 32_000 * 16, len(BIG)):
        open(f"{there}/a{size}", "wb").write(BIG[:size])
        r = p.do(f"get {there}/a{size} {work}/got{size}", 60); check(f"Files: download {size} bytes", r == "ok" and open(f"{work}/got{size}", "rb").read() == BIG[:size], r)
        r = p.do(f"put {work}/got{size} {there}/b{size}", 60); check(f"Files: upload {size} bytes", r == "ok" and open(f"{there}/b{size}", "rb").read() == BIG[:size], r)
    r = p.do(f"get {there}/none {work}/none"); check("Files: a missing file", r == "error It does not exist on the server." and not os.path.exists(f"{work}/none"), r)
    r = p.do(f"get {there} {work}/folder"); check("Files: a folder can't be downloaded", r.startswith("error") and not os.path.exists(f"{work}/folder"), r)
    r = p.do(f"put {work}/key {work}/no/such/folder"); check("Files: upload to a missing folder", r.startswith("error"), r)
    r = p.do(f"names {there}"); check("Files: lists a folder", "a0,a1," in r, r)
    p.quit(); server.stop()
    odd = Sshd(f"Subsystem sftp {sys.executable} {HERE}/odd_sftp.py\n"); p = Probe(odd)
    r = p.do("names /"); check("Files: names that point to other folders are left out", r == "ok plain.txt,\u00e9 \u65e5.txt", r); p.quit(); odd.stop()


def sign_in(answers, **options):
    """What SignIn asks and does, line by line (see SignInTest.swift)."""
    text = "".join(f"{k}={v}\n" for k, v in options.items()) + "".join(f"type={a}\n" for a in answers) + "go\n"
    return subprocess.run([PROBE, "signin"], input=text, capture_output=True, text=True, timeout=60).stdout.splitlines()


def test_sign_in():
    """Which questions are asked, and when. The password checks need an account on this machine: NETSSH_SSH_USER and NETSSH_SSH_PASS."""
    keys = Sshd("PasswordAuthentication no\n"); me = subprocess.run(["whoami"], capture_output=True, text=True).stdout.strip()
    def fp(server): return subprocess.run(["ssh-keygen", "-lf", f"{work}/host{server.port}.pub"], capture_output=True, text=True).stdout.split()[1]
    trust = f"trust? 127.0.0.1 {fp(keys)}"
    got = sign_in([], port=keys.port, user=me, key=f"{work}/key")
    check("Sign in: a new server is asked about once, then the key works", got == ["has login: true", trust, "saved host key", f"in: {me}", "has login: true"], got)
    got = sign_in([], port=keys.port, user=me, key=f"{work}/key", trust="no")
    check("Sign in: a server that isn't trusted", got[1:3] == [trust, "failed: Host key was not trusted."], got)
    got = sign_in(["secret"], port=keys.port, user=me, known="SHA256:other")
    check("Sign in: a changed host key gives the full warning", f"failed: WARNING: the host key has CHANGED ({fp(keys)})" in got[2] and "password" not in keys.log().lower().replace("passwordauthentication", ""), got)
    got = sign_in(["secret"], port=keys.port, user=me, known=fp(keys))
    check("Sign in: a server that takes no passwords", got[1:4] == [f"password? {me}@127.0.0.1", f"password? {me}@127.0.0.1 refused", "cancelled"], got)
    subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", f"{work}/otherkey"], check=True)
    got = sign_in([], port=keys.port, user=me, key=f"{work}/otherkey", known=fp(keys))
    check("Sign in: a refused key", got[1] == "failed: Authentication failed. The server did not accept this SSH key.", got)
    got = sign_in([], port=free_port(), user=me, known="x", saved="x"); check("Sign in: nothing answers", got[1].startswith("failed: Connection refused"), got)
    got = sign_in([], port=keys.port, user=me, jumpgone=1); check("Sign in: a deleted jump host is never left out", "has been deleted" in got[1], got)
    got = sign_in(["cancel"], port=keys.port, user=me, known=fp(keys)); check("Sign in: cancel", got[1:3] == [f"password? {me}@127.0.0.1", "cancelled"], got)
    got = sign_in(["close"], port=keys.port, user=me, known=fp(keys), remember="yes"); check("Sign in: closed while asking", got[2] == "cancelled" and not any(l.startswith("remember") for l in got), got)
    user, pw = os.environ.get("NETSSH_SSH_USER"), os.environ.get("NETSSH_SSH_PASS")
    if not (user and pw): print("SKIP  Sign in: passwords  (set NETSSH_SSH_USER and NETSSH_SSH_PASS)", flush=True); keys.stop(); return
    server = Sshd("PasswordAuthentication yes\n"); known = fp(server); ask = f"password? {user}@127.0.0.1"
    got = sign_in([], port=server.port, user=user, saved=pw, known=known); check("Password: saved", got == ["has login: true", f"in: {user}", "has login: true"], got)
    got = sign_in([pw], port=server.port, user=user, twice="yes")
    check("Password: none saved asks after the host key, is not remembered, and is not asked twice", got == ["has login: false", f"trust? 127.0.0.1 {known}", "saved host key", ask, f"in: {user}", f"in: {user}", "has login: true"], got)
    got = sign_in(["wrong", "also wrong", pw], port=server.port, user=user, known=known, remember="yes")
    check("Password: asks again until it is right, and saves only that one", got == ["has login: false", ask, ask + " refused", ask + " refused", f"remember {pw} for the host", f"in: {user}", "has login: true"], got)
    got = sign_in([pw], port=server.port, user=user, known=known, saved="old"); check("Password: a refused saved one asks", got[1:3] == [ask + " refused", f"in: {user}"], got)
    got = sign_in([pw], port=server.port, user=user, known=known, twice="yes", thenuser=me, thenkey=f"{work}/key")
    check("Password: the saved login is tried before asking again", got[1:4] == [ask, f"in: {user}", f"in: {me}"], got)
    time.sleep(1); check("Password: refused connections are closed", len(server.children()) == 0, len(server.children()))
    gate = Sshd("PasswordAuthentication yes\n")
    got = sign_in([pw, pw], port=server.port, user=user, jump=gate.port, remember="yes")
    check("Password: through a jump host, for each one", got == ["has login: false", f"trust? 127.0.0.1 {fp(gate)}", "saved host key", ask, f"remember {pw} for the jump host", f"trust? 127.0.0.1 {known}", "saved host key", ask, f"remember {pw} for the host", f"in: {user}", "has login: true"], got)
    got = sign_in([], port=server.port, user=user, jump=gate.port, jumpknown="SHA256:other", jumpsaved=pw, saved=pw)
    check("Password: a jump host with a changed key is named", got[1].startswith("failed: Jump host gate: WARNING: the host key has CHANGED"), got)
    for s in (keys, server, gate): s.stop()


def test_host_key_through_jump():
    jump, target = Sshd(), Sshd(); p = Probe(jump)
    want = subprocess.run(["ssh-keygen", "-lf", f"{work}/host{target.port}.pub"], capture_output=True, text=True).stdout.split()[1]
    began = time.time(); r = p.do(f"hostkey {target.port}"); check("Reads a host key through a jump host", r == f"ok {want}" and time.time() - began < 5, r)
    r = p.do("exec echo hi"); check("The jump host stays connected after that", r == "ok hi", r)
    r = p.do(f"hostkey {free_port()}"); check("A target that can't be reached gives an error", r is not None and r.startswith("error"), r); p.quit(); jump.stop(); target.stop()


HELLO, DIGEST, SEND, ECHO = map(service, (hello_first, digest_after_eof, send_big, echo))
if len(sys.argv) > 1: PROBE = os.path.abspath(sys.argv[1])
else:
    subprocess.run(["swift", "build", "--package-path", HERE], check=True)
    PROBE = subprocess.run(["swift", "build", "--package-path", HERE, "--show-bin-path"], check=True, capture_output=True, text=True).stdout.strip() + "/Probe"
subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", f"{work}/key"], check=True)
shutil.copy(f"{work}/key.pub", f"{work}/authorized_keys")
if os.geteuid() == 0: os.makedirs("/run/sshd", exist_ok=True)

servers = []
def sshd(): servers.append(Sshd()); return servers[-1]
jobs = [lambda: test_answers(sshd()), lambda: test_ends(sshd()), lambda: test_local(sshd()), lambda: test_local(sshd(), sshd()), lambda: test_remote(sshd()), lambda: test_dynamic(sshd()),
        lambda: test_keep_alive(sshd()), lambda: test_keep_alive(sshd(), sshd()),
        lambda: test_keep_alive_off(sshd()), test_charset, test_handshake_sizes,
        test_addresses, test_why, test_keys, test_files, test_host_key_through_jump, test_sign_in]
def guarded(job):
    try: job()
    except Exception as e: import traceback; traceback.print_exc(); failures.append(repr(e))
try:
    threads = [threading.Thread(target=guarded, args=(j,), daemon=True) for j in jobs]
    [t.start() for t in threads]; [t.join(120) for t in threads]
    if any(t.is_alive() for t in threads): failures.append("a test did not finish")
finally:
    for s in servers: s.stop()
    shutil.rmtree(work, ignore_errors=True)
print(f"{len(failures)} failed" if failures else "All passed")
os._exit(1 if failures else 0)
