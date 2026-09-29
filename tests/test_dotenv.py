from __future__ import annotations

import os
import stat
import tempfile
import unittest
from pathlib import Path

from docker.lib import dotenv


class DotenvTests(unittest.TestCase):
    def test_parse_compose_style_values_without_shell_expansion(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / ".env"
            path.write_text(
                "PLAIN=hello world\n"
                "QUOTED='literal $HOME; $(touch /tmp/never)'\n"
                "BACKSLASH='C:\\projects\\cac'\n"
                'DOUBLE="line\\nvalue"\n'
                "URL=https://example.test/path#fragment # comment\n",
                encoding="utf-8",
            )
            self.assertEqual(
                dict(dotenv.parse(path)),
                {
                    "PLAIN": "hello world",
                    "QUOTED": "literal $HOME; $(touch /tmp/never)",
                    "BACKSLASH": "C:\\projects\\cac",
                    "DOUBLE": "line\nvalue",
                    "URL": "https://example.test/path#fragment",
                },
            )

    def test_atomic_update_round_trips_special_characters(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / ".env"
            value = "folder with spaces/$HOME/'quoted'/back\\slash"
            dotenv._replace(path, {"CAC_DATA": value}, set())
            self.assertEqual(dict(dotenv.parse(path))["CAC_DATA"], value)
            self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)
            dotenv._replace(path, {}, {"CAC_DATA"})
            self.assertNotIn("CAC_DATA", dict(dotenv.parse(path)))


if __name__ == "__main__":
    unittest.main()
