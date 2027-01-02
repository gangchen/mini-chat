#!/usr/bin/env python3
"""Run the phone test against the temporary App Server from Tools/smoke.py."""

import os
from pathlib import Path
import socket
import subprocess
import sys
import time


socket_path, directory = sys.argv[1:]
fixture = Path(directory)
key = fixture / "host_key"
subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", key], check=True)
pin = subprocess.check_output(["ssh-keygen", "-lf", str(key) + ".pub"], text=True).split()[1]

with socket.socket() as listener:
    listener.bind(("127.0.0.1", 0))
    port = listener.getsockname()[1]

configuration = fixture / "sshd_config"
configuration.write_text(
    f"ListenAddress 127.0.0.1\nPort {port}\nHostKey {key}\n"
    f"AuthorizedKeysFile {fixture / 'authorized_keys'}\nPidFile {fixture / 'sshd.pid'}\n"
    "AuthenticationMethods publickey\nUsePAM no\nStrictModes no\nDisableForwarding yes\n"
)
environment = dict(os.environ,
                   MINI_CHAT_SSH_SMOKE_STATE=directory,
                   MINI_CHAT_SSH_SMOKE_PORT=str(port),
                   MINI_CHAT_SSH_SMOKE_SOCKET=socket_path,
                   MINI_CHAT_SSH_SMOKE_PIN=pin)
with (fixture / "sshd.log").open("w+") as log:
    sshd = subprocess.Popen(["/usr/sbin/sshd", "-D", "-e", "-f", configuration], stderr=log)
    try:
        deadline = time.monotonic() + 3
        while True:
            try:
                with socket.create_connection(("127.0.0.1", port), timeout=0.2):
                    break
            except OSError:
                if sshd.poll() is not None or time.monotonic() >= deadline:
                    log.seek(0)
                    raise RuntimeError(log.read())
                time.sleep(0.025)
        result = subprocess.run(
            ["swift", "test", "--package-path", Path(__file__).resolve().parents[1],
             "--disable-xctest", "--skip-build", "--filter", "pinnedSSHStreamsACodexTurn"],
            env=environment, timeout=18,
        )
        if result.returncode:
            log.seek(0)
            print(log.read(), file=sys.stderr)
        raise SystemExit(result.returncode)
    finally:
        if sshd.poll() is None:
            sshd.terminate()
            sshd.wait(timeout=3)
