"""Exercise real launch functions with a local argument-recording Kimi stub."""
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
import unittest


SOURCE = Path(__file__).resolve().parents[1] / "hats"


def function(name):
    match = re.search(
        rf"(?ms)^{re.escape(name)}\(\) \{{\n.*?(?=^[A-Za-z_][A-Za-z0-9_-]*\(\) \{{|\Z)", SOURCE.read_text()
    )
    assert match, name
    return match.group(0)


class KimiPermissionDefaults(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="hats-permission-test-")
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        for name, config in {
            "yutu": 'default_permission_mode = "auto"\n',
            "beidou": 'default_model = "test"\n',
        }.items():
            path = self.root / name
            path.mkdir()
            (path / "config.toml").write_text(config)
        self.prelude = "\n".join(function(name) for name in [
            "_should_skip_permissions", "_kimi_cli_default_permission_flag",
            "_run_provider_command_kimi-cli", "cmd_shell_init",
        ]) + r'''
_is_foundry_account() { return 1; }
_config_get() { printf '%s' "${TEST_SKIP_CONFIG:-}"; }
_skip_permissions_flag() { printf '%s' --yolo; }
_accounts() { printf '%s\n' yutu beidou; }
_account_dir() { printf '%s/%s' "$TEST_ACCOUNT_ROOT" "$1"; }
_shell_init_function_name() { printf 'test_%s' "$2"; }
_shell_init_function_kind() { printf '%s' kimi_cli_native; }
_hats_cmd_prefix() { printf '%s' 'hats kimi-cli'; }
_hats_scrub_vars() { printf '%s' HATS_PERMISSION_TEST_SCRUB; }
kimi() {
  python3 -c 'import json, os, sys; print(json.dumps({"args":sys.argv[1:], "account":os.path.basename(os.environ["KIMI_CODE_HOME"])}))' "$@"
}
CURRENT_PROVIDER=kimi-cli
PROVIDER_TITLE=Kimi
RUNTIME_COMMAND=kimi
RUNTIME_ENV_VAR=KIMI_CODE_HOME
'''

    def run_bash(self, script, **overrides):
        env = dict(os.environ)
        for key in ("HATS_NO_SKIP_PERMISSIONS", "HATS_SKIP_PERMISSIONS", "HATS_JSON", "TEST_SKIP_CONFIG"):
            env.pop(key, None)
        env.update(TEST_ACCOUNT_ROOT=str(self.root), TEST_SKIP_CONFIG="true")
        env.update(overrides)
        result = subprocess.run(
            ["bash", "-eu", "-c", self.prelude + "\n" + script],
            text=True, capture_output=True, env=env,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout

    def launch(self, account, args="", **env):
        out = self.run_bash(
            f'_run_provider_command_kimi-cli "$TEST_ACCOUNT_ROOT/{account}" {args}',
            **env,
        )
        return json.loads(out)

    def test_native_policy_without_opt_in(self):
        for account in ("yutu", "beidou"):
            self.assertEqual(self.launch(account, TEST_SKIP_CONFIG="")["args"], [])

    def test_account_default_and_non_yutu_control(self):
        self.assertEqual(self.launch("yutu")["args"], ["--auto"])
        self.assertEqual(self.launch("beidou")["args"], ["--yolo"])

    def test_non_yutu_auto_direct_keeps_previous_default(self):
        (self.root / "beidou/config.toml").write_text('default_permission_mode = "auto"\n')
        rows = self.run_bash('_run_provider_command_kimi-cli "$TEST_ACCOUNT_ROOT/beidou" -p hello')
        self.assertEqual([json.loads(x)["args"] for x in rows.splitlines()],
                         [["--yolo", "-p", "hello"], ["--yolo", "-C"]])

    def test_non_yutu_auto_generated_keeps_previous_default(self):
        (self.root / "beidou/config.toml").write_text('default_permission_mode = "auto"\n')
        rows = self.run_bash('eval "$(cmd_shell_init)"; test_beidou -p hello')
        self.assertEqual([json.loads(x)["args"] for x in rows.splitlines()],
                         [["--yolo", "-p", "hello"], ["--yolo", "-C"]])

    def test_non_yutu_auto_json_keeps_previous_default(self):
        (self.root / "beidou/config.toml").write_text('default_permission_mode = "auto"\n')
        out = json.loads(self.run_bash("cmd_shell_init", HATS_JSON="1"))
        self.assertEqual({r["account"]: r["extra_args"] for r in out["functions"]},
                         {"yutu": "--auto", "beidou": "--yolo"})

    def test_yutu_named_directory_outside_account_mapping_is_not_selected(self):
        path = self.root / "other-provider/yutu"
        path.mkdir(parents=True)
        (path / "config.toml").write_text('default_permission_mode = "auto"\n')
        out = self.run_bash('_run_provider_command_kimi-cli "$TEST_ACCOUNT_ROOT/other-provider/yutu"')
        self.assertEqual(json.loads(out)["args"], ["--yolo"])

    def test_explicit_native_modes_are_not_combined(self):
        for account in ("yutu", "beidou"):
            for flag in ("--auto", "--yolo", "-y", "--yes", "--auto-approve"):
                with self.subTest(account=account, flag=flag):
                    self.assertEqual(self.launch(account, flag)["args"], [flag])

    def test_wrapper_opt_out_still_disables_only_injection(self):
        for account in ("yutu", "beidou"):
            self.assertEqual(self.launch(account, HATS_NO_SKIP_PERMISSIONS="1")["args"], [])
            self.assertEqual(self.launch(account, TEST_SKIP_CONFIG="false")["args"], [])
        # Native explicit policy remains authoritative even with wrapper opt-out.
        self.assertEqual(self.launch("yutu", "--yolo", HATS_NO_SKIP_PERMISSIONS="1")["args"], ["--yolo"])

    def test_invalid_or_other_mode_does_not_enable_auto(self):
        for config in ('default_permission_mode = "manual"\n', 'not valid toml !'):
            (self.root / "yutu/config.toml").write_text(config)
            self.assertEqual(self.launch("yutu")["args"], ["--yolo"])

    def test_generated_shell_functions_and_overrides(self):
        commands = '''
eval "$(cmd_shell_init)"
test_yutu
test_beidou
test_yutu --yolo
test_beidou --auto
'''
        rows = [json.loads(line) for line in self.run_bash(commands).splitlines()]
        self.assertEqual([r["args"] for r in rows], [["--auto"], ["--yolo"], ["--yolo"], ["--auto"]])
        self.assertEqual([r["account"] for r in rows], ["yutu", "beidou", "yutu", "beidou"])
        rows = self.run_bash('eval "$(cmd_shell_init --no-skip-permissions)"; test_yutu; test_beidou')
        self.assertEqual([json.loads(x)["args"] for x in rows.splitlines()], [[], []])

    def test_json_generated_arguments_match_each_account(self):
        out = json.loads(self.run_bash("cmd_shell_init", HATS_JSON="1"))
        self.assertEqual({r["account"]: r["extra_args"] for r in out["functions"]}, {"yutu": "--auto", "beidou": "--yolo"})

    def test_explicit_mode_survives_existing_prompt_continue_chain(self):
        # Record arguments only; this does not claim that every native Kimi
        # version supports the wrapper's pre-existing prompt/continue syntax.
        for invoke in ('_run_provider_command_kimi-cli "$TEST_ACCOUNT_ROOT/yutu"',
                       'eval "$(cmd_shell_init)"; test_yutu'):
            rows = self.run_bash(invoke + ' --yolo -p hello')
            self.assertEqual([json.loads(x)["args"] for x in rows.splitlines()],
                             [["--yolo", "-p", "hello"], ["--yolo", "-C"]])


if __name__ == "__main__":
    unittest.main()
