"""Run the exact payload's component tests without sockets or child processes."""
from pathlib import Path
import os
import sys
import unittest


def guard(event, args):
    if event in {"socket.connect", "socket.bind", "socket.sendto", "socket.sendmsg",
                 "socket.getaddrinfo", "socket.gethostbyname", "socket.gethostbyaddr",
                 "socket.getnameinfo", "subprocess.Popen", "os.system", "os.exec", "os.spawn"}:
        print("Unexpected external I/O prevented in unit test: " + event, file=sys.stderr, flush=True)
        os._exit(86)


sys.addaudithook(guard)
payload = Path(sys.argv[1]).resolve()
sys.path.insert(0, str(payload))
suite = unittest.defaultTestLoader.discover(str(payload / "api_pool/tests"))
sys.exit(0 if unittest.TextTestRunner(verbosity=1).run(suite).wasSuccessful() else 1)
