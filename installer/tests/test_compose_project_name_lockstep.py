"""The project name of the launchers, of the installer and of Docker Compose.

The launchers run as single files, so each holds its own copy of the rule.
The secrets volume carries the project name. A derivation that differs from
the one of Docker Compose seeds a volume the stack never mounts.
"""

from __future__ import annotations

import re
import subprocess
from pathlib import Path

import pytest

from webtrees_installer._byod_validate import _COMPOSE_PROJECT_NAME_RE
from webtrees_installer._volumes import _compose_project_name
from webtrees_installer.prereq import PrereqError

_DERIVATION_BLOCK = re.compile(
    r"^COMPOSE_PROJECT_NAME=.*?^export COMPOSE_PROJECT_NAME$",
    re.MULTILINE | re.DOTALL,
)

# Folder names with the project name that Docker Compose gives them: case,
# stripped characters, and a leading underscore or hyphen.
_DERIVED_NAMES = [
    pytest.param("webtrees", "webtrees", id="unchanged"),
    pytest.param("My.WebTrees_2-3", "mywebtrees_2-3", id="case-and-dot"),
    pytest.param("Some\u00a0Trees", "sometrees", id="no-break-space"),
    pytest.param("_Tree", "tree", id="leading-underscore"),
    pytest.param("-Tree", "tree", id="leading-hyphen"),
    pytest.param("._-_Tree_-", "tree_-", id="leading-mix"),
]

# Folder names that leave nothing: stripped characters alone, and leading
# characters alone.
_EMPTY_NAMES = [
    pytest.param("...\u00a0", id="only-stripped-characters"),
    pytest.param("_-_", id="only-underscores-and-hyphens"),
]


@pytest.fixture(params=["folder", "variable"])
def project_dir(
    request: pytest.FixtureRequest,
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    name: str,
) -> Path:
    """Give the name once as the folder and once as the variable.

    With the variable the folder has another name, so a derivation that
    ignores the variable fails.
    """
    if request.param == "variable":
        monkeypatch.setenv("COMPOSE_PROJECT_NAME", name)
        return tmp_path

    monkeypatch.delenv("COMPOSE_PROJECT_NAME", raising=False)
    folder = tmp_path / name
    folder.mkdir()
    return folder


def _run_launcher_derivation(
    repo_root: Path, launcher: str, cwd: Path,
) -> subprocess.CompletedProcess[str]:
    """Run the derivation of a launcher and print the exported name."""
    block = _DERIVATION_BLOCK.search((repo_root / launcher).read_text(encoding="utf-8"))
    assert block is not None, f"{launcher}: derivation of the project name not found"

    return subprocess.run(
        ["bash", "-euo", "pipefail", "-c", f"{block[0]}\nprintenv COMPOSE_PROJECT_NAME"],
        cwd=cwd,
        text=True,
        capture_output=True,
        timeout=10,
        check=False,
    )


@pytest.mark.parametrize(("name", "expected"), _DERIVED_NAMES)
def test_installer_derives_the_name_of_docker_compose(project_dir: Path, expected: str) -> None:
    """The installer gives the expected name, and `--reuse-volumes` accepts it."""
    assert _compose_project_name(project_dir) == expected
    assert _COMPOSE_PROJECT_NAME_RE.match(expected)


@pytest.mark.parametrize("launcher", ["install", "switch"])
@pytest.mark.parametrize(("name", "expected"), _DERIVED_NAMES)
def test_launcher_derives_the_name_of_docker_compose(
    validated_repo_root: Path, project_dir: Path, launcher: str, expected: str,
) -> None:
    """The code of the launcher itself gives the expected name."""
    result = _run_launcher_derivation(validated_repo_root, launcher, project_dir)

    assert (result.returncode, result.stdout) == (0, f"{expected}\n"), result.stderr


@pytest.mark.parametrize("name", _EMPTY_NAMES)
def test_installer_refuses_an_empty_name(project_dir: Path) -> None:
    """A name without a letter or digit stops the installer."""
    with pytest.raises(PrereqError, match="empty after normalisation"):
        _compose_project_name(project_dir)


@pytest.mark.parametrize("launcher", ["install", "switch"])
@pytest.mark.parametrize("name", _EMPTY_NAMES)
def test_launcher_refuses_an_empty_name(
    validated_repo_root: Path, project_dir: Path, launcher: str,
) -> None:
    """A name without a letter or digit stops the launcher with a message."""
    result = _run_launcher_derivation(validated_repo_root, launcher, project_dir)

    assert (result.returncode, result.stdout) == (1, "")
    assert "empty after normalisation" in result.stderr
