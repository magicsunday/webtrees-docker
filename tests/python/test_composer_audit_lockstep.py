"""Guard for the Composer audit of the packages that the images ship.

The audit job runs only on the default branch, so a pull request that breaks
its wiring stays green. These tests check on the pull request that the job
covers every catalogue row in both editions.
"""

from __future__ import annotations

from pathlib import Path
from typing import Any

import yaml


def _jobs(root: Path) -> dict[str, Any]:
    """Return the jobs of the security workflow."""
    document = yaml.safe_load(
        (root / ".github" / "workflows" / "security.yml").read_text(encoding="utf-8")
    )
    jobs: dict[str, Any] = document["jobs"]
    return jobs


def test_audit_covers_every_catalogue_row_in_both_editions(validated_repo_root: Path) -> None:
    """The matrix crosses the unfiltered version catalogue with both editions."""
    jobs = _jobs(validated_repo_root)
    catalogue = jobs["composer-audit-versions"]
    audit = jobs["composer-audit"]

    assert catalogue["outputs"] == {"entries": "${{ steps.catalogue.outputs.entries }}"}
    assert any(
        'echo "entries=$(jq -c . dev/versions.json)" >> "$GITHUB_OUTPUT"' in step.get("run", "")
        for step in catalogue["steps"]
        if step.get("id") == "catalogue"
    )
    assert audit["needs"] == "composer-audit-versions"
    assert audit["strategy"]["matrix"] == {
        "entry": "${{ fromJSON(needs.composer-audit-versions.outputs.entries) }}",
        "edition": ["core", "full"],
    }


def test_audit_hands_its_cell_to_the_script(validated_repo_root: Path) -> None:
    """The step passes the edition and both versions in the order of the script."""
    steps = _jobs(validated_repo_root)["composer-audit"]["steps"]
    audit = [step for step in steps if "audit-bundled-packages.sh" in step.get("run", "")]

    assert len(audit) == 1
    assert audit[0]["env"] == {
        "EDITION": "${{ matrix.edition }}",
        "WEBTREES_VERSION": "${{ matrix.entry.webtrees }}",
        "PHP_MINOR": "${{ matrix.entry.php }}",
    }
    assert audit[0]["run"].split() == [
        "./scripts/workflow/audit-bundled-packages.sh",
        '"$EDITION"',
        '"$WEBTREES_VERSION"',
        '"$PHP_MINOR"',
    ]


def test_matrix_runs_every_cell_even_after_a_failure(validated_repo_root: Path) -> None:
    """One vulnerable cell must not hide the result of the other cells."""
    assert _jobs(validated_repo_root)["composer-audit"]["strategy"]["fail-fast"] is False


def test_the_required_check_waits_for_both_audit_jobs(validated_repo_root: Path) -> None:
    """A failed catalogue job skips the audit, so the summary has to see both."""
    needs = _jobs(validated_repo_root)["all-security-checks"]["needs"]

    assert {"composer-audit-versions", "composer-audit"} <= set(needs)
