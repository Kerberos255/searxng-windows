"""Hosted QA only: before serving, restrict both native processes to their QA loopback peer."""
import os
from pathlib import Path
import socket
import sys
import threading

QA_ROOT = os.environ.get("SEARXNG_QA_ROOT")
if QA_ROOT and sys.argv:
    root = Path(QA_ROOT).resolve()
    here = Path(sys.argv[0]).resolve()
    roles = {
        root / "searxng/searx/webapp.py": (8888, 8890, "web"),
        root / "api_pool/app.py": (8890, 8888, "broker"),
    }
    if here in roles:
        def configure():
            port, peer, role = roles[here]
            pair = threading.local()
            socketpair = socket.socketpair

            def deny():
                os._exit(86)

            def ipv4(value):
                if isinstance(value, tuple) and len(value) == 2 and value[0] in ("127.0.0.1", b"127.0.0.1"):
                    return value[1] if isinstance(value[1], int) else None
                return None

            def wakeup_pair(*args, **kwargs):
                if getattr(pair, "active", False):
                    deny()
                pair.active = True
                pair.server = None
                try:
                    return socketpair(*args, **kwargs)
                finally:
                    pair.server = None
                    pair.active = False

            def audit(event, args):
                if event == "socket.bind":
                    p = ipv4(args[1])
                    if p == 0 and getattr(pair, "active", False) and pair.server is None:
                        pair.server = args[0]
                    elif p != port:
                        deny()
                elif event == "socket.connect":
                    p = ipv4(args[1])
                    own = getattr(pair, "server", None)
                    if p != peer and (p is None or p <= 0 or p in (8888, 8890)
                                      or own is None or ipv4(own.getsockname()) != p):
                        deny()
                elif event == "socket.getaddrinfo" and ipv4(args[:2]) not in (port, peer):
                    deny()
                elif event in {"socket.sendto", "socket.sendmsg", "socket.gethostbyname",
                               "socket.gethostbyaddr", "socket.getnameinfo", "subprocess.Popen",
                               "os.system", "os.exec", "os.spawn"}:
                    deny()
            sys.addaudithook(audit)
            socket.socketpair = wakeup_pair
            socket.getfqdn = lambda host="": "127.0.0.1"
            from curl_cffi import AsyncCurl, AsyncSession, Curl, Session

            def no_curl(*args, **kwargs):
                deny()

            AsyncCurl.add_handle = AsyncSession.request = Curl.perform = Session.request = no_curl
            (root / ("qa-guard-" + role + "-" + str(os.getpid()))).touch(exist_ok=False)

        try:
            configure()
        except BaseException:
            # sitecustomize failures are otherwise soft failures.
            os._exit(86)
