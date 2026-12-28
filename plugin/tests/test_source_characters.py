"""The plugin's source holds no invisible characters: Hermes' security scan reads one as hidden text and refuses
the whole update. Write them as escapes ("\\u2060") instead."""

from __future__ import annotations

import pathlib
import unicodedata

PLUGIN = pathlib.Path(__file__).resolve().parents[1] / "lekora"  # what Hermes installs and scans


def test_no_invisible_characters_in_the_plugin():
    found = [
        f"{path.relative_to(PLUGIN)}:{number} U+{ord(character):04X}"
        for path in sorted(PLUGIN.rglob("*"))
        if path.suffix in {".py", ".yaml", ".yml", ".md", ".json", ".sh", ".txt", ".toml"}
        for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1)
        for character in line
        if unicodedata.category(character) in ("Cf", "Zl", "Zp")
    ]
    assert not found
