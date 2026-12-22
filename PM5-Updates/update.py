#!/usr/bin/env python3
"""Fetch, build and explicitly apply official PM5/BWM firmware over USB."""
import argparse
from datetime import date
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import plistlib
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parent
# Sources, state and downloads may live outside this checkout, so a git worktree can
# reuse what another checkout prepared.
DATA = Path(os.environ.get('PM5_UPDATES_HOME') or ROOT).resolve()
REPOS = {'pm5': 'RfidResearchGroup/proxmark3', 'bwm': 'RfidResearchGroup/Proxmark5_BWM_esp32'}
PROXMARK_USB_IDS = {(0x9AC4, 0x4B8F), (0x2D2D, 0x504D)}
# mkversion.sh runs `git describe`; this makes it emit the 9-digit abbreviation official
# builds carry, the only form the iPhone app accepts for BWM updates.
BUILD_ENV = {'GIT_CONFIG_COUNT': '1', 'GIT_CONFIG_KEY_0': 'core.abbrev', 'GIT_CONFIG_VALUE_0': '9'}
# The fields tools/mkversion.sh writes to version_pm3.c, and the suffix the firmware's
# FormatVersionInformation appends for each "clean" value.
VERSION_INFORMATION = re.compile(
    r'g_version_information = \{\s*VERSION_INFORMATION_MAGIC,\s*\d+,\s*\d+,\s*(\d+),\s*"([^"]*)",\s*"([^"]*)",\s*"([^"]*)"')
VERSION_SUFFIX = {'0': '-unclean', '2': '-suspect'}
CANONICAL_OS_LABEL = re.compile(r'Iceman/master/v[\w.]+-\d+-g([0-9a-f]{9})')
UPSTREAM = ROOT / 'upstream.json'
APP_REVIEW_HINT = ("The iPhone app does not list this OS commit as reviewed, so it will not offer BWM updates "
                   "on it. After reviewing it, add it to app_reviewed_os in PM5-Updates/upstream.json and to "
                   "PM5Capabilities.reviewedRevisions.")
BUNDLED_BWM = Path('client/resources/proxmark5_ble_wifi_module.bin')
BUNDLED_FPGA = Path('client/resources/fpga_pm5.bin')
WIRELESS_OS = Path('state/wireless/fullimage.elf')
ESP_IDF_REFERENCE = 'v5.5.2'
PREPARE = {'pm5': 'build-pm5', 'bwm': 'bundled-bwm'}
STATUS_HINTS = {
    'not-fetched': 'Run ./update.py fetch.',
    'not-prepared': 'Run ./update.py {prepare}.',
    'dirty-source': 'Preserve or resolve the local changes in sources/{target}, then run ./update.py fetch and {prepare}.',
    'stale-source': 'Sources changed since preparation; run ./update.py {prepare}.',
    'image-missing': 'Run ./update.py {prepare}.',
    'image-changed': 'The image changed since preparation; run ./update.py {prepare}.',
}


def run(*args, cwd=None, capture=False, env=None, echo=True):
    if echo:
        print('+', shlex.join(str(arg) for arg in args), flush=True)
    result = subprocess.run([str(arg) for arg in args], cwd=cwd, check=True, text=True,
                            stdout=subprocess.PIPE if capture else None,
                            env={**os.environ, **env} if env else None)
    return result.stdout.strip() if capture else None


def load_usb():
    """Load pm5usb.py on demand: it needs termios, which other platforms lack."""
    spec = importlib.util.spec_from_file_location('pm5usb', ROOT / 'pm5usb.py')
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def source(target):
    return DATA / 'sources' / target


def revision(target, echo=True):
    return run('git', 'rev-parse', 'HEAD', cwd=source(target), capture=True, echo=echo)


def local_changes(target):
    return run('git', 'status', '--porcelain', '--untracked-files=normal', cwd=source(target), capture=True, echo=False)


def clean(target):
    if not (source(target) / '.git').exists():
        raise ValueError(f'{target} sources are missing. Run ./update.py fetch first.')
    if local_changes(target):
        raise ValueError(f'{target} checkout has local changes; preserve or resolve them before continuing.')


def sha256(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def bwm_image_version(path):
    """The version string of the ESP application descriptor, bytes 48-80 of the image."""
    with path.open('rb') as file:
        version = file.read(80)[48:]
    return version.split(b'\0', 1)[0].decode('utf-8', errors='replace')


def version_line(path):
    """What the device's OS/Bootrom line says for a generated version_pm3.c."""
    match = VERSION_INFORMATION.search(path.read_text())
    if not match:
        raise ValueError(f'No generated version information in {path}.')
    clean, label, built, sha = match.groups()
    return f'{label}{VERSION_SUFFIX.get(clean, "")} {built} {sha}'


def os_label(os_line):
    """The version label of a `<label> <date> <time> <hash>` OS line."""
    return os_line.rsplit(' ', 3)[0]


def os_label_canonical(label, commit):
    """True when the label is Iceman/master/v<tag>-<n>-g<commit's first 9 digits>."""
    match = CANONICAL_OS_LABEL.fullmatch(label.removesuffix('-suspect'))
    return match is not None and match[1] == commit[:9]


def app_reviewed_tokens(path=UPSTREAM):
    try:
        tokens = json.loads(path.read_text())['app_reviewed_os']
    except (OSError, ValueError, KeyError, TypeError):
        return None
    if isinstance(tokens, list) and all(isinstance(t, str) and re.fullmatch('[0-9a-f]+', t) for t in tokens):
        return tokens
    return None


def upstream_manifest():
    try:
        data = json.loads(UPSTREAM.read_text())
        for target in REPOS:
            if not re.fullmatch('[0-9a-f]{40}', data[target]['commit']):
                raise ValueError
        return data
    except (OSError, ValueError, KeyError, TypeError) as error:
        raise ValueError('PM5-Updates/upstream.json is missing or malformed.') from error


def app_reviews_label(label, tokens):
    """Whether the app's gate accepts this OS label; None when the app's list is unknown."""
    if tokens is None:
        return None
    match = re.search(r'-g([0-9a-f]+)(?:-|$)', label)
    return match is not None and match[1] in tokens


def validate_bwm(path):
    size = path.stat().st_size
    with path.open('rb') as file:
        header = file.read(288)
    if not 288 <= size <= 4 * 1024 * 1024:
        raise ValueError('BWM image must be an ESP32-C2 application image, 288 bytes to 4 MiB.')
    if header[0] != 0xE9 or int.from_bytes(header[12:14], 'little') != 0x000C:
        raise ValueError('Expected ESP32-C2 application image (magic E9, chip 000C).')
    if header[32:36] != bytes.fromhex('3254cdab'):
        raise ValueError('Missing ESP application descriptor; do not use an all-in-one/bootloader image.')


def validate_record(path, record, commit):
    if record['commit'] != commit or record['sha256'] != sha256(path):
        raise ValueError('Source or image changed since preparation. Build/download again before flashing.')


def sha512_sidecar(image):
    return image.with_name(image.name.removesuffix('.bin') + '.sha512.txt')


def check_sha512(image):
    sidecar = sha512_sidecar(image)
    if not sidecar.is_file():
        raise ValueError(f'Missing {sidecar.name}; the client refuses an image without it.')
    tokens = sidecar.read_text(errors='replace').split(maxsplit=1)
    content = image.read_bytes()
    if not tokens or tokens[0].lower() != hashlib.sha512(content).hexdigest():
        raise ValueError(f'{sidecar.name} does not match {image.name}.')
    return content


def record(target, image, origin=None, **details):
    state = DATA / 'state'
    state.mkdir(parents=True, exist_ok=True)
    origin = origin or target
    data = {'origin': origin, 'commit': revision(origin), 'image': os.path.relpath(image, DATA),
            'sha256': sha256(image), **details}
    temporary = state / f'{target}.tmp'
    temporary.write_text(json.dumps(data, indent=2) + '\n')
    temporary.replace(state / f'{target}.json')


def fetch(reviewed=False):
    manifest = upstream_manifest() if reviewed else None
    (DATA / 'sources').mkdir(parents=True, exist_ok=True)
    for target, repo in REPOS.items():
        commit = manifest[target]['commit'] if reviewed else 'origin/master'
        directory = source(target)
        url = f'https://github.com/{repo}.git'
        if not directory.exists():
            # A full clone keeps the tags git describe needs for a 9-digit OS label. It gets its
            # final name last, so an interrupted download never looks like a checkout.
            partial = directory.with_name(f'{target}.partial')
            shutil.rmtree(partial, ignore_errors=True)
            run('git', 'clone', '--progress', '--branch', 'master', '--single-branch', url, partial)
            if reviewed:
                run('git', 'checkout', '-B', 'master', commit, cwd=partial)
            partial.rename(directory)
        else:
            origin = run('git', 'remote', 'get-url', 'origin', cwd=directory, capture=True)
            if origin != url:
                raise ValueError(f'Unexpected origin for {target}: {origin}')
            clean(target)
            branch = run('git', 'branch', '--show-current', cwd=directory, capture=True)
            if branch != 'master':
                raise ValueError(f'{target} must be on master to fetch updates.')
            shallow = run('git', 'rev-parse', '--is-shallow-repository', cwd=directory, capture=True)
            run('git', 'fetch', *(['--unshallow'] if shallow == 'true' else []), '--tags', 'origin', 'master',
                cwd=directory)
            run('git', 'merge', '--ff-only', commit, cwd=directory)
        head = revision(target)
        if reviewed and head != commit:
            raise ValueError(f'{target} checkout is at {head[:9]}, past the reviewed commit {commit[:9]}; '
                             'fetch --reviewed never moves a checkout backwards.')
        print(f'{target}: {head}')


def reviewed_ahead(target, commit, head):
    try:
        counts = run('git', 'rev-list', '--left-right', '--count', f'{commit}...{head}',
                     cwd=source(target), capture=True, echo=False)
    except subprocess.CalledProcessError as error:
        raise ValueError(f'Reviewed commit {commit} is not in sources/{target}. Run ./update.py fetch.') from error
    behind, ahead = map(int, counts.split())
    if behind and ahead:
        raise ValueError(f'{target} checkout has diverged from the reviewed commit. Resolve the history before recording.')
    if behind:
        raise ValueError(f'{target} checkout is behind the reviewed commit. Run ./update.py fetch --reviewed.')
    return ahead


def rehash_manifest(manifest, record):
    if record:
        manifest['reviewed'] = date.today().isoformat()
    for target in REPOS:
        entry = manifest[target]
        if record:
            head = revision(target, echo=False)
            reviewed_ahead(target, entry['commit'], head)
            entry['commit'] = head
        for item in entry['sources']:
            obj = f"{entry['commit']}:{item['path']}"
            try:
                raw = subprocess.check_output(['git', 'show', obj], cwd=source(target), stderr=subprocess.PIPE)
            except subprocess.CalledProcessError as error:
                raise ValueError(f'Missing {obj} in sources/{target}.') from error
            item.update(sha256=hashlib.sha256(raw).hexdigest(), size_bytes=len(raw))
    temporary = UPSTREAM.with_suffix('.tmp')
    temporary.write_text(json.dumps(manifest, indent=2) + '\n')
    temporary.replace(UPSTREAM)


def checkout_drift(target, entry):
    directory = source(target)
    commit = entry['commit']
    paths = [item['path'] for item in entry['sources']]
    head = revision(target, echo=False)
    ahead = reviewed_ahead(target, commit, head)
    diff = run('git', 'diff', '--numstat', '--no-renames', commit, head, '--', *paths,
               cwd=directory, capture=True, echo=False)
    counts = {}
    for row in diff.splitlines():
        added, deleted, path = row.split('\t', 2)
        counts[path] = (int(added), int(deleted)) if added != '-' else (None, None)
    files = []
    for path in paths:
        exists = subprocess.run(['git', 'cat-file', '-e', f'{head}:{path}'], cwd=directory,
                                stderr=subprocess.DEVNULL).returncode == 0
        state = 'missing' if not exists else 'changed' if path in counts else 'unchanged'
        added, deleted = counts.get(path, (0, 0))
        files.append(dict(path=path, state=state, added=added, deleted=deleted))
    return dict(reviewed_commit=commit, head=head, commits_ahead=ahead, files=files)


def drift(as_json=False, remote=False, rehash=False, record=False):
    manifest = upstream_manifest()
    if rehash or record:
        rehash_manifest(manifest, record)
        if not (remote or as_json):
            return
    report = {}
    for target, repo in REPOS.items():
        if not (source(target) / '.git').exists():
            raise ValueError(f'{target} sources are missing. Run ./update.py fetch first.')
        info = report[target] = checkout_drift(target, manifest[target])
        if remote:
            info['upstream_master'] = run('git', 'ls-remote', '--exit-code', f'https://github.com/{repo}.git',
                                          'refs/heads/master', capture=True, echo=False).split()[0]
        if not as_json:
            print(f"{target}: reviewed {info['reviewed_commit'][:9]} ({manifest['reviewed']}), "
                  f"checkout {info['head'][:9]}, {info['commits_ahead']} commits ahead")
            for item in info['files']:
                detail = ''
                if item['state'] == 'changed':
                    detail = ' (binary)' if item['added'] is None else f" (+{item['added']} -{item['deleted']})"
                print(f"  {item['state']:<9} {item['path']}{detail}")
            if remote:
                sha = info['upstream_master']
                note = 'same as checkout' if sha == info['head'] else 'checkout is behind'
                print(f'  upstream master: {sha[:9]} ({note})')
    if as_json:
        print(json.dumps(report, indent=2))
    if any(item['state'] != 'unchanged' for info in report.values() for item in info['files']):
        raise ValueError('Audited upstream files changed. Review them against PM5-Companion/PROTOCOL_AUDIT.md, '
                         'then run ./update.py drift --record.')


def build_pm5(base_only, jobs):
    clean('pm5')
    settings = ['PLATFORM=PM5', f'PLATFORM_EXTRAS={"" if base_only else "BWM"}']
    manifest = DATA / 'state' / 'pm5.json'
    manifest.unlink(missing_ok=True)
    (DATA / WIRELESS_OS).unlink(missing_ok=True)
    run('make', *settings, 'clean', cwd=source('pm5'), env=BUILD_ENV)
    run('make', f'-j{jobs}', *settings, cwd=source('pm5'), env=BUILD_ENV)
    image = source('pm5') / 'armsrc/obj/fullimage.elf'
    boot = source('pm5') / 'bootrom/obj/bootrom.elf'
    os_line = version_line(source('pm5') / 'armsrc/version_pm3.c')
    label = os_label(os_line)
    canonical = os_label_canonical(label, revision('pm5'))
    if not canonical:
        print(f'Warning: OS label "{label}" is not the tagged 9-digit form; '
              'the iPhone app will not offer BWM updates on this build.')
    elif app_reviews_label(label, app_reviewed_tokens()) is False:
        print(f'Warning: OS label "{label}" is well formed but its commit is not on the iPhone app\'s '
              'reviewed list; the app will not offer BWM updates on this build until that list is extended.')
    record('pm5', image, bwm_enabled=not base_only, bootrom_sha256=sha256(boot),
           client_sha256=sha256(source('pm5') / 'client/proxmark3'),
           os_line=os_line, bootrom_line=version_line(source('pm5') / 'bootrom/version_pm3.c'),
           os_label_canonical=canonical)


def bundled_bwm():
    clean('pm5')
    (DATA / 'state' / 'bwm.json').unlink(missing_ok=True)
    image = source('pm5') / BUNDLED_BWM
    if not image.is_file():
        raise ValueError('This proxmark3 checkout bundles no BWM image. Run ./update.py fetch, or use download-bwm / build-bwm.')
    validate_bwm(image)
    check_sha512(image)
    record('bwm', image, origin='pm5', method='bundled with proxmark3')


def build_bwm():
    clean('bwm')
    (DATA / 'state' / 'bwm.json').unlink(missing_ok=True)
    run('idf.py', 'set-target', 'esp32c2', cwd=source('bwm'))
    run('idf.py', 'build', cwd=source('bwm'))
    image = source('bwm') / 'build/proxmark5_ble_wifi_module.bin'
    validate_bwm(image)
    check_sha512(image)
    record('bwm', image, method='local ESP-IDF build')


def download_bwm():
    if gh_login() != 'ok':
        raise ValueError('GitHub CLI is not logged in (gh auth login -h github.com). '
                         'The bundled image needs no login: ./update.py bundled-bwm.')
    clean('bwm')
    commit = revision('bwm')
    repo = REPOS['bwm']
    runs = json.loads(run('gh', 'api',
        f'repos/{repo}/actions/workflows/esp-idf-build.yml/runs?branch=master&status=success&head_sha={commit}&per_page=1', capture=True))['workflow_runs']
    if not runs:
        raise ValueError('No successful upstream BWM build for the fetched commit. Try later or use build-bwm.')
    selected = runs[0]
    destination = DATA / 'downloads' / commit
    destination.parent.mkdir(parents=True, exist_ok=True)
    # Download into a temporary folder so failed downloads cannot replace a prepared image.
    with tempfile.TemporaryDirectory(dir=destination.parent) as temporary:
        run('gh', 'run', 'download', str(selected['id']), '--repo', repo,
            '--name', 'proxmark5_bwm_master', '--dir', temporary)
        image = Path(temporary) / 'proxmark5_ble_wifi_module.bin'
        validate_bwm(image)
        check_sha512(image)
        destination.mkdir(exist_ok=True)
        for path in (image, sha512_sidecar(image)):
            shutil.copyfile(path, destination / path.name)
    record('bwm', destination / 'proxmark5_ble_wifi_module.bin', method='GitHub Actions',
           run_id=selected['id'], run_url=selected['html_url'])


def prepare(base_only, bwm_source, jobs):
    """Bring every image to `ready`; nothing is flashed."""
    if jobs < 1:
        raise ValueError('--jobs must be positive.')
    missing = missing_tools(require_gh=bwm_source == 'ci', require_idf=bwm_source == 'local')
    if missing:
        raise ValueError('Install missing tools using the README before preparing firmware.')
    fetch()
    build_pm5(base_only, jobs)
    if not base_only:
        {'bundled': bundled_bwm, 'ci': download_bwm, 'local': build_bwm}[bwm_source]()
    print_status()


def read_record(target):
    manifest = DATA / 'state' / f'{target}.json'
    data = json.loads(manifest.read_text()) if manifest.is_file() else {}
    # Both default preparation commands use proxmark3. Older records predate bundled BWM.
    return data, data.get('origin', target) if data else 'pm5'


def prepared(target):
    data, origin = read_record(target)
    clean(origin)
    if not data:
        raise ValueError(f'No prepared {target} image. Run ./update.py {PREPARE[target]}.')
    if target == 'pm5' and 'os_line' not in data:
        raise ValueError('Prepared PM5 record predates this updater. Run build-pm5 again.')
    image = DATA / data['image']
    validate_record(image, data, revision(origin))
    return data, image


def export_os():
    """Keep the USB ELF intact; bind wireless eligibility to the recorded image digest."""
    data, image = prepared('pm5')
    if data.get('bwm_enabled') is not True:
        raise ValueError('Wireless updates require a BWM-enabled build. Run ./update.py build-pm5 without --base-only.')
    destination = DATA / WIRELESS_OS
    destination.parent.mkdir(parents=True, exist_ok=True)
    temporary = destination.with_suffix('.tmp')
    with image.open('rb') as src, temporary.open('wb') as out:
        shutil.copyfileobj(src, out)
        out.write(b'PM5-BWM-OS-v1\0')
        out.write(bytes.fromhex(data['sha256']))
    temporary.replace(destination)
    print(f"Copy to Companion: {destination}\nOS SHA-256: {data['sha256']}")


def inspect_target(target):
    """How far a target is from a flashable image; a missing piece is a state, never an exception."""
    info = {'state': None, 'recorded_commit': None, 'source_commit': None, 'image': None}
    data, origin = read_record(target)
    image = DATA / data['image'] if data else None
    if data:
        info.update(recorded_commit=data['commit'], image=str(image))
    info['origin'] = origin
    if not (source(origin) / '.git').exists():
        info['state'] = 'not-fetched'
    else:
        info['source_commit'] = revision(origin, echo=False)
        if not data:
            info['state'] = 'not-prepared'
        elif local_changes(origin):
            info['state'] = 'dirty-source'
        elif data['commit'] != info['source_commit']:
            info['state'] = 'stale-source'
        elif not image.is_file():
            info['state'] = 'image-missing'
        elif sha256(image) != data['sha256']:
            info['state'] = 'image-changed'
        else:
            info['state'] = 'ready'
            info['sha256'] = data['sha256']
    if target == 'pm5':
        info.update({key: data.get(key) for key in ('os_line', 'bwm_enabled', 'os_label_canonical')})
        # Computed now, not recorded: the app's reviewed list can change after the build.
        info['app_reviewed'] = (app_reviews_label(os_label(data['os_line']), app_reviewed_tokens())
                                if data.get('os_line') else None)
    else:
        info['method'] = data.get('method')
        info['image_version'] = bwm_image_version(image) if image is not None and image.is_file() else None
    return info


def print_status():
    for target in REPOS:
        info = inspect_target(target)
        print(f"{target}: {info['state']}")
        for key, value in info.items():
            if key != 'state' and value is not None:
                print(f'  {key}: {value}')
        if info['state'] != 'ready':
            print('  ' + STATUS_HINTS[info['state']].format(target=info['origin'], prepare=PREPARE[target]))
        elif info.get('app_reviewed') is False:
            print('  ' + APP_REVIEW_HINT)


def client():
    data, _ = prepared('pm5')
    path = source('pm5') / 'client/proxmark3'
    if sha256(path) != data['client_sha256']:
        raise ValueError('Client changed since the PM5 build; rebuild first.')
    return path


def battery_charge(status):
    """The BWM charge in percent, or None when the module reported no usable gauge."""
    battery = status['battery']
    if battery is None or not battery['present'] or not battery['gauge_ok']:
        return None
    return battery['charge_percent']


def bwm_preflight(port, image, allow_low_battery, *, skip_current=False):
    """Check the current link, skipping battery requirements only when apply won't write."""
    status = load_usb().query(port)
    capabilities = status['capabilities_v13']
    if not (capabilities and capabilities['is_pm5']):
        raise ValueError('Connected device did not report PM5 capabilities v13.')
    if not capabilities['has_bwm']:
        raise ValueError('The running PM5 OS was built without BWM support, so the module cannot be reached. '
                         'This does not show the module is absent. Run flash-pm5 with a BWM-enabled build first.')
    if not status['bwm_version']:
        raise ValueError(f'The BWM did not report a running version '
                         f'({status["bwm_version_error"] or "empty reply"}). '
                         'A nonresponsive module cannot be updated over this link.')
    image_version = bwm_image_version(image)
    if skip_current and bwm_matches(status['bwm_version'], image_version):
        print(f"BWM already runs {status['bwm_version']}; not flashed.")
        return None
    charge = battery_charge(status)
    if charge is None or charge < 50:
        if not allow_low_battery:
            raise ValueError(f'BWM battery is {charge or 0}% (or unreadable); upstream recommends at least 50%. '
                             'Charge it, or pass --allow-low-battery.')
    print(f'Running BWM: {status["bwm_version"]}')
    print(f'Image version: {image_version}')
    print('BWM battery: ' + ('unreadable' if charge is None
                             else f'{charge}%' + (' (below the upstream 50% recommendation)' if charge < 50 else '')))
    return status


def bwm_matches(running, image_version):
    # cmdbwm.c:bwm_ver_tag also accepts the hash at the end of a git describe string.
    return running == image_version or (len(image_version) > len(running) + 2
                                        and image_version.endswith('-g' + running))


def verify(port, device=None):
    """Verify a fresh USB report, either from reboot polling or from a standalone query."""
    data, _ = prepared('pm5')
    if device is None:
        device = load_usb().query(port)
    capabilities = device['capabilities_v13']
    expected = 'supported' if data['bwm_enabled'] else 'not supported'
    if capabilities is None:
        capability_check = ('capabilities', 'FAIL', f'device sent no capabilities v13 '
                             f'(version {device["capabilities_version"]}), prepared with BWM {expected}')
    else:
        described = (f'v13, PM5 {capabilities["is_pm5"]}, '
                     f'BWM {"supported" if capabilities["has_bwm"] else "not supported"}')
        matched = capabilities['is_pm5'] and capabilities['has_bwm'] == data['bwm_enabled']
        capability_check = ('capabilities', 'PASS' if matched else 'FAIL',
                            f'device {described}, prepared with BWM {expected}')
    bwm = inspect_target('bwm')
    running = device['bwm_version']
    if bwm['state'] != 'ready':
        bwm_check = ('bwm-version', 'SKIP', f'BWM image is {bwm["state"]}')
    elif not (capabilities and capabilities['has_bwm']):
        bwm_check = ('bwm-version', 'SKIP', 'device does not report BWM support')
    elif not running:
        bwm_check = ('bwm-version', 'SKIP',
                     f'BWM did not report a running version ({device["bwm_version_error"] or "empty reply"})')
    else:
        image_version = bwm['image_version']
        matches = bwm_matches(running, image_version)
        bwm_check = ('bwm-version', 'PASS' if matches else 'SKIP',
                     f'running {running}, image {image_version}' + ('' if matches else '; not the prepared image'))
    checks = [('ping', 'PASS' if device['nonce_ping_verified'] else 'FAIL', 'nonce echoed'),
              ('pm5-os', 'PASS' if device['os_line'] == data['os_line'] else 'FAIL',
               f'device "{device["os_line"]}", prepared "{data["os_line"]}"'),
              capability_check, bwm_check]
    for name, state, detail in checks:
        print(f'{state} {name}: {detail}')
    charge = battery_charge(device)
    print(f'INFO bootrom: {device["bootrom_line"] or "not reported"}')
    print(f'INFO battery: {"unreadable" if charge is None else f"{charge}%"}')
    if device['os_line'] and app_reviews_label(os_label(device['os_line']), app_reviewed_tokens()) is False:
        print(f'INFO app-bwm-update: {APP_REVIEW_HINT}')
    if any(state == 'FAIL' for _, state, _ in checks):
        raise ValueError('Device does not match the prepared firmware.')
    print('A matching version report is not proof of installed image bytes.')


def require_pm5_command_tree():
    src = source('pm5') / 'client/src'
    if ('"pm5 bwm upgrade"' not in (src / 'cmdbwm.c').read_text(errors='replace') or
            '--no-bwm' not in (src / 'proxmark3.c').read_text(errors='replace')):
        raise ValueError('The fetched proxmark3 checkout predates `pm5 bwm upgrade` and --no-bwm. '
                         'Run ./update.py fetch, then build-pm5.')


def flash_command(command, executable, port, image, delay=0, no_fpga=False):
    invocation = [str(executable), '--port', port]
    if command in ('flash-bwm', 'flash-fpga'):
        # The desktop client parses this as a command string, not shell argv.
        if any(char in str(image) for char in ('"', "'", ';', '\n', '\r')) or len(os.fsencode(image)) >= 1000:
            raise ValueError('Image path is too long or contains unsupported client command characters.')
        component = command.removeprefix('flash-')
        return invocation + ['-c', f'pm5 {component} upgrade -f "{image}"' + (f' --delay {delay}' if delay else '')]
    if command == 'flash-bootrom':
        flags = ['--unlock-bootloader', '--no-fpga', '--no-bwm']
    else:
        flags = ['--no-bwm'] + (['--no-fpga'] if no_fpga else [])
    return invocation + ['--flash', *flags, '--image', str(image)]


def gh_login():
    if not shutil.which('gh'):
        return 'missing'
    result = subprocess.run(['gh', 'auth', 'status', '--hostname', 'github.com'],
                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    return 'ok' if result.returncode == 0 else 'invalid'


def idf_version():
    if not shutil.which('idf.py'):
        return None
    result = subprocess.run(['idf.py', '--version'], text=True, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    return result.stdout.strip() if result.returncode == 0 else None


def missing_tools(require_gh=False, require_idf=False):
    """Print each required tool and return the ones not on PATH."""
    tools = ['git', 'make', 'cc', 'pkg-config', 'arm-none-eabi-gcc'] + (['gh'] if require_gh else [])
    missing = []
    for tool in tools:
        found = shutil.which(tool)
        print(f'{tool}: {found or "MISSING"}')
        if not found:
            missing.append(tool)
    if require_idf:
        found = shutil.which('idf.py')
        print(f'idf.py: {found or "MISSING"}')
        if not found:
            missing.append('idf.py')
    return missing


def usb_port(value):
    if value == 'auto':
        return value
    if not value.startswith(('/dev/cu.usbmodem', '/dev/tty.usbmodem', '/dev/ttyACM')):
        raise argparse.ArgumentTypeError('Use the PM5 USB port, e.g. /dev/cu.usbmodemXXXX or /dev/ttyACM0.')
    return value


def macos_ports(tree):
    ports = set()

    def visit(node, identity=None):
        if 'idVendor' in node or 'idProduct' in node:
            identity = (node.get('idVendor'), node.get('idProduct'))
        if identity in PROXMARK_USB_IDS:
            port = node.get('IOCalloutDevice') or node.get('IODialinDevice')
            if port and port.startswith(('/dev/cu.usbmodem', '/dev/tty.usbmodem')):
                ports.add(port)
        for child in node.get('IORegistryEntryChildren', []):
            visit(child, identity)

    for node in tree:
        visit(node)
    return sorted(ports)


def linux_ports(sysfs=Path('/sys/class/tty')):
    ports = []
    for tty in sorted(sysfs.glob('ttyACM*')):
        try:
            # The tty's device link points to the interface, one level below the USB IDs.
            usb = (tty / 'device').resolve(strict=True).parent
            identity = (int((usb / 'idVendor').read_text().strip(), 16),
                        int((usb / 'idProduct').read_text().strip(), 16))
        except (OSError, ValueError):
            continue
        if identity in PROXMARK_USB_IDS:
            ports.append(f'/dev/{tty.name}')
    return ports


def detect_ports():
    if sys.platform.startswith('linux'):
        return linux_ports()
    if sys.platform == 'darwin':
        result = subprocess.run(['/usr/sbin/ioreg', '-r', '-c', 'IOUSBHostDevice', '-l', '-a'],
                                check=True, stdout=subprocess.PIPE)
        try:
            return macos_ports(plistlib.loads(result.stdout))
        except plistlib.InvalidFileException as error:
            raise ValueError('Could not read USB registry; specify --port explicitly.') from error
    raise ValueError('Automatic USB detection supports macOS and Linux. Specify --port explicitly.')


def resolve_port(port):
    if port and port != 'auto':
        return usb_port(port)
    ports = detect_ports()
    if not ports:
        raise ValueError('No Proxmark USB serial port detected. Connect the PM5 or specify --port explicitly.')
    if len(ports) > 1:
        raise ValueError('Multiple Proxmark USB ports detected: ' + ', '.join(ports)
                         + '. Disconnect extra devices or select one with --port.')
    print(f'Auto-detected USB port: {ports[0]}', file=sys.stderr, flush=True)
    return ports[0]


def wait_for_device(timeout=60, *, expected_bwm=None):
    import termios  # Only the USB commands need the POSIX serial module.

    deadline = time.monotonic() + timeout
    last_version = None
    while time.monotonic() < deadline:
        ports = detect_ports()
        if len(ports) == 1:
            try:
                status = load_usb().query(ports[0])
            except (OSError, ValueError, termios.error):
                pass  # USB may disappear during reset, including during terminal cleanup.
            else:
                running = status['bwm_version']
                if expected_bwm is None or (running and bwm_matches(running, expected_bwm)):
                    return ports[0], status
                # The old module can still answer while its restart is pending.
                last_version = running or last_version
        time.sleep(1)
    if expected_bwm is not None:
        raise ValueError(f'BWM reports {last_version or "no version"}; expected {expected_bwm}. '
                         'Reconnect USB and run ./update.py verify before retrying.')
    raise ValueError(f'No PM5 answered within {timeout} s. Reconnect USB and run ./update.py verify.')


def fpga_image_usercode(image):
    # cmdfpga.c uses the last complete usercode command in the final 64 bytes.
    trailer = check_sha512(image)[-64:]
    index = trailer[:-4].rfind(b'\x0a\0\0\0')
    if index < 0:
        raise ValueError(f'No FPGA usercode in {image.name}.')
    return int.from_bytes(trailer[index + 4:index + 8], 'big')


def running_fpga_usercode(status):
    match = re.search(r'^[ \t]*Usercode\.\.\.[ \t]+0x([0-9A-Fa-f]{8})\s*$', status['version_text'], re.MULTILINE)
    return int(match[1], 16) if match else None


def run_bwm_upgrade(command, *, verify_after_reset):
    try:
        run(*command, cwd=source('pm5'))
    except subprocess.CalledProcessError as error:
        # Only pm5 bwm upgrade returns PM3_ETIMEOUT (-4 as a POSIX exit status)
        # for a missing END acknowledgement after requesting a hardware reset.
        if error.returncode != 252:
            raise
        if not verify_after_reset:
            raise ValueError('BWM finalization unconfirmed. Reconnect USB and run ./update.py verify before retrying.') from error
        print('BWM finalization unconfirmed. Checking the running version after reset; not uploading again.')


def confirm_flash(yes):
    if yes:
        return
    try:
        answer = input('Type FLASH to proceed: ')
    except EOFError:
        answer = None
    if answer != 'FLASH':
        raise ValueError('Cancelled; no firmware written.')


def apply(port, yes, dry_run, no_fpga, allow_low_battery):
    executable = client()
    require_pm5_command_tree()
    pm5_data, pm5_image = prepared('pm5')
    bwm = inspect_target('bwm')
    with_bwm = pm5_data['bwm_enabled'] and bwm['state'] == 'ready'
    print(f"PM5 image: {pm5_image}\nSHA-256: {pm5_data['sha256']}")
    # Never let --flash reopen the original port for a second stage: a reboot can renumber it.
    os_command = flash_command('flash-pm5', executable, port, pm5_image, no_fpga=True)
    if not no_fpga:
        fpga = source('pm5') / BUNDLED_FPGA
        usercode = fpga_image_usercode(fpga)
        fpga_command = flash_command('flash-fpga', executable, port, fpga)
        print(f'FPGA image: {fpga} (0x{usercode:08X}); upgrade if different or unknown (--no-fpga skips it).')
    if with_bwm:
        selected, image = prepared('bwm')
        validate_bwm(image)
        check_sha512(image)
        bwm_command = flash_command('flash-bwm', executable, port, image)
        print(f"BWM image: {image} ({bwm['image_version']})")
    else:
        reason = 'PM5 built without BWM' if not pm5_data['bwm_enabled'] else 'BWM image is ' + bwm['state']
        print(f'BWM: skipped ({reason})')
    if dry_run:
        print(f'Dry run: would execute: {shlex.join(os_command)}')
        if not no_fpga:
            print(f'Dry run: would execute if needed after port detection: {shlex.join(fpga_command)}')
        if with_bwm:
            print(f'Dry run: would execute if needed: {shlex.join(bwm_command)}')
        return
    # Even an explicit initial port can change when the PM5 reboots. Do not start
    # an installation we already know cannot be verified automatically.
    try:
        ports = detect_ports()
    except ValueError as error:
        raise ValueError('apply requires automatic USB detection after reboot on macOS or Linux. Use the individual flash commands instead.') from error
    # IORegistry prefers the callout name even when the user selected its dial-in alias.
    callout = port.replace('/dev/tty.', '/dev/cu.', 1)
    if len(ports) != 1 or ports[0] not in (port, callout):
        raise ValueError('apply requires exactly one detected Proxmark on the selected port. Check ./update.py ports.')
    confirm_flash(yes)
    run(*os_command, cwd=source('pm5'))
    port, status = wait_for_device()
    verify(port, status)
    if not no_fpga:
        if running_fpga_usercode(status) != usercode:
            run(*flash_command('flash-fpga', executable, port, fpga), cwd=source('pm5'))
            status = load_usb().query(port)
            if running_fpga_usercode(status) != usercode:
                raise ValueError(f'FPGA usercode does not match 0x{usercode:08X} after upgrade. Check ./update.py device.')
        print(f'PASS FPGA usercode: 0x{usercode:08X}')
    if not with_bwm:
        return
    current, image = prepared('bwm')
    if current != selected:
        raise ValueError('The selected BWM image changed during the OS update. Run ./update.py verify.')
    check_sha512(image)
    if bwm_preflight(port, image, allow_low_battery, skip_current=True) is None:
        return
    run_bwm_upgrade(flash_command('flash-bwm', executable, port, image), verify_after_reset=True)
    port, status = wait_for_device(expected_bwm=bwm['image_version'])
    verify(port, status)


def describe_error(error):
    if isinstance(error, KeyError):
        return f'A saved record is missing the field {error}. Run ./update.py status, then prepare the image again.'
    return str(error)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest='command', required=True)
    fetching = commands.add_parser('fetch', help='Clone/fast-forward both official master branches; no flashing')
    fetching.add_argument('--reviewed', action='store_true',
                          help='Stop at the commits recorded in upstream.json instead of the newest master')
    audit = commands.add_parser('drift', help='Compare audited sources with upstream.json')
    audit.add_argument('--json', action='store_true')
    audit.add_argument('--remote', action='store_true', help='Also query upstream master')
    action = audit.add_mutually_exclusive_group()
    action.add_argument('--rehash', action='store_true', help='Refresh file hashes at the reviewed commits')
    action.add_argument('--record', action='store_true', help='Record checkout commits as reviewed and refresh file hashes')
    jobs = min(os.cpu_count() or 2, 8)
    pm5 = commands.add_parser('build-pm5', help='Build PM5 with BWM support by default')
    pm5.add_argument('--base-only', action='store_true', help='Build for PM5 without the add-on')
    pm5.add_argument('--jobs', type=int, default=jobs)
    commands.add_parser('export-os', help='Export the prepared BWM-enabled OS for a wireless Companion update')
    commands.add_parser('bundled-bwm', help='Use the BWM image bundled in the fetched proxmark3 checkout (default; no GitHub login)')
    commands.add_parser('download-bwm', help='Download official CI application image matching fetched source (requires gh login)')
    commands.add_parser('build-bwm', help='Build BWM locally (reference: exported ESP-IDF v5.5.2 environment)')
    all_images = commands.add_parser('prepare', help='Fetch, build PM5 and obtain the BWM image; nothing is flashed')
    options = all_images.add_mutually_exclusive_group()
    options.add_argument('--base-only', action='store_true', help='Prepare the PM5 image only')
    options.add_argument('--local-bwm', dest='bwm_source', action='store_const', const='local', help='Build the BWM image locally')
    options.add_argument('--ci-bwm', dest='bwm_source', action='store_const', const='ci', help='Download the official CI image')
    all_images.set_defaults(bwm_source='bundled')
    all_images.add_argument('--jobs', type=int, default=jobs)
    status = commands.add_parser('status', help='Report how ready each firmware image is; no hardware access')
    status.add_argument('--json', action='store_true', help='Print the report as JSON')
    commands.add_parser('doctor', help='Check required tools without installing anything')
    commands.add_parser('ports', help='List detected Proxmark USB serial ports (macOS and Linux)')
    for name in ('flash-pm5', 'flash-bootrom', 'flash-bwm', 'apply', 'verify', 'device'):
        command = commands.add_parser(name)
        command.add_argument('--port', type=usb_port, help='USB serial port (default: auto-detect on macOS and Linux)')
        if name.startswith('flash-') or name == 'apply':
            command.add_argument('--yes', action='store_true', help='Apply the prepared firmware without a prompt')
            command.add_argument('--dry-run', action='store_true',
                                help='Validate everything and show the client command without prompting or writing')
        if name in ('flash-pm5', 'apply'):
            command.add_argument('--no-fpga', action='store_true',
                                help='Do not let the client upgrade the FPGA after the OS flash')
        if name == 'flash-bwm':
            command.add_argument('--delay', type=int, default=0, help='Per-chunk pacing in ms (upstream default 0)')
        if name in ('flash-bwm', 'apply'):
            command.add_argument('--allow-low-battery', action='store_true',
                                help='Proceed below the upstream 50%% BWM charge recommendation')
    args = parser.parse_args()
    if args.command == 'fetch':
        fetch(args.reviewed)
    elif args.command == 'drift':
        drift(args.json, args.remote, args.rehash, args.record)
    elif args.command == 'build-pm5':
        if args.jobs < 1:
            raise ValueError('--jobs must be positive.')
        build_pm5(args.base_only, args.jobs)
    elif args.command == 'export-os':
        export_os()
    elif args.command == 'prepare':
        prepare(args.base_only, args.bwm_source, args.jobs)
    elif args.command == 'bundled-bwm':
        bundled_bwm()
    elif args.command == 'build-bwm':
        build_bwm()
    elif args.command == 'download-bwm':
        download_bwm()
    elif args.command == 'status':
        if args.json:
            print(json.dumps({target: inspect_target(target) for target in REPOS}, indent=2))
        else:
            print_status()
    elif args.command == 'doctor':
        missing = missing_tools()
        login = {'ok': 'ok', 'invalid': 'INVALID — run: gh auth login -h github.com', 'missing': 'gh not installed'}
        print(f'gh login (download-bwm only): {login[gh_login()]}')
        version = idf_version()
        note = f' — reference build uses {ESP_IDF_REFERENCE}' if version and ESP_IDF_REFERENCE not in version else ''
        print(f'idf.py (build-bwm only): {version or "not on PATH"}{note}')
        if missing:
            raise ValueError('Install missing tools using the README before preparing firmware.')
    elif args.command == 'ports':
        ports = detect_ports()
        print('\n'.join(ports) if ports else 'No Proxmark USB serial ports detected.')
    else:
        args.port = resolve_port(args.port)
        if args.command == 'device':
            print(json.dumps(load_usb().query(args.port), indent=2))
            return
        if args.command == 'verify':
            verify(args.port)
            return
        if args.command == 'apply':
            apply(args.port, args.yes, args.dry_run, args.no_fpga, args.allow_low_battery)
            return
        executable = client()
        require_pm5_command_tree()
        data, image = prepared('bwm' if args.command == 'flash-bwm' else 'pm5')
        if args.command == 'flash-bwm':
            pm5_data, _ = prepared('pm5')
            if not pm5_data['bwm_enabled']:
                raise ValueError('Rebuild PM5 with BWM support before updating the module.')
            validate_bwm(image)
            check_sha512(image)
            if args.delay < 0:
                raise ValueError('--delay cannot be negative.')
            bwm_preflight(args.port, image, args.allow_low_battery)
        elif args.command == 'flash-bootrom':
            image = source('pm5') / 'bootrom/obj/bootrom.elf'
            if sha256(image) != data['bootrom_sha256']:
                raise ValueError('Bootrom changed since build; rebuild first.')
        command = flash_command(args.command, executable, args.port, image,
                                delay=getattr(args, 'delay', 0), no_fpga=getattr(args, 'no_fpga', False))
        print(f'Apply {args.command} to {args.port}\nImage: {image}\nSHA-256: {sha256(image)}', flush=True)
        if args.dry_run:
            print(f'Dry run: would execute: {shlex.join(command)}')
            return
        if args.command == 'flash-pm5' and not args.no_fpga:
            print('After the OS flash the client also upgrades the FPGA when it differs from '
                  'client/resources/fpga_pm5.bin (--no-fpga skips it). The BWM is only changed by flash-bwm.')
        confirm_flash(args.yes)
        if args.command == 'flash-bwm':
            run_bwm_upgrade(command, verify_after_reset=False)
        else:
            run(*command, cwd=source('pm5'))
        print('Client finished. Reconnect USB if required, then run verify and inspect the reported versions.')


if __name__ == '__main__':
    try:
        main()
    except (ValueError, OSError, subprocess.CalledProcessError, KeyError) as error:
        print(f'Error: {describe_error(error)}', file=sys.stderr)
        sys.exit(1)
    except KeyboardInterrupt:
        print('Interrupted.', file=sys.stderr)
        sys.exit(130)
