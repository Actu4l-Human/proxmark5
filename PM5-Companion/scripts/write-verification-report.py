#!/usr/bin/env python3
"""Write a machine-readable evidence manifest from verify-on-mac.sh checks."""
from datetime import datetime, timezone
import hashlib
import json
from pathlib import Path
import platform
import sys

root = Path(__file__).resolve().parents[1]
repo_root = root.parent
report_dir = Path(sys.argv[1]).resolve()
checks = []
for line in (report_dir / 'checks.tsv').read_text().splitlines():
    name, code = line.split('\t')
    checks.append({'name': name, 'exit_code': int(code), 'status': 'passed' if code == '0' else 'failed',
                   'command_file': f'{name}.command.txt', 'log_file': f'{name}.log'})
inputs = set()
for folder in ('Proxmark5', 'Tests', 'Proxmark5.xcodeproj', 'scripts'):
    inputs.update(path for path in (root / folder).rglob('*') if path.is_file() and '__pycache__' not in path.parts)
inputs.update(root / name for name in ('Package.swift', 'generate_xcode_project.py', 'version.json'))
inputs.add(repo_root / '.github/workflows/ios-ci.yml')
report = {
    'generated_at_utc': datetime.now(timezone.utc).isoformat(),
    'host': platform.platform(),
    'checks': checks,
    'physical_hardware_verified': False,
    'result_bundles': sorted(path.name for path in report_dir.glob('*.xcresult')),
    'simulator_udid': (report_dir / 'simulator-selection.log').read_text().strip() if (report_dir / 'simulator-selection.log').exists() else None,
    'scope': 'Core and macOS view-model tests, Python project and packaging tests, unsigned iOS simulator Debug and device Release builds, and isolated iPhone simulator app and UI tests. No physical BLE/Wi-Fi/RF tests.',
    'source_sha256': {str(path.relative_to(repo_root)): hashlib.sha256(path.read_bytes()).hexdigest() for path in sorted(inputs)},
}
(report_dir / 'report.json').write_text(json.dumps(report, indent=2) + '\n')
