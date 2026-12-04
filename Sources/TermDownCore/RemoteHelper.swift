import CryptoKit
import Foundation

/// The Python helper termdown runs on a remote Rex server: `check` reports the Python version, `relay` carries a
/// preview's terminal bytes between the remote pane and this Mac, and `probe` answers questions about a pane's files.
public enum RemoteHelper {
  public static let remoteDirectory = "~/.cache/termdown"
  public static let minimumPython = "3.8"

  /// The first 8 lowercase hex digits of the SHA-256 of `script`, so each version of the helper has its own file.
  public static var hash: String {
    SHA256.hash(data: Data(script.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
  }

  public static var fileName: String { "termdown-helper-\(hash).py" }

  public static let script = #"""
    # termdown's remote helper. One file, Python 3.8 or later, standard library only.
    # termdown copies it to ~/.cache/termdown/termdown-helper-<hash>.py and runs it in a Rex pane:
    #   check                                  print the Python version
    #   relay --id ID --port PORT --file PATH  carry a preview's terminal bytes to and from this Mac
    #   probe --id ID --port PORT              answer this Mac's questions about a pane's files
    # It avoids syntax newer than Python 3.6 so that an older interpreter reaches the version check.
    import errno
    import fcntl
    import glob
    import hashlib
    import json
    import os
    import select
    import signal
    import socket
    import stat
    import struct
    import sys
    import termios
    import time
    import tty


    def check_version():
        if sys.version_info < (3, 8):
            version = "%d.%d.%d" % tuple(sys.version_info[:3])
            sys.stderr.write("termdown: this host has Python %s; termdown needs Python 3.8 or later\n" % version)
            sys.exit(3)


    check_version()


    def python_version():
        return "%d.%d.%d" % tuple(sys.version_info[:3])

    PROTOCOL = 1
    HELLO, WELCOME, REFUSE, INPUT, OUTPUT, CONTROL = 0x01, 0x02, 0x03, 0x10, 0x11, 0x20
    MAX_PAYLOAD = 1048576
    CHUNK = 65536
    HANDSHAKE_TIMEOUT = 10.0
    PING_INTERVAL = 10.0
    SILENCE_LIMIT = 30.0
    POLL_INTERVAL = 0.25
    STALE_TOKEN_AGE = 60.0
    LINGER = 2.0
    SKIPPED = (".git", "node_modules", ".build", ".venv")
    CACHE_DIR = os.path.join(os.path.expanduser("~"), ".cache", "termdown")
    LOST = "termdown: lost the connection to this Mac. Press any key."
    # Leaves the viewer's alternate screen, colours and hidden cursor, so a last line starts at column 0 of the shell's.
    LEAVE_VIEWER_SCREEN = "\x1b[0m\x1b[?1049l\x1b[?25h"


    class Usage(Exception):
        pass


    class Lost(Exception):
        pass


    def say(line):
        # The tty may be in raw mode, where a bare newline does not return the cursor.
        try:
            os.write(2, (line + "\r\n").encode("utf-8", "replace"))
        except OSError:
            pass


    def own_hash():
        with open(os.path.abspath(__file__), "rb") as f:
            return hashlib.sha256(f.read()).hexdigest()[:8]


    def set_process_name():
        if not sys.platform.startswith("linux"):
            return
        try:
            import ctypes
            ctypes.CDLL(None).prctl(15, b"termdown", 0, 0, 0)
        except Exception:
            pass


    def read_token(run_dir, id):
        # The token must be a regular file of ours with mode 0600; it is unlinked as soon as it is read.
        if not id or "/" in id or id.startswith("."):
            return None
        path = os.path.join(run_dir, id + ".token")
        try:
            fd = os.open(path, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0))
        except OSError:
            return None
        try:
            info = os.fstat(fd)
            if not stat.S_ISREG(info.st_mode):
                return None
            if info.st_uid != os.getuid() or stat.S_IMODE(info.st_mode) != 0o600:
                # Someone else could have read it: it is no good to anyone now.
                try:
                    os.unlink(path)
                except OSError:
                    pass
                return None
            data = os.read(fd, 256)
        finally:
            os.close(fd)
        try:
            os.unlink(path)
        except OSError:
            return None
        token = data.decode("ascii", "replace").strip()
        if len(token) != 64 or any(c not in "0123456789abcdef" for c in token):
            return None
        return token


    def sweep(cache_dir, own_names):
        # Drops tokens nobody picked up and helpers that an older or newer termdown left behind. own_names holds this
        # helper's name by hash and the name it runs under, which differ if its installed bytes were changed.
        now = time.time()
        for path in glob.glob(os.path.join(cache_dir, "run", "*.token")):
            try:
                if now - os.lstat(path).st_mtime > STALE_TOKEN_AGE:
                    os.unlink(path)
            except OSError:
                pass
        for path in glob.glob(os.path.join(cache_dir, "termdown-helper-*.py")):
            if os.path.basename(path) not in own_names:
                try:
                    os.unlink(path)
                except OSError:
                    pass


    class Frames:
        # One type byte, a four-byte big-endian length, then the payload; the same rules as RelayFrameReader.
        TYPES = (HELLO, WELCOME, REFUSE, INPUT, OUTPUT, CONTROL)

        def __init__(self):
            self.buffer = bytearray()

        @staticmethod
        def encode(type, payload):
            return struct.pack(">BI", type, len(payload)) + payload

        @staticmethod
        def control(message):
            return Frames.encode(CONTROL, encode_json(message))

        def feed(self, data):
            self.buffer.extend(data)
            frames = []
            start = 0
            while len(self.buffer) - start >= 1:
                type = self.buffer[start]
                if type not in Frames.TYPES:
                    raise ValueError("unknown frame type %d" % type)
                if len(self.buffer) - start < 5:
                    break
                length = struct.unpack(">I", bytes(self.buffer[start + 1:start + 5]))[0]
                if length > MAX_PAYLOAD:
                    raise ValueError("frame of %d bytes" % length)
                if len(self.buffer) - start < 5 + length:
                    break
                frames.append((type, bytes(self.buffer[start + 5:start + 5 + length])))
                start += 5 + length
            del self.buffer[:start]
            return frames


    def encodable(path):
        # os.walk gives undecodable names as surrogate escapes, and JSON may hold a lone surrogate; neither can be sent.
        try:
            path.encode("utf-8")
            return True
        except UnicodeEncodeError:
            return False


    def encode_json(value):
        # Sorted, compact and unescaped, as this Mac's JSONEncoder writes it.
        return json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode("utf-8")


    def connect(port):
        sock = socket.create_connection(("127.0.0.1", port), timeout=HANDSHAKE_TIMEOUT)
        sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        return sock


    def recv_exact(sock, count):
        data = b""
        while len(data) < count:
            chunk = sock.recv(count - len(data))
            if not chunk:
                raise Lost()
            data += chunk
        return data


    def handshake(sock, hello):
        # Sends HELLO and reads exactly one frame, so nothing after WELCOME is taken from the socket here.
        # True on WELCOME; on REFUSE prints why and returns False.
        sock.sendall(Frames.encode(HELLO, encode_json(hello)))
        try:
            header = recv_exact(sock, 5)
            type, length = struct.unpack(">BI", header)
            if type not in (WELCOME, REFUSE) or length > MAX_PAYLOAD:
                raise Lost()
            payload = recv_exact(sock, length)
        except (OSError, socket.timeout):
            raise Lost()
        if type == WELCOME:
            sock.settimeout(None)
            return True
        message = None
        try:
            message = json.loads(payload.decode("utf-8")).get("message")
        except (ValueError, AttributeError):
            pass
        say("termdown: " + message if message else "termdown: this Mac refused the connection")
        return False


    def window_size():
        try:
            rows, cols, xpx, ypx = struct.unpack("HHHH", fcntl.ioctl(1, termios.TIOCGWINSZ, b"\0" * 8))
            return {"rows": rows, "cols": cols, "xpx": xpx, "ypx": ypx}
        except (OSError, IOError):
            return None


    def file_state(path):
        try:
            info = os.stat(path)
        except OSError:
            return {"path": path, "exists": False}
        return {"path": path, "exists": True, "size": info.st_size, "mtime_ns": info.st_mtime_ns}


    def make_hello(role, id, token, helper):
        hello = {"protocol": PROTOCOL, "role": role, "id": id, "token": token, "helper": helper,
                 "python": python_version()}
        size = window_size()
        if size:
            hello.update(size)
        for key, name in (("term", "TERM"), ("rex_block", "REX_BLOCK"), ("home", "HOME")):
            value = os.environ.get(name)
            if value is not None:
                hello[key] = value
        return hello


    def start(options, role):
        # Shared by relay and probe: name the process, take the token, sweep, connect and shake hands.
        set_process_name()
        helper = own_hash()
        token = read_token(os.path.join(CACHE_DIR, "run"), options["id"])
        sweep(CACHE_DIR, ("termdown-helper-%s.py" % helper, os.path.basename(__file__)))
        if token is None:
            say("termdown: no valid token for this preview")
            sys.exit(2)
        hello = make_hello(role, options["id"], token, helper)
        if "file" in options:
            hello["file"] = file_state(options["file"])
        try:
            sock = connect(options["port"])
        except (OSError, socket.timeout) as error:
            say("termdown: could not connect to this Mac (%s). Try again." % (error.strerror or error))
            sys.exit(1)
        try:
            welcomed = handshake(sock, hello)
        except Lost:
            say("termdown: this Mac closed the connection before the preview started")
            sys.exit(1)
        if not welcomed:
            sys.exit(4)
        return sock


    class Terminal:
        # Raw mode on fd 0, restored on every way out.
        def __init__(self, fd):
            self.fd = fd
            self.saved = None

        def raw(self):
            try:
                self.saved = termios.tcgetattr(self.fd)
                tty.setraw(self.fd)
            except termios.error:
                self.saved = None

        def restore(self):
            if self.saved is not None:
                try:
                    termios.tcsetattr(self.fd, termios.TCSAFLUSH, self.saved)
                except termios.error:
                    pass
                self.saved = None

        def show_and_wait_for_key(self, line):
            # Raw mode first, which drops keys typed earlier, then the line: only a key pressed after it counts.
            saved = None
            try:
                saved = termios.tcgetattr(self.fd)
                tty.setraw(self.fd)
            except termios.error:
                saved = None
            say(LEAVE_VIEWER_SCREEN + "\r\n" + line)
            try:
                os.read(self.fd, 1)
            except OSError:
                pass
            finally:
                if saved is not None:
                    try:
                        termios.tcsetattr(self.fd, termios.TCSAFLUSH, saved)
                    except termios.error:
                        pass


    def file_identity(path):
        try:
            info = os.stat(path)
        except OSError:
            return None
        return (info.st_mtime_ns, info.st_size, info.st_ino)


    def file_report(path, identity):
        if identity is None:
            return {"type": "gone", "path": path}
        return {"type": "changed", "path": path, "size": identity[1], "mtime_ns": identity[0]}


    class Watcher:
        # Polls the watched paths' stat every POLL_INTERVAL. A path is reported changed once its (mtime_ns, size, ino)
        # differs from the last report and was the same on two polls in a row, and gone as soon as it is missing.
        def __init__(self):
            self.reported = {}
            self.pending = {}
            self.next_poll = 0.0

        def set(self, paths, now):
            # Replaces the list; each path new to it is reported at once with its current state.
            changes = []
            reported = {}
            for path in paths:
                if not isinstance(path, str) or path in reported:
                    continue
                if path in self.reported:
                    reported[path] = self.reported[path]
                else:
                    reported[path] = file_identity(path)
                    changes.append(file_report(path, reported[path]))
            self.pending = dict((path, identity) for path, identity in self.pending.items() if path in reported)
            self.reported = reported
            self.next_poll = now + POLL_INTERVAL
            return changes

        def poll(self, now):
            if now < self.next_poll:
                return []
            self.next_poll = now + POLL_INTERVAL
            changes = []
            for path, last in list(self.reported.items()):
                identity = file_identity(path)
                if identity == last:
                    self.pending.pop(path, None)
                elif identity is None or self.pending.get(path) == identity:
                    self.reported[path] = identity
                    self.pending.pop(path, None)
                    changes.append(file_report(path, identity))
                else:
                    self.pending[path] = identity
            return changes


    def write_all(fd, data):
        view = memoryview(data)
        while view:
            try:
                written = os.write(fd, view)
            except OSError as error:
                if error.errno in (errno.EAGAIN, errno.EINTR):
                    select.select([], [fd], [], 1.0)
                    continue
                raise
            view = view[written:]


    def relay(options):
        terminal = Terminal(0)
        wake_read, wake_write = os.pipe()
        for fd in (wake_read, wake_write):
            fcntl.fcntl(fd, fcntl.F_SETFL, fcntl.fcntl(fd, fcntl.F_GETFL) | os.O_NONBLOCK)

        def on_winch(signum, frame):
            try:
                os.write(wake_write, b"w")
            except OSError:
                pass

        def on_end(signum, frame):
            sys.exit(1)

        signal.signal(signal.SIGWINCH, on_winch)
        signal.signal(signal.SIGTERM, on_end)
        signal.signal(signal.SIGHUP, on_end)
        terminal.raw()
        try:
            sock = start(options, "relay")
            bye = pump(sock, terminal, wake_read)
        except Lost:
            terminal.show_and_wait_for_key(LOST)
            sys.exit(1)
        finally:
            terminal.restore()
        if bye:
            terminal.show_and_wait_for_key(bye)
        sys.exit(0)


    def pump(sock, terminal, wake_read):
        # Returns the message of the Mac's bye (or None) when the Mac ends the preview; raises Lost otherwise.
        frames = Frames()
        watcher = Watcher()
        seq = 0
        now = time.monotonic()
        next_ping = now + PING_INTERVAL
        heard = now
        while True:
            wait = min(POLL_INTERVAL, max(0.0, watcher.next_poll - time.monotonic()))
            try:
                ready = select.select([0, sock, wake_read], [], [], wait)[0]
            except (OSError, select.error):
                raise Lost()
            now = time.monotonic()
            try:
                if wake_read in ready:
                    while True:
                        try:
                            if not os.read(wake_read, 64):
                                break
                        except OSError:
                            break
                    size = window_size()
                    if size:
                        message = {"type": "resize"}
                        message.update(size)
                        sock.sendall(Frames.control(message))
                if 0 in ready:
                    data = os.read(0, CHUNK)
                    if not data:
                        raise Lost()
                    sock.sendall(Frames.encode(INPUT, data))
                if sock in ready:
                    data = sock.recv(CHUNK)
                    if not data:
                        raise Lost()
                    heard = now
                    for type, payload in frames.feed(data):
                        if type == OUTPUT:
                            write_all(1, payload)
                        elif type == CONTROL:
                            message = json.loads(payload.decode("utf-8"))
                            kind = message.get("type")
                            if kind == "ping":
                                sock.sendall(Frames.control({"type": "pong", "seq": message.get("seq", 0)}))
                            elif kind == "watch":
                                for change in watcher.set(message.get("paths") or [], now):
                                    sock.sendall(Frames.control(change))
                            elif kind == "bye":
                                return message.get("message")
                        else:
                            # HELLO, WELCOME, REFUSE and INPUT have no place after WELCOME.
                            raise Lost()
                for change in watcher.poll(now):
                    sock.sendall(Frames.control(change))
                if now >= next_ping:
                    seq += 1
                    sock.sendall(Frames.control({"type": "ping", "seq": seq}))
                    next_ping = now + PING_INTERVAL
            except (OSError, ValueError, AttributeError):
                raise Lost()
            if now - heard > SILENCE_LIMIT:
                raise Lost()


    def is_markdown(path):
        lower = path.lower()
        return lower.endswith(".md") or lower.endswith(".markdown")


    def parse_json(data):
        try:
            return json.loads(data.decode("utf-8"))
        except ValueError:
            return None


    def find_session(pids, claude_dir):
        # As PaneFiles.session: the first pid whose record holds a non-empty sessionId, with the folder it started in.
        for pid in pids:
            if not isinstance(pid, int) or isinstance(pid, bool):
                continue
            try:
                with open(os.path.join(claude_dir, "sessions", "%d.json" % pid), "rb") as f:
                    record = parse_json(f.read())
            except OSError:
                continue
            if not isinstance(record, dict):
                continue
            id = record.get("sessionId")
            if isinstance(id, str) and id:
                cwd = record.get("cwd")
                return id, cwd if isinstance(cwd, str) else None
        return None


    def read_transcript(session_id, claude_dir, tail):
        # As PaneFiles.transcript: the Markdown files tool calls wrote or read, oldest first, and the newest cwd.
        projects = os.path.join(claude_dir, "projects")
        try:
            folders = sorted(os.listdir(projects))
        except OSError:
            folders = []
        touched = []
        directory = None
        for folder in folders:
            try:
                with open(os.path.join(projects, folder, session_id + ".jsonl"), "rb") as f:
                    size = f.seek(0, 2)
                    start = size - tail if size > tail else 0
                    f.seek(start)
                    data = f.read()
            except OSError:
                continue
            lines = [line for line in data.split(b"\n") if line]
            if start > 0 and lines:
                del lines[0]
            for line in reversed(lines[-400:]):
                if b'"cwd"' in line:
                    entry = parse_json(line)
                    cwd = entry.get("cwd") if isinstance(entry, dict) else None
                    if isinstance(cwd, str) and cwd:
                        directory = cwd
                        break
            for line in lines:
                if b'"tool_use"' not in line or b".m" not in line:
                    continue
                entry = parse_json(line)
                message = entry.get("message") if isinstance(entry, dict) else None
                content = message.get("content") if isinstance(message, dict) else None
                if not isinstance(content, list) or not all(isinstance(block, dict) for block in content):
                    continue
                for block in content:
                    if block.get("type") != "tool_use":
                        continue
                    name = block.get("name")
                    input = block.get("input")
                    path = input.get("file_path") if isinstance(input, dict) else None
                    if not isinstance(name, str) or not isinstance(path, str) or not is_markdown(path):
                        continue
                    if not encodable(path):
                        continue
                    if name in ("Write", "Edit", "MultiEdit"):
                        touched.append((path, True))
                    elif name == "Read":
                        touched.append((path, False))
        return touched, directory


    def search_suffix(token):
        # The key PaneFiles.rank looks a partial path up by: ../deep/day-1/t.md is deep/day-1/t.md.
        suffix = os.path.normpath(token)
        while suffix.startswith(("./", "../", "/")):
            suffix = suffix.lstrip(".").lstrip("/")
        return suffix


    def search(roots, suffixes, limit):
        # As PaneFiles.search: files under roots whose path ends with one of suffixes, found within limit seconds.
        hits = {}
        names = set(os.path.basename(suffix) for suffix in suffixes)
        deadline = time.monotonic() + limit
        for root in roots:
            for top, folders, files in os.walk(root):
                folders[:] = [folder for folder in folders if folder not in SKIPPED]
                for name in files:
                    if name in names:
                        path = os.path.join(top, name)
                        if not encodable(path):
                            continue
                        for suffix in suffixes:
                            if suffix not in hits and path.endswith("/" + suffix):
                                hits[suffix] = path
                    if len(hits) == len(suffixes) or time.monotonic() > deadline:
                        return hits
                if time.monotonic() > deadline:
                    return hits
        return hits


    def probe_answer(request):
        # The facts PaneFiles.rank needs about this host, for RemotePaneFacts on the Mac. The ranking stays there.
        home = request.get("home") or os.path.expanduser("~")
        claude_dir = (request.get("claude_dir") or os.environ.get("CLAUDE_CONFIG_DIR")
                      or os.path.join(os.path.expanduser("~"), ".claude"))
        pids = request.get("pids") or []
        directories = [d for d in request.get("directories") or [] if isinstance(d, str)]
        tokens = [t for t in request.get("tokens") or [] if isinstance(t, str) and t]
        answer = {"session": None, "touched": [], "files": {}, "search": {}}
        touched = []
        session = find_session(pids, claude_dir)
        if session is not None:
            id, session_directory = session
            touched, transcript_directory = read_transcript(id, claude_dir, int(request.get("transcript_tail") or 0))
            answer["session"] = {"id": id}
            if session_directory is not None:
                answer["session"]["directory"] = session_directory
            if transcript_directory is not None:
                answer["transcript_directory"] = transcript_directory
            answer["touched"] = [{"path": path, "wrote": wrote} for path, wrote in touched]
            # As PaneFilesCommand: the transcript's folder first, then the one the session started in.
            for directory in (session_directory, transcript_directory):
                if directory:
                    directories = [directory] + [d for d in directories if d != directory]
        answer["directories"] = directories

        files = answer["files"]

        def check(path):
            if path not in files and encodable(path) and os.path.isfile(path):
                real = os.path.realpath(path)
                if encodable(real):
                    files[path] = real

        loose = set()
        for word in tokens:
            token = home + word[1:] if word.startswith("~/") else word
            if token.startswith("/"):
                check(token)
                continue
            candidates = [os.path.normpath(os.path.join(directory, token)) for directory in directories]
            for candidate in candidates:
                check(candidate)
            if any(candidate in files for candidate in candidates):
                continue
            suffix = search_suffix(token)
            if any(path.endswith("/" + suffix) and os.path.isfile(path) for path, _ in touched):
                continue
            if "/" in suffix:
                loose.add(suffix)
        for path, _ in touched:
            check(path)
        if loose:
            answer["search"] = search(directories, loose, float(request.get("search_time") or 0))
            for path in answer["search"].values():
                check(path)
        return answer


    def finish(sock):
        # Half-closes, then reads until the Mac closes, so that unread bytes cannot turn the close into a reset that
        # throws away the answer before the Mac reads it.
        try:
            sock.shutdown(socket.SHUT_WR)
            sock.settimeout(LINGER)
            while sock.recv(CHUNK):
                pass
        except OSError:
            pass
        sock.close()


    def probe(options):
        sock = start(options, "probe")
        # A Mac that vanishes without closing the connection must not leave the probe waiting forever.
        sock.settimeout(SILENCE_LIMIT)
        frames = Frames()
        try:
            while True:
                data = sock.recv(CHUNK)
                if not data:
                    sys.exit(1)
                for type, payload in frames.feed(data):
                    if type != CONTROL:
                        continue
                    message = json.loads(payload.decode("utf-8"))
                    kind = message.get("type")
                    if kind == "probe":
                        result = {"type": "probe-result"}
                        result.update(probe_answer(message))
                        sock.sendall(Frames.control(result))
                        sock.sendall(Frames.control({"type": "bye", "reason": "done"}))
                        finish(sock)
                        sys.exit(0)
                    elif kind == "ping":
                        sock.sendall(Frames.control({"type": "pong", "seq": message.get("seq", 0)}))
                    elif kind == "bye":
                        sys.exit(0)
        except (OSError, ValueError, AttributeError, TypeError):
            sys.exit(1)


    def parse_options(arguments, required):
        options = {}
        names = {"--id": "id", "--port": "port", "--file": "file"}
        index = 0
        while index < len(arguments):
            name = names.get(arguments[index])
            if name is None or index + 1 >= len(arguments):
                raise Usage()
            options[name] = arguments[index + 1]
            index += 2
        if any(key not in options for key in required):
            raise Usage()
        try:
            options["port"] = int(options["port"])
        except ValueError:
            raise Usage()
        if not 0 < options["port"] < 65536:
            raise Usage()
        return options


    def main(argv):
        usage = ("usage: termdown-helper check\n"
                 "       termdown-helper relay --id ID --port PORT --file PATH\n"
                 "       termdown-helper probe --id ID --port PORT\n")
        mode = argv[1] if len(argv) > 1 else None
        try:
            if mode == "check" and len(argv) == 2:
                sys.stdout.write("python %s\n" % python_version())
                return 0
            if mode == "relay":
                relay(parse_options(argv[2:], ("id", "port", "file")))
            elif mode == "probe":
                probe(parse_options(argv[2:], ("id", "port")))
            else:
                raise Usage()
        except Usage:
            sys.stderr.write(usage)
            return 64
        return 0


    if __name__ == "__main__":
        sys.exit(main(sys.argv))
    """#
}

/// Why the helper could not be put to use on a host.
public enum RemoteHelperError: Error, Equatable, CustomStringConvertible {
  case pythonMissing(String)
  case pythonTooOld(String, String)
  case uploadFailed(String, String)
  case noFileCopy(String)
  case checkFailed(String, String)

  public var description: String {
    switch self {
    case .pythonMissing(let host):
      return
        "termdown: python3 was not found on \(host). Previews of its panes need Python 3.8 or later on the login shell's PATH."
    case .pythonTooOld(let host, let version):
      return "termdown: \(host) has Python \(version); previews of its panes need 3.8 or later"
    case .uploadFailed(let host, let message):
      return "termdown: could not copy the helper to \(host): \(message)"
    case .noFileCopy(let host):
      return
        "termdown: \(host)'s Rex server does not allow copying files (it was started with --no-fs), so termdown cannot preview files there"
    case .checkFailed(let host, let detail):
      return "termdown: the helper could not start on \(host): \(detail)"
    }
  }
}

extension RemoteHelper {
  /// The argv for a helper block: the login shell finds python3 and runs the installed file. Nothing secret
  /// goes in it; the one-time token is a file the helper reads.
  public static func launchCommand(mode: String, arguments: [String]) -> [String] {
    let script =
      "command -v python3 >/dev/null 2>&1 || { echo 'termdown: python3 was not found on this host' >&2; exit 127; }; "
      + "exec python3 \"$HOME/.cache/termdown/\(fileName)\" \"$@\""
    return ["sh", "-c", script, "termdown-helper", mode] + arguments
  }

  /// Whether a `list_dir` answer for the install directory has this build's file.
  public static func isInstalled(listDirJSON: Data) -> Bool {
    guard let object = (try? JSONSerialization.jsonObject(with: listDirJSON)) as? [String: Any],
      let entries = object["entries"] as? [[String: Any]]
    else { return false }
    return entries.contains { ($0["name"] as? String) == fileName }
  }

  /// A fresh 0700 directory holding `.cache/termdown/` (both 0700) laid out like the host's install directory:
  /// the helper (0644) when asked, and the token as `run/<id>.token` (0600) inside a 0700 `run/` when one is
  /// given. The caller removes it. The two outer levels exist so that `rex cp` can copy a folder named
  /// `termdown` into `~/.cache/`, or one named `.cache` into `~/` on a host that has no `~/.cache` yet.
  public static func stage(token: String?, id: String, includeHelper: Bool) throws -> URL {
    let manager = FileManager.default
    let root = manager.temporaryDirectory.appendingPathComponent("termdown-stage-\(UUID().uuidString)")
    try manager.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    do {
      let install = stagedInstallDirectory(root)
      for directory in [install.deletingLastPathComponent(), install] {
        try manager.createDirectory(
          at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
      }
      if includeHelper {
        guard
          manager.createFile(
            atPath: install.appendingPathComponent(fileName).path, contents: Data(script.utf8),
            attributes: [.posixPermissions: 0o644])
        else { throw CocoaError(.fileWriteUnknown) }
      }
      if let token {
        let run = install.appendingPathComponent("run")
        try manager.createDirectory(at: run, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        guard
          manager.createFile(
            atPath: run.appendingPathComponent("\(id).token").path, contents: Data(token.utf8),
            attributes: [.posixPermissions: 0o600])
        else { throw CocoaError(.fileWriteUnknown) }
      }
    } catch {
      try? manager.removeItem(at: root)
      throw error
    }
    return root
  }

  /// The staged copy of the install directory, `<staging>/.cache/termdown`.
  public static func stagedInstallDirectory(_ staging: URL) -> URL {
    staging.appendingPathComponent(".cache").appendingPathComponent("termdown")
  }

  /// The `rex` arguments that copy the staged `termdown` folder into the host's `~/.cache/`. `rex cp` puts a
  /// folder copied into an existing directory under its own name and merges it with one already there, so this
  /// creates `~/.cache/termdown` the first time and adds to it later. It fails when `~/.cache` is missing:
  /// `rex cp` does not create a destination that ends in a slash.
  public static func uploadArguments(server: RexServer, staging: URL) -> [String] {
    server.rexArguments(["cp", "-r", stagedInstallDirectory(staging).path, ":~/.cache/"])
  }

  /// The fallback for a host with no `~/.cache`: copy the staged `.cache` folder (0700) into the home directory.
  public static func uploadArgumentsCreatingCache(server: RexServer, staging: URL) -> [String] {
    server.rexArguments(["cp", "-r", stagedInstallDirectory(staging).deletingLastPathComponent().path, ":~/"])
  }

  /// Whether a failed copy into `~/.cache/` says that directory is missing, in `rex cp`'s words (`not found: stat …`
  /// or `… is not a directory`). Any other "not found", such as a session's, is not.
  static func saysCacheIsMissing(_ message: String) -> Bool {
    let lowered = message.lowercased()
    return lowered.contains("is not a directory") || lowered.contains("not found: stat")
  }

  /// Sends what the host lacks: the helper when it is not installed, and the token whenever there is one, so
  /// the token reaches the host even when the helper is already there. Copies nothing when there is nothing
  /// to send. The staging directory is removed on every path; `staged` is told its path before the copy, so a
  /// caller stopped mid-copy can remove it.
  public static func installIfNeeded(
    rex: String, server: RexServer, anchor: String, session: String, runner: ProcessRunning, token: String?,
    id: String, staged: ((URL) -> Void)? = nil
  ) throws {
    let listing = try runner.run(
      rex,
      server.rexArguments([
        "block", "call", "-s", session, "-b", anchor, "list_dir",
        "{\"path\":\"\(remoteDirectory)\",\"prefix\":\"termdown-helper-\",\"files\":true}",
      ]))
    let installed = listing.status == 0 && isInstalled(listDirJSON: listing.stdout)
    guard !installed || token != nil else { return }

    let staging = try stage(token: token, id: id, includeHelper: !installed)
    defer { try? FileManager.default.removeItem(at: staging) }
    staged?(staging)
    var copy = try runner.run(rex, uploadArguments(server: server, staging: staging))
    if copy.status != 0 && saysCacheIsMissing(String(decoding: copy.stderr, as: UTF8.self)) {
      copy = try runner.run(rex, uploadArgumentsCreatingCache(server: server, staging: staging))
    }
    guard copy.status == 0 else {
      let message = String(decoding: copy.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
      let lowered = message.lowercased()
      if lowered.contains("no-fs") || lowered.contains("fs block") {
        throw RemoteHelperError.noFileCopy(server.label)
      }
      throw RemoteHelperError.uploadFailed(server.label, message)
    }
  }

  /// Reads the result of the `check` run: the Python version, or why the host cannot run the helper.
  public static func interpretCheck(status: Int32, output: String, host: String) -> Result<String, RemoteHelperError> {
    switch status {
    case 127:
      return .failure(.pythonMissing(host))
    case 3:
      return .failure(.pythonTooOld(host, versionAfter("Python ", in: output, upTo: ";") ?? "unknown"))
    case 0:
      if let version = versionAfter("python ", in: output, upTo: "\n") { return .success(version) }
      return .failure(.checkFailed(host, firstLine(of: output)))
    default:
      // An interpreter too old to compile the file (a SyntaxError) never reaches the version check.
      if output.contains("SyntaxError") { return .failure(.pythonTooOld(host, "unknown")) }
      return .failure(.checkFailed(host, firstLine(of: output)))
    }
  }

  private static func firstLine(of output: String) -> String {
    let line = output.split(whereSeparator: \.isNewline).lazy
      .map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty }
    return line ?? "no output"
  }

  private static func versionAfter(_ marker: String, in text: String, upTo end: Character) -> String? {
    guard let range = text.range(of: marker) else { return nil }
    let rest = text[range.upperBound...]
    let version = rest.prefix { $0 != end && !$0.isWhitespace }
    return version.isEmpty ? nil : String(version)
  }
}
