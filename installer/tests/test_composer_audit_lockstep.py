"""Verify that the security workflow audits the shipped Composer versions."""

from __future__ import annotations

import json
import subprocess
import sys
from pathlib import Path

import yaml


def test_audit_covers_every_version_and_preserves_manifest_policy(validated_repo_root: Path) -> None:
    root = validated_repo_root
    script = root / "scripts/workflow/audit-webtrees-composer.py"
    command = [sys.executable, str(script)]
    rows = json.loads((root / "dev/versions.json").read_text())
    matrix = json.loads(subprocess.check_output([*command, "matrix"], text=True))["include"]
    expected = {(r["webtrees"], r["php"], e) for r in rows for e in ("core", "full")}

    assert len(matrix) == len(expected)
    assert {(c["webtrees"], c["php"], c["edition"]) for c in matrix} == expected
    assert {c["file"] for c in matrix} == {p.name for p in (root / "setup").glob("composer-*.json")}

    for cell in matrix:
        version, php, edition = cell["webtrees"], cell["php"], cell["edition"]
        original = json.loads((root / "setup" / cell["file"]).read_text())
        original["require"]["fisharebest/webtrees"] = version
        original.setdefault("config", {}).setdefault("platform", {})["php"] = php + ".0"
        manifest = subprocess.check_output([*command, "manifest", edition, version, php], text=True)
        assert json.loads(manifest) == original

    rejected = subprocess.run(
        [*command, "manifest", "core", "999.0.0", "8.5"],
        check=False, capture_output=True, text=True, timeout=5,
    )
    assert rejected.returncode == 2
    assert "not in the catalogue" in rejected.stderr


def test_audit_uses_the_generated_matrix_and_keeps_other_cells_running(validated_repo_root: Path) -> None:
    path = validated_repo_root / ".github/workflows/security.yml"
    jobs = yaml.safe_load(path.read_text(encoding="utf-8"))["jobs"]
    job = jobs["composer-audit"]
    assert job["strategy"] == {
        "fail-fast": False,
        "matrix": "${{ fromJSON(needs.composer-audit-matrix.outputs.matrix) }}",
    }
    assert job["needs"] == "composer-audit-matrix"
    assert "composer-audit-matrix" in jobs["all-security-checks"]["needs"]
