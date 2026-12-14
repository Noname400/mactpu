import json
import os
import pty
import select
import subprocess
import time

binary = '.build/mactpu'
report = json.loads(subprocess.check_output([binary, '--json']))
assert report['profile'] == 'smart' and report['hardwareWrites'] is False
assert subprocess.run([binary, '--mode', 'auto'], capture_output=True).returncode == 2
assert 'thermal' in report and 'fans' in report
assert subprocess.run([binary, '--invalid'], capture_output=True).returncode == 2
master, slave = pty.openpty()
proc = subprocess.Popen([binary], stdin=slave, stdout=slave, stderr=slave)
os.close(slave)

def expect(text):
    pending = b''
    deadline = time.monotonic() + 5
    while time.monotonic() < deadline:
        if select.select([master], [], [], 0.2)[0]:
            pending += os.read(master, 8192)
            if text.encode() in pending:
                return
    raise AssertionError((text, pending.decode(errors='replace')))

try:
    expect('Режим: Умный')
    for key, title in [('2', 'Тихий'), ('3', 'Выключено'), ('1', 'Умный')]:
        os.write(master, (key + '\n').encode())
        expect('Режим: ' + title)
    os.write(master, b'q\n')
    assert proc.wait(timeout=5) == 0
finally:
    if proc.poll() is None:
        proc.kill()
        proc.wait()
    os.close(master)
print('CLI JSON and three TUI profile transitions passed')
