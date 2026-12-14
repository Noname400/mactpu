"""Launch the built app with real telemetry and render every native panel."""
from pathlib import Path
import subprocess

bundle = Path('.build/mactpu.app')
binary = bundle / 'Contents/MacOS/mactpu'
assert binary.is_file(), 'missing native application'
subprocess.run(['codesign', '--verify', '--strict', str(bundle)], check=True)
libs = subprocess.check_output(['otool', '-L', str(binary)], text=True)
assert 'SwiftUI.framework' in libs and 'WebKit.framework' not in libs
result = subprocess.run([str(binary), '--smoke-ui'], text=True, capture_output=True, timeout=25)
assert result.returncode == 0 and 'native-panels=5 samples=2' in result.stdout, (result.stdout, result.stderr)
print(result.stdout.strip())
