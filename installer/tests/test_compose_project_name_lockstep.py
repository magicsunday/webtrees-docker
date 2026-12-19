"""Lockstep guard for the installer and standalone launcher project names."""

from __future__ import annotations

import os
import re
import subprocess
from pathlib import Path

import pytest

from webtrees_installer.flow import _COMPOSE_PROJECT_NAME_RE, _compose_project_name
from webtrees_installer.prereq import PrereqError

_NORMALISATION_BLOCK = re.compile(
    r'^if \[ -n "\$\{COMPOSE_PROJECT_NAME:-\}" \]; then\n'
    r".*?^export COMPOSE_PROJECT_NAME$",
    re.MULTILINE | re.DOTALL,
)


@pytest.mark.parametrize(
    ("name", "expected"),
    [
        ("My.WebTrees_2-3", "mywebtrees_2-3"),
        ("_Tree", "_tree"),
        ("-Tree", "-tree"),
        ("Some\u00a0Trees", "sometrees"),
        ("...\u00a0", None),
    ],
)
def test_launcher_and_installer_project_names_match(
    validated_repo_root: Path,
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    name: str,
    expected: str | None,
) -> None:
    """Run the actual launcher blocks without invoking Docker or the network."""
    work_dir = tmp_path / name
    work_dir.mkdir()

    for from_override in (False, True):
        # Distinct cwd/override values prove the override takes precedence.
        cwd = tmp_path if from_override else work_dir
        if from_override:
            monkeypatch.setenv("COMPOSE_PROJECT_NAME", name)
        else:
            monkeypatch.delenv("COMPOSE_PROJECT_NAME", raising=False)

        if expected is None:
            with pytest.raises(PrereqError, match="empty after normalisation"):
                _compose_project_name(cwd)
        else:
            assert _compose_project_name(cwd) == expected

        for launcher in ("install", "switch", "upgrade"):
            source = (validated_repo_root / launcher).read_text(encoding="utf-8")
            # An upgrade launcher with no Compose project has nothing to
            # compare. Install and switch must always agree.
            if launcher == "upgrade" and "COMPOSE_PROJECT_NAME" not in source:
                continue
            block = _NORMALISATION_BLOCK.search(source)
            assert block is not None, f"{launcher}: normalization block not found"
            result = subprocess.run(
                ["bash", "-euo", "pipefail", "-c",
                 block[0] + '\nprintf "%s\\n" "$COMPOSE_PROJECT_NAME"'],
                cwd=cwd,
                env={**os.environ, "LC_ALL": "C"},
                text=True,
                capture_output=True,
                timeout=5,
                check=False,
            )
            if expected is None:
                assert result.returncode == 1, (launcher, result)
                assert "empty after normalisation" in result.stderr, (launcher, result)
            else:
                assert result.returncode == 0, (launcher, result)
                assert result.stdout == expected + "\n", (launcher, result)

    if expected is not None and expected.startswith(("_", "-")):
        # --reuse-volumes takes an existing Compose name verbatim; its
        # validation is intentionally stricter than these derivations.
        assert _COMPOSE_PROJECT_NAME_RE.fullmatch(expected) is None
