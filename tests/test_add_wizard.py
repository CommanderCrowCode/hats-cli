"""Drive guided account setup through a controlling terminal."""

import errno
import fcntl
import json
import os
from pathlib import Path
import pty
import select
import signal
import struct
import subprocess
import tempfile
import termios
import time
import unittest


HATS = Path(os.environ.get("HATS_WIZARD_TEST_BIN", Path(__file__).resolve().parents[1] / "hats"))


def has_curses_terminal():
    try:
        import curses
    except ImportError:
        return False
    try:
        curses.setupterm(term="xterm-256color")
        return True
    except curses.error:
        return False


requires_curses = unittest.skipUnless(has_curses_terminal(), "xterm-256color is unavailable")


class Session:
    def __init__(self, env, args, rows=24, columns=80):
        self.output = bytearray()
        self.position = 0
        self.finished = False
        self.child, self.fd = pty.fork()
        if self.child == 0:
            fcntl.ioctl(0, termios.TIOCSWINSZ, struct.pack("HHHH", rows, columns, 0, 0))
            os.execve(HATS, [str(HATS), *args], env)

    def __enter__(self):
        return self

    def __exit__(self, *_):
        if not self.finished:
            try:
                os.kill(self.child, signal.SIGKILL)
            except ProcessLookupError:
                pass
            os.waitpid(self.child, 0)
        os.close(self.fd)

    def read(self, timeout):
        readable, _, _ = select.select([self.fd], [], [], timeout)
        if not readable:
            return True
        try:
            data = os.read(self.fd, 8192)
        except OSError as error:
            if error.errno != errno.EIO:
                raise
            data = b""
        self.output.extend(data)
        return bool(data)

    def expect(self, text):
        marker = text.encode()
        deadline = time.monotonic() + 8
        while True:
            position = self.output.find(marker, self.position)
            if position >= 0:
                self.position = position + len(marker)
                return
            remaining = deadline - time.monotonic()
            if remaining <= 0 or not self.read(remaining):
                raise AssertionError(f"{text!r} missing from terminal output {bytes(self.output[-2500:])!r}")

    def send(self, keys):
        os.write(self.fd, keys.encode())

    def finish(self):
        deadline = time.monotonic() + 8
        while self.read(max(0, deadline - time.monotonic())):
            if time.monotonic() >= deadline:
                raise AssertionError(f"Terminal command did not exit: {bytes(self.output[-2500:])!r}")
        _, status = os.waitpid(self.child, 0)
        self.finished = True
        if os.WIFEXITED(status):
            return os.WEXITSTATUS(status)
        return -os.WTERMSIG(status)


class AddWizardTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="hats-wizard-test-")
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.state = self.root / "state"
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.env = os.environ.copy()
        self.env.pop("OPENAI_API_KEY", None)
        self.env.update(
            HOME=str(self.root),
            HATS_DIR=str(self.state),
            TERM="xterm-256color",
            PATH=f"{self.bin}:{os.environ['PATH']}",
            HATS_NO_COLOR="1",
            HATS_JSON="0",
            AGENT_RUNTIME_PATH_FILE="/dev/null",
            HATS_KIMI_CLI_WAKE_HOOK="0",
            LOG=str(self.root / "auth.log"),
        )
        self.stub("az", """
printf '%s\\n' "$*" >> "$LOG"
case "$1" in
    login) touch "$AZURE_CONFIG_DIR/login" ;;
    account) test -f "$AZURE_CONFIG_DIR/login" && echo mock-access-token ;;
esac
""")
        self.stub("codex", """
case "$*" in
    *'login --with-api-key')
        cat > "$LOG"
        echo '{}' > "$CODEX_HOME/auth.json"
        ;;
esac
""")
        self.stub("claude", "exit 10")
        self.stub("kimi", "exit 10")
        self.stub("opencode", "exit 10")

    def stub(self, name, body):
        path = self.bin / name
        path.write_text("#!/bin/bash\nset -eu\n" + body)
        path.chmod(0o700)

    def hats(self, *args, check=True, **env):
        return subprocess.run([HATS, *args], env=dict(self.env, **env), stdin=subprocess.DEVNULL,
                              capture_output=True, text=True, check=check, timeout=10)

    @requires_curses
    def test_foundry_search_review_and_device_sign_in(self):
        for provider, search in [("claude", "anthropic"), ("codex", "codex"), ("kimi-cli", "kimi code")]:
            with self.subTest(provider=provider), Session(self.env, ["add"]) as terminal:
                log = Path(self.env["LOG"])
                if log.exists():
                    log.unlink()
                terminal.expect("Choose a harness")
                terminal.send("no-such-harness")
                terminal.expect("No matches.")
                terminal.send("\x15" + search + "\r")
                terminal.expect("Choose how to sign in")
                terminal.send("azure\r")
                terminal.expect("Account details")
                terminal.send("work-" + provider + "\rhttps://example.services.ai.azure.com/api/projects/demo\r")
                terminal.send("example-model\rexample-tenant\r\x1bOC\r")
                terminal.expect("Review and sign in")
                self.assertFalse(log.exists())
                terminal.send("\r")
                terminal.expect("is ready. Run: hats swap")
                self.assertEqual(terminal.finish(), 0)
                account = self.state / provider / ("work-" + provider)
                self.assertEqual((account / ".hats-foundry").read_text(), "example example-model\n")
                self.assertTrue((account / ".azure" / "login").exists())
                self.assertIn("login --output none --tenant example-tenant --use-device-code", log.read_text())

    @requires_curses
    def test_compact_picker_escape_leaves_existing_runtime_home(self):
        native_home = self.root / ".codex"
        native_home.mkdir()
        native_config = native_home / "config.toml"
        native_config.write_text('model = "original"\n')
        with Session(self.env, ["codex", "add", "work"], rows=15, columns=40) as terminal:
            terminal.expect("Choose how to sign in")
            terminal.send("device\r")
            terminal.expect("Account details")
            terminal.send("\x1b")
            terminal.expect("Choose how to sign in")
            terminal.send("\x1b")
            terminal.expect("Account setup cancelled.")
            self.assertEqual(terminal.finish(), 0)
        self.assertEqual(native_config.read_text(), 'model = "original"\n')
        self.assertFalse((self.state / "codex" / "work").exists())

    @requires_curses
    def test_api_key_is_masked_and_login_receives_it(self):
        fixture_key = "fixture-api-key-for-terminal-test"
        native_home = self.root / ".codex"
        native_home.mkdir()
        native_config = native_home / "config.toml"
        native_config.write_text('model = "original"\n')
        with Session(dict(self.env, SHELLOPTS="xtrace"), ["codex", "add", "key-test"]) as terminal:
            terminal.expect("Choose how to sign in")
            terminal.send("api key\r")
            terminal.expect("Account details")
            terminal.send("\r" + fixture_key + "\r")
            terminal.expect("Review and sign in")
            terminal.send("\r")
            terminal.expect("Account 'key-test' added.")
            self.assertEqual(terminal.finish(), 0)
            self.assertNotIn(fixture_key.encode(), terminal.output)
        self.assertEqual(Path(self.env["LOG"]).read_text(), fixture_key + "\n")
        self.assertEqual(sorted(path.name for path in native_home.iterdir()), ["config.toml"])
        self.assertEqual(native_config.read_text(), 'model = "original"\n')

    @requires_curses
    def test_exact_harness_name_ranks_above_keyword_matches(self):
        self.stub("opencode", 'echo unexpected-login > "$LOG"')
        with Session(dict(self.env, HATS_OPENCODE_LOGIN="1"), ["add", "studio"]) as terminal:
            terminal.expect("Choose a harness")
            terminal.send("open code\r")
            terminal.expect("Create an OpenCode profile")
            terminal.send("\r")
            terminal.expect("Account details")
            terminal.send("\r")
            terminal.expect("Review and sign in")
            terminal.send("\r")
            terminal.expect("Account 'studio' added.")
            self.assertEqual(terminal.finish(), 0)
        self.assertFalse(Path(self.env["LOG"]).exists())
        self.assertTrue((self.state / "opencode" / "studio").is_dir())

    def test_plain_terminal_and_noninteractive_help(self):
        with Session(dict(self.env, TERM="dumb"), ["add"]) as terminal:
            terminal.expect("Choose a number")
            terminal.send("azure\n")
            terminal.expect("1. Claude Code")
            terminal.expect("Choose a number")
            terminal.send("0\n")
            terminal.expect("Account setup cancelled.")
            self.assertEqual(terminal.finish(), 0)
        result = subprocess.run([HATS, "add"], env=self.env, stdin=subprocess.DEVNULL, capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("interactive terminal", result.stderr)

    def test_plain_review_back_allows_using_the_environment_key(self):
        environment_key = "environment-fixture"
        with Session(dict(self.env, TERM="dumb", OPENAI_API_KEY=environment_key), ["codex", "add", "plain"]) as terminal:
            terminal.expect("Choose a number")
            terminal.send("api key\n1\n")
            terminal.expect("Account name [plain]:")
            terminal.send("\n")
            terminal.expect("OpenAI API key:")
            terminal.send("previous-fixture\n")
            terminal.expect("Enter to create")
            terminal.send("back\n")
            terminal.expect("Account name [plain]:")
            terminal.send("\n")
            terminal.expect("OpenAI API key:")
            terminal.send("\n")
            terminal.expect("Enter to create")
            terminal.send("\n")
            self.assertEqual(terminal.finish(), 0)
        self.assertEqual(Path(self.env["LOG"]).read_text().strip(), environment_key)

    def test_json_login_shows_device_instructions_before_confirmation(self):
        self.stub("az", """
case "$1" in
    login) echo "Azure fixture: enter device code" >&2; IFS= read -r response ;;
    account) echo mock-access-token ;;
esac
""")
        self.hats("codex", "init")
        with Session(self.env, ["--json", "codex", "add", "work", "--foundry", "example",
                                "--model", "example-model", "--use-device-code"]) as terminal:
            terminal.expect("Azure fixture: enter device code")
            self.assertFalse((self.state / "codex" / "work").exists())
            terminal.send("\n")
            terminal.expect('"ok": true')
            self.assertEqual(terminal.finish(), 0)

    def test_failed_native_login_leaves_the_name_available(self):
        self.stub("codex", "exit 1")
        self.hats("codex", "init")
        result = self.hats("codex", "add", "retry", "--chatgpt", check=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse((self.state / "credentials" / "retry").exists())
        self.assertNotIn("retry", json.loads((self.state / "accounts.json").read_text()))

    def test_foundry_reauth_import_rename_and_removal(self):
        self.stub("az", """
case "$1" in
    login) printf '%s\\n' "${AZURE_SESSION:-old-session}" > "$AZURE_CONFIG_DIR/login" ;;
    account) grep -Fxq old-session "$AZURE_CONFIG_DIR/login" && echo mock-access-token ;;
esac
""")
        self.hats("kimi-cli", "init")
        self.hats("kimi-cli", "add", "work", "--foundry", "example", "--model", "example-model")
        result = self.hats("kimi-cli", "add", "work", check=False, AZURE_SESSION="rejected")
        self.assertNotEqual(result.returncode, 0)
        self.hats("kimi-cli", "verify", "work")
        self.assertFalse(any(name.startswith(".foundry-login.") for name in json.loads((self.state / "accounts.json").read_text())))
        archive = self.root / "bundle.tar"
        self.hats("kimi-cli", "export", "work", "--no-encrypt", "--out", str(archive))
        self.hats("kimi-cli", "import", str(archive), "--as", "portable")
        self.hats("kimi-cli", "add", "portable")
        self.stub("kimi", 'test "$HATS_FOUNDRY_ACCESS_TOKEN" = mock-access-token')
        self.hats("swap", "portable")
        self.hats("kimi-cli", "rename", "portable", "renamed")
        self.hats("swap", "renamed")
        self.assertFalse((self.state / "credentials" / "portable").exists())
        self.hats("kimi-cli", "remove", "renamed")
        self.assertFalse((self.state / "credentials" / "renamed").exists())

    def test_foundry_reserved_names_and_native_runtime_preservation(self):
        self.hats("codex", "init")
        standalone = self.root / "native-codex"
        standalone.mkdir()
        native_config = standalone / "config.toml"
        native_config.write_text('model = "original"\n')
        native_home = self.root / ".codex"
        native_home.symlink_to(standalone)
        options = ("--foundry", "example", "--model", "example-model")
        result = self.hats("codex", "add", "nurgle", *options, check=False, HATS_KIMI_CODEX_ACCOUNT_NAME="nurgle")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("is reserved", result.stderr)
        self.hats("codex", "add", "work", *options)
        result = self.hats("codex", "kimi", "init", check=False, HATS_KIMI_CODEX_ACCOUNT_NAME="work")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("already uses Microsoft Foundry", result.stderr)
        self.hats("codex", "default", "work")
        self.hats("codex", "remove", "work")
        self.assertFalse((self.state / "credentials" / "work").exists())
        self.assertEqual(native_home.resolve(), standalone.resolve())
        self.assertEqual(native_config.read_text(), 'model = "original"\n')

    def test_foundry_name_claim_is_exclusive_across_harnesses(self):
        self.stub("az", """
case "$1" in
    login)
        echo waiting >> "$LOG"
        until [ -e "$LOG.go" ]; do sleep 0.05; done
        ;;
    account) echo mock-access-token ;;
esac
""")
        log = Path(self.env["LOG"])
        released = log.with_suffix(".log.go")
        for provider in ["claude", "codex"]:
            self.hats(provider, "init")
        commands = [
            [HATS, provider, "add", "shared", "--foundry", f"example-{provider}", "--model", "example-model"]
            for provider in ["claude", "codex"]
        ]
        processes = [subprocess.Popen(args, env=self.env, stdout=subprocess.PIPE, stderr=subprocess.PIPE) for args in commands]
        try:
            for _ in range(100):
                if log.exists() and log.read_text().count("waiting") == 2:
                    break
                time.sleep(.05)
            else:
                self.fail("Both Azure logins must reach the barrier")
            released.touch()
            output = [process.communicate(timeout=8) for process in processes]
            self.assertEqual(sum(process.returncode == 0 for process in processes), 1, output)
            registry = json.loads((self.state / "accounts.json").read_text())
            self.assertEqual(set(registry), {"shared"})
            self.assertTrue((self.state / registry["shared"]["provider"] / "shared" / ".azure").is_dir())
        finally:
            released.touch()
            for process in processes:
                if process.poll() is None:
                    process.kill()
                process.communicate()


if __name__ == "__main__":
    unittest.main()
