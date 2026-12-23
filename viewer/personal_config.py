"""Canonical data-directory resolution and optional local personal.json loader for Dyad."""
from __future__ import annotations

import json
import os
from pathlib import Path
from typing import Any


def resolve_data_dir() -> Path:
    override = os.environ.get('DYAD_DATA_DIR', '').strip()
    if override:
        return Path(override).expanduser()
    app_support = Path.home() / 'Library' / 'Application Support'
    dyad_dir = app_support / 'Dyad'
    if dyad_dir.exists() or dyad_dir.is_symlink():
        return dyad_dir
    legacy_dir = app_support / 'ActivityTracker'
    if legacy_dir.exists() or legacy_dir.is_symlink():
        return legacy_dir
    return dyad_dir


def personal_config_path(data_dir: Path | None = None) -> Path | None:
    override = os.environ.get('DYAD_PERSONAL_CONFIG', '').strip()
    if override:
        if override.lower() == 'none':
            return None
        p = Path(override).expanduser()
        return p if p.is_file() else None
    base = data_dir or resolve_data_dir()
    candidate = base / 'personal.json'
    if candidate.is_file():
        return candidate
    xdg = Path.home() / '.config' / 'dyad' / 'personal.json'
    if xdg.is_file():
        return xdg
    return None


def load_personal_config(data_dir: Path | None = None) -> dict[str, Any]:
    path = personal_config_path(data_dir)
    if path is None:
        return {}
    try:
        raw = json.loads(path.read_text(encoding='utf-8'))
        return raw if isinstance(raw, dict) else {}
    except Exception:
        return {}
