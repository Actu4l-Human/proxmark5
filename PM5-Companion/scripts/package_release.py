#!/usr/bin/env python3
"""Package only the existing unsigned iOS Release from verify-on-mac.sh."""
import argparse
from contextlib import contextmanager
import fnmatch
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shlex
import shutil
import stat
import struct
import subprocess
import sys
import zipfile


APP = 'Proxmark5.app'
PROJECT = 'Proxmark5.xcodeproj'
PRODUCT = Path('DerivedData-device/Build/Products/Release-iphoneos') / APP
APP_INPUTS = {'version.json', f'{PROJECT}/project.pbxproj',
              f'{PROJECT}/xcshareddata/xcschemes/Proxmark5.xcscheme'}
DIRECTORY_FLAGS = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW


class PackagingError(Exception):
    pass


def require(condition, message):
    if not condition:
        raise PackagingError(message)


def absolute_path(path):
    path = path.absolute()
    require('..' not in path.parts, 'Use paths without parent traversal (..).')
    # macOS exposes these standard directories as system symlinks (including $TMPDIR under /var).
    if len(path.parts) > 1 and path.parts[1] in ('tmp', 'var'):
        alias = Path('/', path.parts[1])
        physical = Path('/private', alias.name)
        if alias.is_symlink() and alias.resolve() == physical:
            return physical.joinpath(*path.parts[2:])
    return path


@contextmanager
def directory(path, base=None):
    """Open every path component without following symlinks."""
    parts = path.parts
    fd = os.dup(base) if base is not None else os.open(parts[0], DIRECTORY_FLAGS)
    try:
        for part in (parts if base is not None else parts[1:]):
            child = os.open(part, DIRECTORY_FLAGS, dir_fd=fd)
            os.close(fd)
            fd = child
        yield fd
    finally:
        os.close(fd)


@contextmanager
def regular_file(path, base):
    with directory(path.parent, base) as parent:
        fd = os.open(path.name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=parent)
    with os.fdopen(fd, 'rb') as stream:
        details = os.fstat(stream.fileno())
        require(stat.S_ISREG(details.st_mode) and details.st_nlink == 1,
                f'Expected a regular input file without hard links: {path}')
        yield stream


def read_metadata(path, base, limit):
    with regular_file(Path(path), base) as stream:
        data = stream.read(limit + 1)
    require(len(data) <= limit, f'Input metadata too large: {path}')
    return data


def sha256(stream):
    digest = hashlib.sha256()
    for block in iter(lambda: stream.read(1024 * 1024), b''):
        digest.update(block)
    return digest.hexdigest()


def device_evidence(report, report_fd):
    checks = read_metadata('checks.tsv', report_fd, 64 * 1024).decode().splitlines()
    require([line for line in checks if line.split('\t')[0] == 'device-build'] == ['device-build\t0'],
            'Verification device-build did not pass; run verify-on-mac.sh again.')
    expected = ['xcodebuild', '-project', PROJECT, '-scheme', 'Proxmark5',
                '-configuration', 'Release', '-sdk', 'iphoneos', '-destination', 'generic/platform=iOS',
                '-derivedDataPath', str(report / 'DerivedData-device'),
                '-resultBundlePath', str(report / 'device-build.xcresult'),
                'CODE_SIGNING_ALLOWED=NO', 'CODE_SIGNING_REQUIRED=NO', 'build']
    command = shlex.split(read_metadata('device-build.command.txt', report_fd, 64 * 1024).decode())
    if len(command) == len(expected):
        for index in (12, 14):
            if Path(command[index]).is_absolute():
                command[index] = str(absolute_path(Path(command[index])))
    require(command == expected, 'Unexpected device-build command; use a Proxmark5 unsigned iOS Release report from verify-on-mac.sh.')
    return json.loads(read_metadata('report.json', report_fd, 16 * 1024 * 1024))


def app_input_hashes(root_fd, report):
    def is_app_input(name):
        return (name in APP_INPUTS or (name.startswith('Proxmark5/')
                and not {'.DS_Store', '__pycache__'}.intersection(Path(name).parts)))

    def collect(folder):
        with directory(folder, root_fd) as fd:
            for name in os.listdir(fd):
                path = folder / name
                if is_app_input(path.as_posix()):
                    details = os.stat(name, dir_fd=fd, follow_symlinks=False)
                    require(not stat.S_ISLNK(details.st_mode), f'Unexpected symlink in app inputs: {path}')
                    if stat.S_ISDIR(details.st_mode):
                        yield from collect(path)
                    else:
                        yield path

    prefix = 'PM5-Companion/'
    recorded = {name[len(prefix):]: digest for name, digest in report['source_sha256'].items()
                if name.startswith(prefix) and is_app_input(name[len(prefix):])}
    current = {}
    for path in sorted([*map(Path, APP_INPUTS), *collect(Path('Proxmark5'))]):
        with regular_file(path, root_fd) as stream:
            current[path.as_posix()] = sha256(stream)
    require(current == recorded, 'The verification report does not match current app inputs; build again before packaging.')
    return current


def release_bundle_identifier(project_data, sdk):
    # Read only project/target Release bundle IDs. No Xcode build, signing lookup or xcconfig execution.
    result = subprocess.run(['/usr/bin/plutil', '-convert', 'json', '-o', '-', '--', '-'],
                            input=project_data, capture_output=True)
    require(result.returncode == 0, 'Cannot parse the Xcode project for the Release bundle identity.')
    project = json.loads(result.stdout)
    objects = project['objects']
    targets = [value for value in objects.values() if value.get('isa') == 'PBXNativeTarget'
               and value.get('name') == 'Proxmark5' and value.get('productType') == 'com.apple.product-type.application']
    require(len(targets) == 1, 'Expected one Proxmark5 application target.')
    identifier = None
    for owner in (objects[project['rootObject']], targets[0]):
        configurations = objects[owner['buildConfigurationList']]['buildConfigurations']
        release = [objects[ref] for ref in configurations if objects[ref].get('name') == 'Release']
        require(len(release) == 1 and 'baseConfigurationReference' not in release[0],
                'Expected one explicit Release configuration in the Xcode project and target.')
        settings = release[0]['buildSettings']
        overrides = []
        for key, value in settings.items():
            if key.startswith('PRODUCT_BUNDLE_IDENTIFIER['):
                match = re.fullmatch(r'PRODUCT_BUNDLE_IDENTIFIER\[sdk=([^\[\]]+)\]', key)
                require(match is not None, 'Unsupported conditional Release bundle identity.')
                if fnmatch.fnmatchcase(sdk, match[1]) or fnmatch.fnmatchcase('iphoneos', match[1]):
                    overrides.append(value)
        require(len(overrides) <= 1, 'Ambiguous SDK-specific Release bundle identity.')
        identifier = overrides[0] if overrides else settings.get('PRODUCT_BUNDLE_IDENTIFIER', identifier)
    require(isinstance(identifier, str) and re.fullmatch(r'[A-Za-z0-9.-]+', identifier),
            'Expected a literal Release bundle identifier in the Xcode project.')
    return identifier


def bundle_identity(app_fd, root_fd):
    version = json.loads(read_metadata('version.json', root_fd, 64 * 1024))
    marketing, build = version['marketing'], version['build']
    require(isinstance(marketing, str) and re.fullmatch(r'[0-9]+\.[0-9]+\.[0-9]+', marketing)
            and isinstance(build, str) and re.fullmatch(r'[0-9]+', build), 'Invalid release version.json.')
    info = plistlib.loads(read_metadata('Info.plist', app_fd, 1024 * 1024))
    for key, expected in {'CFBundleExecutable': 'Proxmark5', 'CFBundlePackageType': 'APPL',
                          'CFBundleSupportedPlatforms': ['iPhoneOS'], 'DTPlatformName': 'iphoneos',
                          'CFBundleShortVersionString': marketing, 'CFBundleVersion': build}.items():
        require(info.get(key) == expected, f'{key} does not match the expected PM5 iOS Release app.')
    sdk, xcode_build = info.get('DTSDKName'), info.get('DTXcodeBuild')
    require(isinstance(sdk, str) and re.fullmatch(r'iphoneos[0-9]+(?:\.[0-9]+){1,2}', sdk),
            'Expected an iPhoneOS SDK in DTSDKName.')
    require(isinstance(xcode_build, str) and re.fullmatch(r'[A-Za-z0-9]{1,32}', xcode_build),
            'Missing or invalid DTXcodeBuild.')
    project = read_metadata(f'{PROJECT}/project.pbxproj', root_fd, 16 * 1024 * 1024)
    identifier = release_bundle_identifier(project, sdk)
    require(info.get('CFBundleIdentifier') == identifier,
            'CFBundleIdentifier does not match the current Proxmark5 Release target.')
    return {'marketing_version': marketing, 'build_version': build, 'bundle_identifier': identifier,
            'configuration': 'Release', 'scheme': 'Proxmark5', 'platform': 'iOS device', 'architecture': 'arm64',
            'sdk': sdk, 'xcode_build': xcode_build, 'signing': 'unsigned'}


def check_unsigned_device_executable(app_fd):
    with regular_file(Path('Proxmark5'), app_fd) as stream:
        details = os.fstat(stream.fileno())
        require(details.st_mode & stat.S_IXUSR, 'The Proxmark5 app executable is not executable.')
        header = stream.read(32)
        error = 'Expected an arm64 iOS-device Mach-O executable.'
        require(len(header) == 32, error)
        magic, cpu, _, kind, count, length, _, _ = struct.unpack('<8I', header)
        require((magic, cpu, kind) == (0xFEEDFACF, 0x0100000C, 2)
                and 8 * count <= length <= 1024 * 1024, error)
        commands = stream.read(length)
        require(len(commands) == length, error)
        platforms = []
        offset = 0
        for _ in range(count):
            require(offset + 8 <= length, error)
            kind, size = struct.unpack_from('<2I', commands, offset)
            require(size >= 8 and size % 8 == 0 and offset + size <= length, error)
            require(kind != 0x1D, 'The executable contains a Mach-O code signature; expected unsigned Release.')
            if kind == 0x32:  # LC_BUILD_VERSION, PLATFORM_IOS == 2 (simulator == 7)
                require(size >= 24, error)
                platforms.append(struct.unpack_from('<I', commands, offset + 8)[0])
            offset += size
        require(offset == length and platforms == [2], error)


def fingerprint(details):
    return (details.st_dev, details.st_ino, details.st_mode, details.st_nlink,
            details.st_size, details.st_mtime_ns, details.st_ctime_ns)


def bundle_entries(folder, app_fd):
    with directory(folder, app_fd) as fd:
        for name in sorted(os.listdir(fd)):
            require('\\' not in name and not any(ord(char) < 32 or ord(char) == 127 for char in name),
                    'Unsafe filename in the app bundle.')
            path = folder / name
            label = name.casefold()
            require(label not in {'_codesignature', 'coderesources', 'sc_info'}
                    and path.suffix.lower() not in {'.mobileprovision', '.provisionprofile', '.entitlements',
                                                    '.p12', '.pfx', '.cer', '.pem', '.key'},
                    f'Unexpected signing or provisioning material: {path}')
            details = os.stat(name, dir_fd=fd, follow_symlinks=False)
            require(not stat.S_ISLNK(details.st_mode), f'Unexpected symlink in the app bundle: {path}')
            if stat.S_ISDIR(details.st_mode):
                require(path.suffix.lower() not in {'.app', '.appex', '.bundle', '.framework', '.xpc'},
                        f'Unexpected nested code bundle: {path}')
                yield from bundle_entries(path, app_fd)
            else:
                require(stat.S_ISREG(details.st_mode) and details.st_nlink == 1,
                        f'Unexpected special or hard-linked file in the app bundle: {path}')
                require(path == Path('Proxmark5') or not (details.st_mode & 0o111 or path.suffix.lower() == '.dylib'),
                        f'Unexpected additional executable in the app bundle: {path}')
                yield path, fingerprint(details)


def archive_bundle(out, app_fd, entries):
    with zipfile.ZipFile(out, 'w') as archive:
        for path, expected in entries:
            entry = zipfile.ZipInfo((Path(APP) / path).as_posix())
            entry.compress_type = zipfile.ZIP_DEFLATED
            entry.create_system = 3  # Unix permissions; timestamp is fixed by ZipInfo.
            entry.external_attr = (stat.S_IFREG | (0o755 if path == Path('Proxmark5') else 0o644)) << 16
            entry.file_size = expected[4]
            with regular_file(path, app_fd) as source, archive.open(entry, 'w') as member:
                require(fingerprint(os.fstat(source.fileno())) == expected, f'App bundle changed while packaging: {path}')
                shutil.copyfileobj(source, member, length=1024 * 1024)
                require(fingerprint(os.fstat(source.fileno())) == expected, f'App bundle changed while packaging: {path}')
    out.seek(0)
    return sha256(out)


def checkout_state(repo):
    env = {key: value for key, value in os.environ.items() if not key.startswith('GIT_')}
    env['GIT_NO_LAZY_FETCH'] = '1'
    def git(*args):
        return subprocess.run(['git', '--no-optional-locks', '-c', 'core.fsmonitor=false', '-C', str(repo), *args],
                              capture_output=True, env=env)

    try:
        prefix = git('rev-parse', '--show-prefix')
        head = git('rev-parse', '--verify', 'HEAD')
        value = head.stdout.strip()
        if prefix.returncode == head.returncode == 0 and not prefix.stdout.strip() and re.fullmatch(rb'[0-9a-f]{40}|[0-9a-f]{64}', value):
            status = git('status', '--porcelain=v1', '-z', '--untracked-files=normal', '--ignore-submodules=none')
            return {'head_at_packaging': value.decode(), 'working_tree_at_packaging':
                    ('unknown' if status.returncode else 'modified' if status.stdout else 'clean')}
    except OSError:
        pass
    return {'head_at_packaging': None, 'working_tree_at_packaging': 'unknown'}


def new_file(name, fd):
    return os.fdopen(os.open(name, os.O_RDWR | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o644, dir_fd=fd), 'w+b')


def package(root, report, output):
    require(not (output == report or report in output.parents), 'Use an output directory outside the verification report.')
    with directory(report) as report_fd, directory(root) as root_fd, directory(PRODUCT, report_fd) as app_fd:
        evidence = device_evidence(report, report_fd)
        inputs = app_input_hashes(root_fd, evidence)
        entries = list(bundle_entries(Path('.'), app_fd))
        present = {path for path, _ in entries}
        for resource in ('Info.plist', 'Proxmark5', 'Assets.car', 'PrivacyInfo.xcprivacy'):
            require(Path(resource) in present, f'Incomplete Release app: missing {resource}.')
        identity = bundle_identity(app_fd, root_fd)
        check_unsigned_device_executable(app_fd)
        version, build = identity['marketing_version'], identity['build_version']
        artifact = f'PM5-Companion-{version}-{build}-unsigned.app.zip'
        provenance = checkout_state(root.parent)

        with directory(output.parent) as output_parent:
            try:
                os.mkdir(output.name, mode=0o755, dir_fd=output_parent)
            except FileExistsError:
                raise PackagingError('Output already exists; choose a new output directory.') from None
            try:
                with directory(Path(output.name), output_parent) as out_fd:
                    with new_file(artifact, out_fd) as out:
                        digest = archive_bundle(out, app_fd, entries)
                    manifest = {
                        'schema_version': 1,
                        'product': 'PM5 Companion',
                        'app': identity,
                        'artifact': {'file': artifact, 'sha256': digest},
                        'provenance': {
                            **provenance,
                            'app_input_sha256': inputs,
                            'caveat': ('Current app input hashes matched the post-build verification snapshot. '
                                       'Neither that snapshot nor packaging-time Git state attests to the binary’s source commit. '
                                       'Xcode outputs from different builds or toolchains need not be byte-identical.'),
                        },
                        'verification': {
                            'device_release_build_reported_passed': True,
                            'tests_attested': False,
                            'physical_hardware_verified': False,
                            'scope': 'Packaging checked identity, device architecture/platform and absence of signing. No signing, installation, test execution, hardware validation or publishing was performed.',
                        },
                    }
                    content = (json.dumps(manifest, indent=2, sort_keys=True) + '\n').encode()
                    with new_file('manifest.json', out_fd) as out:
                        out.write(content)
                    with new_file('SHA256SUMS', out_fd) as out:
                        out.write(f'{digest}  {artifact}\n{hashlib.sha256(content).hexdigest()}  manifest.json\n'.encode())
            except (PackagingError, OSError, ValueError, zipfile.LargeZipFile) as error:
                # Never recursively clean an argument-controlled directory, even after a failed packaging attempt.
                raise PackagingError(f'{error} Incomplete output was left untouched; use a new output directory to retry.') from error


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter, epilog='''
From the repository root, after generating the current Xcode project:
  work=$(mktemp -d "${TMPDIR:-/tmp}/pm5-release.XXXXXXXX")
  report="$work/verification"
  new_dir="$work/release"
  bash PM5-Companion/scripts/verify-on-mac.sh "$report"
  bash PM5-Companion/scripts/package-release.sh --verification-dir "$report" --output "$new_dir"
  (cd "$new_dir" && shasum -a 256 -c SHA256SUMS)
The report must contain a successful device-build; packaging does not certify the other checks.
Packaging is offline and does not build, sign, install, test or publish the app.
''')
    parser.add_argument('--verification-dir', required=True, type=Path, help='report directory from verify-on-mac.sh')
    parser.add_argument('--output', required=True, type=Path, help='new output directory; its parent must exist')
    args = parser.parse_args()
    try:
        require(sys.platform == 'darwin', 'Release packaging requires macOS.')
        root = Path(__file__).resolve().parents[1]
        package(root, absolute_path(args.verification_dir), absolute_path(args.output))
    except (PackagingError, OSError, ValueError, KeyError, TypeError, AttributeError, plistlib.InvalidFileException) as error:
        parser.exit(1, f'package-release: {error}\n')
    print(f'Unsigned iOS Release packaged in {args.output}; no app installation or testing was performed.')


if __name__ == '__main__':
    main()
