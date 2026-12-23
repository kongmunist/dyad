#!/usr/bin/env python3
"""Install the built Dyad.app as a per-user LaunchAgent.

launchd keeps the recorder alive (KeepAlive=True), so Quit / Cmd-Q restarts it.
To stop it cleanly:
  launchctl bootout gui/$(id -u)/com.dyad.app
"""
from __future__ import annotations

import argparse
import json
import os
import plistlib
import shutil
import subprocess
import tempfile
import zipfile
from pathlib import Path


def resolve_data_dir() -> Path:
    override = os.environ.get('DYAD_DATA_DIR', '').strip()
    if override:
        return Path(override).expanduser()
    app_support = Path.home() / 'Library/Application Support'
    dyad_dir = app_support / 'Dyad'
    if dyad_dir.exists() or dyad_dir.is_symlink():
        return dyad_dir
    legacy_dir = app_support / 'ActivityTracker'
    if legacy_dir.exists() or legacy_dir.is_symlink():
        return legacy_dir
    return dyad_dir


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--repo', type=Path, default=Path(__file__).resolve().parents[1])
    parser.add_argument('--bundle-id', default=os.environ.get('BUNDLE_ID', 'com.dyad.app'))
    parser.add_argument('--app-dest', type=Path, default=Path('/Applications/Dyad.app'))
    args = parser.parse_args()

    os.umask(0o077)
    data = resolve_data_dir()
    runtime = data / 'runtime'
    runtime.mkdir(parents=True, exist_ok=True)
    agents = Path.home() / 'Library/LaunchAgents'
    agents.mkdir(parents=True, exist_ok=True)

    app = args.app_dest
    source = args.repo / 'dist/Dyad.app'
    if not source.exists():
        parser.error(f'Build the app first (missing {source})')

    domain = f'gui/{os.getuid()}'
    app_label = args.bundle_id
    app_plist = agents / f'{app_label}.plist'
    if app_plist.exists():
        subprocess.run(['launchctl', 'bootout', domain, str(app_plist)], capture_output=True)

    with tempfile.TemporaryDirectory(prefix='.dyad-install-', dir=app.parent) as temp:
        staged = Path(temp) / app.name
        shutil.copytree(source, staged)
        subprocess.run(['codesign', '--verify', '--strict', str(staged)], check=True)
        if app.exists():
            archive = runtime / 'previous-app.zip'
            pending = runtime / 'previous-app.pending.zip'
            subprocess.run(['ditto', '-c', '-k', '--sequesterRsrc', '--keepParent', str(app), str(pending)], check=True)
            with zipfile.ZipFile(pending) as check:
                if check.testzip() is not None:
                    raise RuntimeError('App rollback archive failed verification')
            pending.replace(archive)
            shutil.rmtree(app)
        staged.rename(app)

    app_job = dict(
        Label=app_label,
        ProgramArguments=[str(app / 'Contents/MacOS/Dyad')],
        RunAtLoad=True,
        KeepAlive=True,
        ThrottleInterval=10,
        ProcessType='Interactive',
        StandardErrorPath=str(runtime / 'recorder.stderr.log'),
        StandardOutPath=str(runtime / 'recorder.stdout.log'),
    )
    app_plist.write_bytes(plistlib.dumps(app_job))
    subprocess.run(['launchctl', 'bootstrap', domain, str(app_plist)], check=True)
    print(json.dumps(dict(app=str(app), data_dir=str(data), launch_agent=str(app_plist))))


if __name__ == '__main__':
    main()
