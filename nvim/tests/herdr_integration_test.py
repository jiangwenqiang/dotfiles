#!/usr/bin/env python3
"""Black-box characterization/integration tests for nvim/lua/core/herdr.

Runs a real nvim with a UI in a PTY against a fake herdr executable. Every
scenario gets a fresh nvim process and isolated HOME/XDG_STATE_HOME/HERDR config.

Usage: python3 nvim/tests/herdr_integration_test.py
"""

from __future__ import annotations

import json
import os
import pty
import select
import shutil
import stat
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]  # <repo>/nvim
LUA_PATH = ROOT / "lua"

DRIVER_LUA = r"""
local scenario = assert(os.getenv("HERDR_TEST_SCENARIO"))
local out = assert(os.getenv("HERDR_TEST_OUT"))
local result = { scenario = scenario, notifications = {} }

vim.notify = function(msg, level, opts)
  result.notifications[#result.notifications + 1] = {
    msg = tostring(msg),
    level = level,
    title = type(opts) == "table" and opts.title or nil,
  }
end

local herdr = require("core.herdr")

local function sleep_ms(ms)
  local deadline = vim.uv.hrtime() + ms * 1000000
  while vim.uv.hrtime() < deadline do
    vim.wait(math.min(20, math.max(1, math.floor((deadline - vim.uv.hrtime()) / 1000000 + 0.5))))
  end
end

local function wait_for(pred, timeout)
  return vim.wait(timeout or 5000, pred, 20)
end

local function autocmd_count(group)
  local ok, res = pcall(vim.api.nvim_get_autocmds, { group = group })
  return ok and #res or 0
end

local function file_info(path)
  if type(path) ~= "string" then
    return nil
  end
  local st = vim.uv.fs_stat(path)
  if not st then
    return { exists = false }
  end
  return {
    exists = true,
    type = st.type,
    mode = st.mode,
    size = st.size,
    perm = vim.fn.getfperm(path),
  }
end

local function snapshot()
  local status = herdr.status()
  return {
    status = status,
    setup_global = vim.g.herdr_session_setup,
    sessionoptions = vim.o.sessionoptions,
    file = file_info(status.session_file),
    autocmds = {
      herdr = autocmd_count("herdr"),
      herdr_session = autocmd_count("herdr_session"),
      herdr_session_retry = autocmd_count("herdr_session_retry"),
      herdr_session_stdin = autocmd_count("herdr_session_stdin"),
    },
  }
end

local function notification_slice(before)
  local list = {}
  for i = before + 1, #result.notifications do
    list[#list + 1] = result.notifications[i]
  end
  return list
end

local function run_command(cmd)
  local before = #result.notifications
  local ok, err = pcall(vim.cmd, cmd)
  return { ok = ok, err = ok and nil or tostring(err), notifications = notification_slice(before) }
end

local function wait_settled()
  return wait_for(function()
    local s = herdr.status()
    return s.setup or s.skip_reason ~= nil
  end, 5000)
end

local function wait_report()
  return wait_for(function()
    return herdr.status().last_report ~= nil
  end, 5000)
end

local function run()
  result.before = snapshot()

  if scenario == "outside" then
    herdr.config()
    sleep_ms(150)
    result.after = snapshot()
    result.status_cmd = run_command("HerdrSessionStatus")
    result.report_cmd = run_command("HerdrSessionReport")
  elseif scenario == "disabled" then
    vim.g.herdr_session_enabled = false
    herdr.config()
    sleep_ms(200)
    result.after = snapshot()
  elseif scenario == "normal" or scenario == "repeat_config" then
    herdr.config()
    wait_settled()
    wait_report()
    result.after = snapshot()
    if scenario == "repeat_config" then
      herdr.config()
      herdr.config()
      sleep_ms(150)
      result.after_repeat = snapshot()
    end
    if scenario == "normal" then
      result.status_cmd = run_command("HerdrSessionStatus")
      local before_report = #result.notifications
      result.report_cmd = run_command("HerdrSessionReport")
      wait_report()
      sleep_ms(100)
      result.report_notifications = notification_slice(before_report)
      result.after_manual_report = snapshot()
      vim.api.nvim_exec_autocmds("VimLeavePre", {})
      result.after_leave = snapshot()
    end
  elseif scenario == "transient_retry" then
    local bad = vim.api.nvim_create_buf(false, true)
    vim.bo[bad].filetype = "gitcommit"
    vim.api.nvim_set_current_buf(bad)
    herdr.config()
    wait_for(function()
      return herdr.status().skip_reason ~= nil
    end, 3000)
    result.while_transient = snapshot()
    vim.api.nvim_buf_delete(bad, { force = true })
    local good = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_set_current_buf(good)
    wait_settled()
    wait_report()
    result.after_retry = snapshot()
  elseif scenario == "stdin" then
    vim.api.nvim_exec_autocmds("StdinReadPre", {})
    herdr.config()
    wait_for(function()
      return herdr.status().skip_reason ~= nil
    end, 3000)
    result.after = snapshot()
  elseif scenario == "report_delay" then
    herdr.config()
    wait_settled()
    result.at_setup = snapshot()
    wait_report()
    result.after = snapshot()
  elseif scenario == "restored_session" then
    result.restored_marker = vim.g.herdr_test_restored
    herdr.config()
    wait_settled()
    wait_report()
    result.after = snapshot()
    vim.api.nvim_exec_autocmds("VimLeavePre", {})
    result.after_leave = snapshot()
  else
    herdr.config()
    wait_settled()
    sleep_ms(100)
    result.after = snapshot()
  end
end

local function main()
  local ok, err = pcall(run)
  result.ok = ok
  result.err = ok and nil or tostring(err)
  local encoded = vim.json.encode(result)
  local f = assert(io.open(out, "w"))
  f:write(encoded)
  f:close()
  vim.cmd("qa!")
end

if vim.v.vim_did_enter == 1 then
  vim.schedule(main)
else
  vim.api.nvim_create_autocmd("VimEnter", {
    once = true,
    callback = function()
      vim.schedule(main)
    end,
  })
end
"""

FAKE_HERDR = r"""#!/usr/bin/env python3
import json
import os
import sys
import time

args = sys.argv[1:]
log = os.environ.get("FAKE_HERDR_LOG")
if log:
    with open(log, "a") as f:
        f.write(json.dumps(args) + "\n")

behavior_path = os.environ.get("FAKE_HERDR_BEHAVIOR")
behavior = {}
if behavior_path and os.path.exists(behavior_path):
    with open(behavior_path) as f:
        behavior = json.load(f)

if args[:2] == ["pane", "get"]:
    cfg = behavior.get("pane_get", {})
elif args[:2] == ["pane", "report-agent"]:
    cfg = behavior.get("report_agent", {})
else:
    cfg = behavior.get("other", {})

delay = cfg.get("delay", 0)
if delay:
    time.sleep(delay)

if cfg.get("stdout"):
    sys.stdout.write(cfg["stdout"])
if cfg.get("stderr"):
    sys.stderr.write(cfg["stderr"])
sys.exit(cfg.get("code", 0))
"""

DEFAULT_PANE = {"result": {"pane": {"pane_id": "p1"}}}


def write_fake_herdr(path: Path) -> None:
    path.write_text(FAKE_HERDR)
    path.chmod(path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)


def env_for(tmp: Path, overrides: dict[str, str | None]) -> dict[str, str]:
    env = dict(os.environ)
    env["HOME"] = str(tmp / "home")
    env["XDG_STATE_HOME"] = str(tmp / "state")
    env["HERDR_CONFIG_PATH"] = str(tmp / "herdr" / "config.toml")
    env["HERDR_ENV"] = "1"
    env["HERDR_BIN_PATH"] = str(tmp / "bin" / "herdr")
    env["HERDR_PANE_ID"] = "p1"
    env["FAKE_HERDR_LOG"] = str(tmp / "fake_herdr.log")
    env["FAKE_HERDR_BEHAVIOR"] = str(tmp / "fake_behavior.json")
    env["HERDR_TEST_OUT"] = str(tmp / "result.json")
    env.pop("NVIM", None)
    env.pop("HERDR_TEST_SCENARIO", None)
    for key, value in overrides.items():
        if value is None:
            env.pop(key, None)
        else:
            env[key] = value
    (tmp / "home").mkdir(parents=True, exist_ok=True)
    return env


def read_log(tmp: Path) -> list[list[str]]:
    log = tmp / "fake_herdr.log"
    if not log.exists():
        return []
    return [json.loads(line) for line in log.read_text().splitlines() if line.strip()]


def run_nvim(
    scenario: str,
    *,
    behavior: dict | None = None,
    env_overrides: dict[str, str | None] | None = None,
    headless: bool = False,
    timeout: float = 10.0,
    pre_setup=None,
) -> tuple[dict, list[list[str]], Path]:
    tmp = Path(tempfile.mkdtemp(prefix="herdr-it-"))
    (tmp / "bin").mkdir()
    (tmp / "herdr").mkdir()
    (tmp / "herdr" / "config.toml").write_text("")
    write_fake_herdr(tmp / "bin" / "herdr")
    (tmp / "fake_behavior.json").write_text(
        json.dumps({"pane_get": {"stdout": json.dumps(DEFAULT_PANE)}, "report_agent": {"code": 0}})
    )
    if behavior is not None:
        (tmp / "fake_behavior.json").write_text(json.dumps(behavior))

    env = env_for(tmp, env_overrides or {})
    env["HERDR_TEST_SCENARIO"] = scenario
    extra_args = []
    if pre_setup is not None:
        extra_args = pre_setup(tmp, env) or []

    driver = tmp / "driver.lua"
    driver.write_text(DRIVER_LUA)
    lua_path = f"{LUA_PATH}/?.lua;{LUA_PATH}/?/init.lua;"
    nvim_args = [
        "nvim",
        "-u",
        "NONE",
        "-i",
        "NONE",
        "-n",
        "--cmd",
        f"lua package.path='{lua_path}'..package.path",
        *extra_args,
        "-c",
        f"luafile {driver}",
    ]
    if headless:
        nvim_args.insert(1, "--headless")

    result_path = tmp / "result.json"
    try:
        if headless:
            proc = subprocess.Popen(
                nvim_args,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                env=env,
                cwd=tmp,
                close_fds=True,
            )
            try:
                proc.wait(timeout=timeout)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()
                raise AssertionError(f"headless nvim timed out in {scenario}")
        else:
            master, slave = pty.openpty()
            proc = subprocess.Popen(
                nvim_args,
                stdin=slave,
                stdout=slave,
                stderr=slave,
                env=env,
                cwd=tmp,
                close_fds=True,
            )
            os.close(slave)
            deadline = time.time() + timeout
            output = bytearray()
            try:
                while time.time() < deadline:
                    if result_path.exists():
                        # Give nvim a moment to finish writing and exiting.
                        break
                    if proc.poll() is not None:
                        break
                    ready, _, _ = select.select([master], [], [], 0.05)
                    if ready:
                        try:
                            data = os.read(master, 4096)
                        except OSError:
                            break
                        if data:
                            output.extend(data)
                if not result_path.exists():
                    raise AssertionError(
                        f"nvim produced no result in {scenario}; output={output[-2000:]!r}"
                    )
                try:
                    proc.wait(timeout=2)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait()
            finally:
                if proc.poll() is None:
                    proc.kill()
                    proc.wait()
                os.close(master)
        result = json.loads(result_path.read_text())
        return result, read_log(tmp), tmp
    except Exception:
        shutil.rmtree(tmp, ignore_errors=True)
        raise


def normalize_status(status: dict) -> dict:
    # Timestamps and paths vary; keep structural fields.
    out = {
        "in_herdr": False,
        "pane": None,
        "setup": False,
        "session_file": None,
        "skip_reason": None,
        "last_save": None,
        "last_report": None,
        "timer": False,
        "save_timer": False,
    }
    out.update(status)
    if isinstance(out.get("session_file"), str):
        out["session_file"] = "<session_file>" if out["session_file"] else out["session_file"]
    if isinstance(out.get("last_save"), dict):
        out["last_save"] = dict(out["last_save"], at="<time>")
        if out["last_save"].get("path"):
            out["last_save"]["path"] = "<session_file>"
    if isinstance(out.get("last_report"), dict):
        out["last_report"] = dict(out["last_report"], at="<time>")
    return out


def assert_eq(actual, expected, label):
    if actual != expected:
        raise AssertionError(f"{label}:\n  expected: {expected!r}\n  actual:   {actual!r}")


def assert_status(result: dict, key: str, expected: dict) -> None:
    status = result[key]["status"] if key != "status" else result["status"]
    assert_eq(normalize_status(status), expected, f"{result['scenario']}.{key} status")


def base_status(**overrides) -> dict:
    status = {
        "in_herdr": False,
        "pane": None,
        "setup": False,
        "session_file": None,
        "skip_reason": None,
        "last_save": None,
        "last_report": None,
        "timer": False,
        "save_timer": False,
    }
    status.update(overrides)
    return status


def test_outside() -> None:
    res, log, tmp = run_nvim("outside", env_overrides={"HERDR_ENV": None, "HERDR_BIN_PATH": None, "HERDR_PANE_ID": None})
    assert res["ok"], res.get("err")
    assert_eq(normalize_status(res["before"]["status"]), base_status(), "outside.before")
    assert_eq(normalize_status(res["after"]["status"]), base_status(), "outside.after")
    assert_eq(res["after"].get("setup_global"), None, "outside setup_global")
    assert_eq(log, [], "outside fake herdr calls")
    assert_eq(res["status_cmd"]["notifications"][0]["title"], "herdr", "status notify")
    assert "in_herdr: false" in res["status_cmd"]["notifications"][0]["msg"], res["status_cmd"]
    assert_eq(res["report_cmd"]["notifications"][0]["msg"], "herdr: not set up", "report notify")
    state_dir = tmp / "state" / "nvim" / "herdr"
    assert not state_dir.exists() or not list(state_dir.iterdir()), "outside wrote state files"


def test_normal() -> None:
    res, log, tmp = run_nvim("normal")
    assert res["ok"], res.get("err")
    after = res["after"]
    status = after["status"]
    assert status.get("in_herdr") is True
    assert status.get("pane") == "p1"
    assert status.get("setup") is True
    assert status.get("skip_reason") is None
    assert status.get("timer") is True
    assert status.get("save_timer") is False
    assert status.get("last_save")["ok"] is True
    assert status.get("last_save")["path"] == status.get("session_file")
    assert status.get("last_report")["ok"] is True
    assert status.get("last_report")["code"] == 0
    assert status.get("last_report")["stderr"] == ""
    assert after["setup_global"] is True
    assert after["sessionoptions"] == vim_default_sessionoptions(), after["sessionoptions"]
    assert status.get("session_file").startswith(str(tmp / "state" / "nvim" / "herdr") + "/")
    assert Path(status.get("session_file")).exists(), status.get("session_file")
    mode = statement_mode(status.get("session_file"))
    assert_eq(mode, 0o600, "normal session mode")
    assert after["file"]["perm"] == "rw-------", after["file"]
    assert after["autocmds"]["herdr"] == 0, after["autocmds"]
    assert after["autocmds"]["herdr_session"] == 11, after["autocmds"]  # 10 events + VimLeavePre
    assert after["autocmds"]["herdr_session_stdin"] == 1, after["autocmds"]
    assert after["autocmds"]["herdr_session_retry"] == 0, after["autocmds"]
    assert_eq(len(log), 3, "normal fake herdr call count (initial + manual report)")
    assert_eq(log[0], ["pane", "get", "p1"], "normal pane get argv")
    for report in (log[1], log[2]):
        assert report[:4] == ["pane", "report-agent", "p1", "--source"], report
        assert report[4:10] == ["nvim", "--agent", "nvim", "--state", "unknown", "--seq"], report
        assert report[11:] == ["--", "nvim", "-S", status.get("session_file")], report
        assert report[10].isdigit(), report
    # Status command
    status_notify = res["status_cmd"]["notifications"][0]
    assert status_notify["title"] == "herdr"
    for field in ("in_herdr: true", "pane: p1", "setup: true", "last_report: code=0"):
        assert field in status_notify["msg"], (field, status_notify["msg"])
    # Manual report
    assert_eq(res["report_cmd"]["notifications"][0]["msg"], "herdr: report sent", "report notify")
    assert res["after_manual_report"]["status"]["last_report"]["ok"] is True
    assert_eq(len(log), 3, "manual report call count")
    # VimLeavePre stops timers and saves once more
    leave = res["after_leave"]["status"]
    assert leave.get("timer") is False
    assert leave.get("save_timer") is False
    assert leave.get("last_save")["ok"] is True
    shutil.rmtree(tmp, ignore_errors=True)


def test_disabled() -> None:
    res, log, tmp = run_nvim("disabled")
    assert res["ok"], res.get("err")
    status = res["after"]["status"]
    assert_eq(
        normalize_status(status),
        base_status(in_herdr=True, pane="p1", skip_reason="disabled"),
        "disabled status",
    )
    assert_eq(res["after"].get("setup_global"), None, "disabled setup_global")
    assert_eq(log, [], "disabled fake herdr calls")
    shutil.rmtree(tmp, ignore_errors=True)


def test_preflight_skip(scenario: str, behavior: dict, reason: str, expected_calls: int = 1) -> None:
    res, log, tmp = run_nvim(scenario, behavior=behavior)
    assert res["ok"], res.get("err")
    status = res["after"]["status"]
    assert_eq(
        normalize_status(status),
        base_status(in_herdr=True, pane="p1", skip_reason=reason),
        f"{scenario} status",
    )
    assert_eq(res["after"].get("setup_global"), None, f"{scenario} setup_global")
    assert_eq(len(log), expected_calls, f"{scenario} fake calls")
    shutil.rmtree(tmp, ignore_errors=True)


def test_preflight_nvim_allowed() -> None:
    behavior = {
        "pane_get": {
            "stdout": json.dumps(
                {"result": {"pane": {"agent": "nvim", "agent_status": "unknown"}}}
            )
        },
        "report_agent": {"code": 0},
    }
    res, log, tmp = run_nvim("agent_nvim", behavior=behavior)
    assert res["ok"], res.get("err")
    status = res["after"]["status"]
    assert status.get("setup") is True
    assert status.get("skip_reason") is None
    assert status.get("last_report")["ok"] is True
    assert_eq(len(log), 2, "agent nvim fake calls")
    shutil.rmtree(tmp, ignore_errors=True)


def test_transient_retry() -> None:
    res, log, tmp = run_nvim("transient_retry")
    assert res["ok"], res.get("err")
    while_transient = res["while_transient"]
    assert_eq(
        normalize_status(while_transient["status"]),
        base_status(in_herdr=True, pane="p1", skip_reason="filetype:gitcommit"),
        "transient status",
    )
    assert while_transient["autocmds"]["herdr_session_retry"] == 2, while_transient["autocmds"]
    assert_eq(res["while_transient"].get("setup_global"), None, "transient setup_global")
    after = res["after_retry"]
    assert after["status"].get("setup") is True
    assert after["status"].get("skip_reason") is None
    assert after["status"].get("last_report")["ok"] is True
    assert after["autocmds"]["herdr_session_retry"] == 0, after["autocmds"]
    assert_eq(len(log), 2, "transient retry fake calls")
    shutil.rmtree(tmp, ignore_errors=True)


def test_stdin() -> None:
    res, log, tmp = run_nvim("stdin")
    assert res["ok"], res.get("err")
    assert_eq(
        normalize_status(res["after"]["status"]),
        base_status(in_herdr=True, pane="p1", skip_reason="stdin"),
        "stdin status",
    )
    assert_eq(log, [["pane", "get", "p1"]], "stdin fake calls")
    assert res["after"]["autocmds"]["herdr_session_retry"] == 2
    shutil.rmtree(tmp, ignore_errors=True)


def test_state_dir_unavailable() -> None:
    def pre(tmp: Path, env: dict) -> None:
        fake_state = tmp / "state_is_file"
        fake_state.write_text("not a directory")
        env["XDG_STATE_HOME"] = str(fake_state)

    res, log, tmp = run_nvim("state_dir_file", pre_setup=pre)
    assert res["ok"], res.get("err")
    assert_eq(
        normalize_status(res["after"]["status"]),
        base_status(in_herdr=True, pane="p1", skip_reason="state dir unavailable"),
        "state dir unavailable status",
    )
    assert_eq(log, [["pane", "get", "p1"]], "state dir unavailable calls")
    shutil.rmtree(tmp, ignore_errors=True)


def test_report_delay() -> None:
    behavior = {
        "pane_get": {"stdout": json.dumps(DEFAULT_PANE)},
        "report_agent": {"code": 0, "delay": 0.5},
    }
    res, log, tmp = run_nvim("report_delay", behavior=behavior)
    assert res["ok"], res.get("err")
    assert res["at_setup"]["status"]["setup"] is True
    assert res["at_setup"]["status"].get("last_report") is None, res["at_setup"]["status"]
    assert res["after"]["status"]["last_report"]["ok"] is True
    assert res["after"]["status"]["last_report"]["code"] == 0
    shutil.rmtree(tmp, ignore_errors=True)


def test_report_fail() -> None:
    behavior = {
        "pane_get": {"stdout": json.dumps(DEFAULT_PANE)},
        "report_agent": {"code": 1, "stderr": "report failed\n"},
    }
    res, log, tmp = run_nvim("report_fail", behavior=behavior)
    assert res["ok"], res.get("err")
    status = res["after"]["status"]
    assert status.get("setup") is True
    assert status.get("last_report")["ok"] is False
    assert status.get("last_report")["code"] == 1
    assert status.get("last_report")["stderr"] == "report failed\n"
    shutil.rmtree(tmp, ignore_errors=True)


def test_repeat_config() -> None:
    res, log, tmp = run_nvim("repeat_config")
    assert res["ok"], res.get("err")
    assert res["after"]["status"]["setup"] is True
    assert_eq(len(log), 2, "repeat config fake calls")
    assert_eq(
        res["after"]["autocmds"], res["after_repeat"]["autocmds"], "repeat config autocmds"
    )
    assert_eq(
        res["after_repeat"]["status"]["setup"], True, "repeat config status"
    )
    shutil.rmtree(tmp, ignore_errors=True)


def test_restored_session() -> None:
    holder = {}

    def pre(tmp: Path, env: dict) -> list[str]:
        session_dir = tmp / "state" / "nvim" / "herdr"
        session_dir.mkdir(parents=True, exist_ok=True)
        session_dir.chmod(0o700)
        session_path = session_dir / "nvim-424242-1000000000-000001.vim"
        session_path.write_text("let g:herdr_test_restored = 1\n")
        session_path.chmod(0o600)
        holder["path"] = session_path
        holder["dir"] = session_dir
        # A real herdr restore has a pending agent_resume entry pointing here.
        herdr_root = tmp / "herdr"
        (herdr_root / "session.json").write_text(
            json.dumps(
                {
                    "panes": [
                        {
                            "agent_resume": {
                                "argv": ["nvim", "-S", str(session_path)],
                            }
                        }
                    ]
                }
            )
        )
        return ["-S", str(session_path)]

    res, log, tmp = run_nvim("restored_session", pre_setup=pre)
    assert res["ok"], res.get("err")
    assert_eq(res.get("restored_marker"), 1, "session file was not sourced")
    status = res["after"]["status"]
    assert_eq(status.get("in_herdr"), True, "restored in_herdr")
    assert_eq(status.get("setup"), True, "restored setup")
    assert_eq(status.get("skip_reason"), None, "restored skip_reason")
    assert status.get("last_report", {}).get("ok") is True, status
    assert_eq(
        os.path.realpath(status.get("session_file")),
        os.path.realpath(holder["path"]),
        "restored session path must be reused",
    )
    names = sorted(p.name for p in holder["dir"].iterdir())
    assert_eq(names, [holder["path"].name], "restored session must not create a second file")
    mode = stat.S_IMODE(holder["path"].stat().st_mode)
    assert_eq(mode, 0o600, "restored session mode")
    content = holder["path"].read_text()
    assert "SessionLoad" in content, "restored session was not rewritten by mksession"
    assert_eq(len(log), 2, "restored fake herdr calls")
    report = log[1]
    assert report[:4] == ["pane", "report-agent", "p1", "--source"], report
    assert report[11:] == ["--", "nvim", "-S", status.get("session_file")], report
    leave = res["after_leave"]["status"]
    assert leave.get("timer") is False
    assert leave.get("save_timer") is False
    assert_eq(
        os.path.realpath(leave.get("session_file")),
        os.path.realpath(holder["path"]),
        "restored session still reused on leave",
    )
    shutil.rmtree(tmp, ignore_errors=True)


def test_context_gates() -> None:
    cases = [
        ("env_missing", {"HERDR_ENV": None}),
        ("env_wrong", {"HERDR_ENV": "0"}),
        ("nested_nvim", {"NVIM": "/tmp/parent.sock"}),
        ("bin_missing", {"HERDR_BIN_PATH": None}),
        ("pane_missing", {"HERDR_PANE_ID": None}),
        ("bin_control", {"HERDR_BIN_PATH": "/tmp/herdr\nbin"}),
        ("pane_control", {"HERDR_PANE_ID": "p1\nx"}),
    ]
    for name, overrides in cases:
        res, log, tmp = run_nvim("context_" + name, env_overrides=overrides)
        assert res["ok"], (name, res.get("err"))
        assert_eq(normalize_status(res["after"]["status"]), base_status(), f"{name} status")
        assert_eq(log, [], f"{name} calls")
        shutil.rmtree(tmp, ignore_errors=True)

    def non_exec_pre(tmp: Path, env: dict) -> None:
        p = tmp / "bin" / "herdr"
        p.chmod(p.stat().st_mode & ~0o111)

    res, log, tmp = run_nvim("context_non_exec", pre_setup=non_exec_pre)
    assert res["ok"], res.get("err")
    assert_eq(normalize_status(res["after"]["status"]), base_status(), "non-exec status")
    assert_eq(log, [], "non-exec calls")
    shutil.rmtree(tmp, ignore_errors=True)

    res, log, tmp = run_nvim("headless_no_ui", headless=True)
    assert res["ok"], res.get("err")
    assert_eq(normalize_status(res["after"]["status"]), base_status(), "headless status")
    assert_eq(log, [], "headless calls")
    shutil.rmtree(tmp, ignore_errors=True)


def vim_default_sessionoptions() -> str:
    # Matches nvim -u NONE default sessionoptions on this Neovim version.
    res = subprocess.run(
        [
            "nvim",
            "--headless",
            "-u",
            "NONE",
            "-c",
            "lua io.write(vim.o.sessionoptions)",
            "-c",
            "qa!",
        ],
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        text=True,
        check=True,
    )
    return res.stdout


def statement_mode(path: str) -> int:
    return stat.S_IMODE(os.stat(path).st_mode)


def main() -> int:
    tests = [
        ("outside", test_outside),
        ("normal", test_normal),
        ("disabled", test_disabled),
        (
            "preflight agent pane",
            lambda: test_preflight_skip(
                "agent_pane",
                {"pane_get": {"stdout": json.dumps({"result": {"pane": {"agent": "claude"}}})}},
                "agent pane: claude",
            ),
        ),
        (
            "preflight agent session",
            lambda: test_preflight_skip(
                "agent_session",
                {
                    "pane_get": {
                        "stdout": json.dumps(
                            {"result": {"pane": {"agent_session": {"agent": "claude"}}}}
                        )
                    }
                },
                "agent session: claude",
            ),
        ),
        (
            "preflight working",
            lambda: test_preflight_skip(
                "agent_working",
                {"pane_get": {"stdout": json.dumps({"result": {"pane": {"agent_status": "working"}}})}},
                "agent status: working",
            ),
        ),
        (
            "preflight blocked",
            lambda: test_preflight_skip(
                "agent_blocked",
                {"pane_get": {"stdout": json.dumps({"result": {"pane": {"agent_status": "blocked"}}})}},
                "agent status: blocked",
            ),
        ),
        ("preflight nvim agent allowed", test_preflight_nvim_allowed),
        (
            "pane get failed",
            lambda: test_preflight_skip(
                "pane_get_fail",
                {"pane_get": {"code": 2, "stderr": "no such pane\n"}},
                "pane get failed: no such pane",
            ),
        ),
        (
            "pane get invalid json",
            lambda: test_preflight_skip(
                "pane_get_invalid",
                {"pane_get": {"stdout": "not-json"}},
                "pane get: invalid json",
            ),
        ),
        (
            "pane get no pane",
            lambda: test_preflight_skip(
                "pane_get_nopane",
                {"pane_get": {"stdout": json.dumps({"result": {}})}},
                "pane get: no pane",
            ),
        ),
        ("transient retry", test_transient_retry),
        ("stdin", test_stdin),
        ("state dir unavailable", test_state_dir_unavailable),
        ("report delay", test_report_delay),
        ("report fail", test_report_fail),
        ("repeat config", test_repeat_config),
        ("restored session reuse", test_restored_session),
        ("context gates", test_context_gates),
    ]
    failures = 0
    for name, fn in tests:
        try:
            fn()
            print(f"ok - {name}")
        except Exception as exc:
            failures += 1
            print(f"FAIL - {name}: {exc}")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
