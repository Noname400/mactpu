"""Integration check for an installed v3 daemon. Never requests a fan speed."""
from pathlib import Path
import socket
import struct
import subprocess
import sys

if sys.argv[1:] != ['--check']:
    sys.exit('Use --check for the read-only service test. Start hardware modes only in mactpu.app.')

helper = Path('/Library/PrivilegedHelperTools/local.mactpu.turbo')
app = Path('.build/mactpu.app/Contents/MacOS/mactpu')


def output(*args):
    return subprocess.check_output(args, text=True, timeout=8).strip()


def flags():
    state = output(helper, '--probe')
    print(state)
    return state.split(' actual=')[0]


assert helper.read_bytes() == Path('.build/mactpu-turbo').read_bytes(), 'Installed service differs'
assert output(helper, '--protocol') == 'MTP3'
assert output(app, '--turbo-status') == 'helper-ready', 'Signed handshake failed'
before = flags()
# The Python test runner is not the signed GUI. Request only the read-only hello.
with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
    client.settimeout(3)
    client.connect('/var/run/mactpu.sock')
    client.sendall(struct.pack('=i', 0))
    try:
        assert not client.recv(4), 'Unexpected reply to untrusted client'
    except ConnectionResetError:
        pass
assert output(app, '--turbo-status') == 'helper-ready'
after = flags()
assert before.split(' targets=')[0] == after.split(' targets=')[0], 'Hardware mode changed during check'
print('MTP3: signed GUI accepted, unrelated client denied, fan modes unchanged')
