"""Check safe defaults with isolated homes and local fixtures."""

import io
import json
import os
from pathlib import Path
import stat
import subprocess
import tarfile
import tempfile
import unittest


HATS = Path(__file__).resolve().parents[1] / "hats"


class PublicSafetyTests(unittest.TestCase):
    def setUp(self):
        fixture = tempfile.TemporaryDirectory(prefix="hats-safety-")
        self.addCleanup(fixture.cleanup)
        self.root = Path(fixture.name)
        self.state = self.root / "hats"
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.temp = self.root / "tmp"
        self.temp.mkdir()
        self.env = {
            "HOME": str(self.root),
            "HATS_DIR": str(self.state),
            "HATS_NO_COLOR": "1",
            "PATH": str(self.bin) + os.pathsep + os.environ["PATH"],
            "TMPDIR": str(self.temp),
            "AGENT_RUNTIME_PATH_FILE": "/dev/null",
        }

    def hats(self, *args, check=True, **overrides):
        return subprocess.run([HATS, *args], env=dict(self.env, **overrides),
                              text=True, capture_output=True, check=check, timeout=10)

    def test_init_preserves_standalone_provider_homes(self):
        for provider, relative in (
            ("claude", ".claude/.credentials.json"),
            ("codex", ".codex/auth.json"),
            ("opencode", ".config/opencode/opencode.json"),
        ):
            with self.subTest(provider=provider):
                original = self.root / relative
                original.parent.mkdir(parents=True)
                original.write_text('{"fixture": true}\n')
                self.hats(provider, "init")
                self.assertEqual(original.read_text(), '{"fixture": true}\n')
                self.assertFalse(original.parent.is_symlink())
                self.assertTrue((self.state / provider / "base").is_dir())

    def test_approval_bypass_and_mcp_registration_require_explicit_opt_in(self):
        self.hats("claude", "init")
        account = self.state / "claude" / "sample"
        account.mkdir()
        (account / ".credentials.json").write_text("{}\n")
        (account / ".claude.json").write_text("{}\n")
        # Use a fixture capability file so both macOS and Linux use this stub
        # credential format.
        (self.state / "platform.json").write_text('{"oauth_token_file": false}\n')
        claude = self.bin / "claude"
        claude.write_text("#!/usr/bin/env bash\nprintf '%s\\n' \"$@\"\n")
        claude.chmod(0o700)

        output = self.hats("claude", "swap", "sample", "--", "hello").stdout
        self.assertEqual(output, "hello\n")
        self.assertEqual(json.loads((account / ".claude.json").read_text()), {})

        output = self.hats("claude", "swap", "--skip-permissions", "sample", "--", "hello",
                           HATS_RELAY_MESH_MCP_URL="https://mcp.example.test/mcp").stdout
        self.assertIn("--dangerously-skip-permissions\n", output)
        config = json.loads((account / ".claude.json").read_text())
        self.assertEqual(config["mcpServers"]["relay-mesh"]["url"], "https://mcp.example.test/mcp")

    def test_export_is_private_and_round_trips_regular_sessions(self):
        self.hats("codex", "init")
        account = self.state / "codex" / "example"
        (account / "sessions").mkdir(parents=True)
        (account / "auth.json").write_text("{}\n")
        (account / "sessions" / "sample.jsonl").write_text('{"fixture": true}\n')
        archive = self.root / "example.tar"
        archive.write_text("previous output")
        archive.chmod(0o644)
        self.hats("codex", "export", "example", "--no-encrypt", "--include-sessions", "--out", str(archive))
        self.assertEqual(stat.S_IMODE(archive.stat().st_mode), 0o600)
        self.hats("codex", "import", str(archive), "--as", "imported")
        imported = self.state / "codex" / "imported" / "sessions" / "sample.jsonl"
        self.assertEqual(imported.read_text(), '{"fixture": true}\n')
        self.assertFalse(list(self.temp.glob("hats-export-*")))

    def test_import_rejects_links_and_duplicate_files_before_committing(self):
        self.hats("codex", "init")
        manifest = b'{"name":"fixture","provider":"codex","hats_version":"1.2.0"}'
        for kind in ("symlink", "hardlink", "duplicate"):
            with self.subTest(kind=kind):
                bundle = self.root / f"{kind}.tar"
                with tarfile.open(bundle, "w") as archive:
                    entry = tarfile.TarInfo("MANIFEST.json")
                    entry.size = len(manifest)
                    archive.addfile(entry, io.BytesIO(manifest))
                    if kind == "duplicate":
                        archive.addfile(entry, io.BytesIO(manifest))
                    else:
                        member = tarfile.TarInfo("sessions/sample")
                        member.linkname = "fixture"
                        member.type = tarfile.SYMTYPE if kind == "symlink" else tarfile.LNKTYPE
                        archive.addfile(member)
                result = self.hats("codex", "import", str(bundle), check=False)
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse((self.state / "codex" / "fixture").exists())
                self.assertFalse(list(self.temp.glob("hats-import-*")))

    def test_proxy_rejects_non_loopback_before_starting(self):
        result = self.hats("codex", "kimi", "proxy", "start", check=False,
                           HATS_KIMI_CODEX_PROXY_HOST="0.0.0.0")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("requires the loopback address", result.stderr)


if __name__ == "__main__":
    unittest.main()
