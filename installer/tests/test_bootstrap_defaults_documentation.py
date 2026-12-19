"""Regression tests for the SQL operators copy from the bootstrap guide."""

import re
import sqlite3
from pathlib import Path


def test_bootstrap_queries_are_read_only_and_keep_custom_privacy(
    validated_repo_root: Path,
) -> None:
    guide = validated_repo_root / "docs" / "bootstrap-defaults.md"
    reserved, existing = re.findall(r"```sql\n(.*?)\n```", guide.read_text(), re.DOTALL)
    tags = ("REPO", "SOUR", "SSN", "SUBM", "SUBN")
    with sqlite3.connect(":memory:") as db:
        db.executescript("""
            CREATE TABLE wt_user (user_id INTEGER PRIMARY KEY);
            CREATE TABLE wt_gedcom (gedcom_id INTEGER PRIMARY KEY);
            CREATE TABLE wt_default_resn (
                gedcom_id INTEGER, tag_type TEXT, resn TEXT,
                PRIMARY KEY (gedcom_id, tag_type)
            );
            INSERT INTO wt_user VALUES (1);
            INSERT INTO wt_gedcom VALUES (1), (2);
            INSERT INTO wt_default_resn VALUES (1, 'REPO', 'custom');
            """)
        db.executemany("INSERT INTO wt_default_resn VALUES (2, ?, 'custom')", ((tag,) for tag in tags))
        db.commit()

        db.execute("PRAGMA query_only=ON")
        before = list(db.iterdump())
        assert set(db.execute(reserved)) == {
            ("reserved user", None),
            ("reserved tree", None),
            *(("default restriction", tag) for tag in tags),
        }
        missing_from_first_tree = [(1, tag) for tag in sorted(set(tags) - {"REPO"})]
        assert list(db.execute(existing)) == missing_from_first_tree
        assert list(db.iterdump()) == before

        db.execute("PRAGMA query_only=OFF")
        db.execute("INSERT INTO wt_user VALUES (-1)")
        db.execute("INSERT INTO wt_gedcom VALUES (-1)")
        db.executemany("INSERT INTO wt_default_resn VALUES (-1, ?, 'custom')", ((tag,) for tag in tags))
        db.commit()

        db.execute("PRAGMA query_only=ON")
        before = list(db.iterdump())
        assert list(db.execute(reserved)) == []
        assert list(db.execute(existing)) == missing_from_first_tree
        assert list(db.iterdump()) == before
