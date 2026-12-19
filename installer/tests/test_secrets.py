"""Tests for the secrets helper."""

from webtrees_installer.secrets import generate_password


def test_generate_password_is_random() -> None:
    """Two consecutive calls produce distinct values."""
    assert generate_password() != generate_password()


def test_generate_password_length() -> None:
    """Default length is 24 hex chars = 96 bits of entropy."""
    assert len(generate_password()) == 24


def test_generate_password_custom_length() -> None:
    assert len(generate_password(hex_chars=32)) == 32


def test_generate_password_rejects_nonpositive_or_odd_lengths() -> None:
    import pytest

    for length in (0, -2, 3):
        with pytest.raises(ValueError):
            generate_password(hex_chars=length)
