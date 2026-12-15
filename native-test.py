"""Launch the built app with real telemetry and render every native panel."""
from pathlib import Path
import os
import plistlib
import subprocess
import tempfile
import xml.etree.ElementTree as ET

bundle = Path(os.environ.get('MACTPU_TEST_APP', '.build/mactpu.app'))
binary = bundle / 'Contents/MacOS/mactpu'
assert binary.is_file(), 'missing native application'
info = plistlib.loads((bundle / 'Contents/Info.plist').read_bytes())
minimum = info['LSMinimumSystemVersion']
assert info.get('LSUIElement') is True, 'mactpu must run without a Dock icon'
assert info.get('CFBundleIconFile') == 'AppIcon.icns', 'Missing app icon'
resources = bundle / 'Contents/Resources'
with tempfile.TemporaryDirectory() as folder:
    icons = Path(folder) / 'AppIcon.iconset'
    subprocess.run(['iconutil', '-c', 'iconset', str(resources / 'AppIcon.icns'), '-o', str(icons)], check=True)
    for size in (16, 32, 128, 256, 512, 18):
        for scale, suffix in [(1, ''), (2, '@2x')]:
            png = (resources / f'FanTemplate{suffix}.png' if size == 18 else
                   icons / f'icon_{size}x{size}{suffix}.png')
            header = png.read_bytes()[:26]
            assert header[16:24] == (size * scale).to_bytes(4, 'big') * 2, png
            assert header[25] in (4, 6), png
print('App icon and menu template: 1x/2x OK')
for executable in (binary, Path('.build/mactpu'), Path('.build/mactpu-turbo')):
    load = subprocess.check_output(['xcrun', 'vtool', '-show-build', str(executable)], text=True)
    targets = [line.split()[1] for line in load.splitlines() if line.strip().startswith('minos ')]
    assert targets and set(targets) == {minimum}, (executable, targets, minimum)
print('GUI, CLI, helper minimum macOS:', minimum)
subprocess.run(['codesign', '--verify', '--strict', str(bundle)], check=True)
def check_signature(target, identifier):
    details = subprocess.check_output(['codesign', '-dv', '--verbose=4', str(target)], stderr=subprocess.STDOUT, text=True)
    assert 'Identifier=' + identifier + '\n' in details
    assert '(runtime)' in details, 'Hardened Runtime missing'
    assert 'Signature=adhoc' not in details, 'Team signature missing'
    team = next(line for line in details.splitlines() if line.startswith('TeamIdentifier='))
    assert 'not set' not in team
    subprocess.run(['codesign', '--verify', '--strict', str(target)], check=True)
    return team

team = check_signature(bundle, 'local.mactpu.monitor')
assert check_signature('.build/mactpu-turbo', 'local.mactpu.turbo') == team
print('Signed GUI and service: same team, Hardened Runtime')
libs = subprocess.check_output(['otool', '-L', str(binary)], text=True)
assert 'SwiftUI.framework' in libs and 'WebKit.framework' not in libs
pkg = bundle / 'Contents/Resources/mactpu-turbo.pkg'
assert pkg.is_file(), 'Turbo installer missing from the app'
with tempfile.TemporaryDirectory() as folder:
    root = Path(folder) / 'expanded'
    subprocess.run(['/usr/sbin/pkgutil', '--expand-full', str(pkg), str(root)], check=True)
    info = ET.parse(root / 'PackageInfo').getroot()
    assert info.get('install-location') == '/Library/PrivilegedHelperTools'
    bom = subprocess.check_output(['lsbom', str(root / 'Bom')], text=True).splitlines()
    assert bom[0].split() == ['.', '41755', '0/0'], bom[0]
    assert any(row.split()[:3] == ['./local.mactpu.turbo', '100755', '0/0'] for row in bom)
    payload = root / 'Payload'
    assert [p.name for p in payload.iterdir()] == ['local.mactpu.turbo']
    helper = payload / 'local.mactpu.turbo'
    assert helper.read_bytes() == Path('.build/mactpu-turbo').read_bytes()
    assert helper.stat().st_mode & 0o7777 == 0o755
    assert info.get('version') == '3.0'
    assert (root / 'Scripts/preinstall').read_bytes() == Path('installer/preinstall').read_bytes()
    assert (root / 'Scripts/postinstall').read_bytes() == Path('installer/postinstall').read_bytes()
    removal = bundle / 'Contents/Resources/mactpu-remove.pkg'
    uninstall = Path(folder) / 'remove'
    subprocess.run(['/usr/sbin/pkgutil', '--expand-full', str(removal), str(uninstall)], check=True)
    assert (uninstall / 'Scripts/preinstall').read_bytes() == Path('installer/preinstall').read_bytes()
    assert (uninstall / 'Scripts/postinstall').read_bytes() == Path('uninstaller/postinstall').read_bytes()
    assert not (uninstall / 'Payload').exists()
assert subprocess.check_output(['.build/mactpu-turbo', '--protocol'], text=True).strip() == 'MTP3'
status = subprocess.check_output([str(binary), '--turbo-status'], text=True, timeout=5).strip()
assert status in ('installer-ready', 'helper-ready'), status
if not Path('/var/run/mactpu.sock').exists():
    assert status == 'installer-ready'
print('Turbo: verified installer payload and UI state:', status)
result = subprocess.run([str(binary), '--smoke-ui'], text=True, capture_output=True, timeout=25)
assert result.returncode == 0 and 'native-panels=7 samples=2' in result.stdout, (result.stdout, result.stderr)
assert 'diagnostics=ok notifications=off' in result.stdout
assert 'shutdown=idle,release,timeout window=off' in result.stdout, 'Missing shutdown checks'
assert 'writes=false' in result.stdout and 'history=temperature,rpm' in result.stdout
print(result.stdout.strip())
