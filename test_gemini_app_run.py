#!/usr/bin/env python3
"""
gemini-app-run 后台派发与父目录匹配单元测试。
全程使用临时 plist / 临时状态目录 / 假 helper，不碰真实 Gemini.app、不改 ~/.claude。
"""

import base64
import fcntl
import importlib.machinery
import importlib.util
import json
import os
import plistlib
import re
import signal
import stat
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

WORK_DIR = Path(__file__).resolve().parent
CLI_BIN = WORK_DIR / "gemini-app-run"
HELPER_SRC = WORK_DIR / "ax_helper.swift"
HELPER_BIN = Path(os.environ.get("GEMINI_APP_RUN_TEST_HELPER_BIN", str(WORK_DIR / "gemini-ax-helper")))


FAKE_HELPER_PY = r'''#!/usr/bin/env python3
import json, os, sys, time
from pathlib import Path

args = sys.argv[1:]
cmd = args[0] if args else ""
log_file = Path(os.environ["FAKE_HELPER_LOG"])
connected = json.loads(os.environ.get("FAKE_CONNECTED_FOLDERS", "[]"))

def canon(p):
    return os.path.realpath(os.path.expanduser(p))

def best_root(target):
    tc = canon(target)
    best = ""
    for r in connected:
        rc = canon(r)
        if rc in ("/", "/Users", "/tmp", "/private/tmp"):
            continue
        if tc == rc or tc.startswith(rc + "/"):
            if len(rc) > len(best):
                best = rc
    return best

def arg_val(flag, default=""):
    if flag in args:
        i = args.index(flag)
        if i + 1 < len(args):
            return args[i + 1]
    return default

if cmd == "resolve-mount":
    target = canon(arg_val("--dir"))
    best = best_root(target)
    mode = "exact" if best == target and best else ("parent" if best else "unconnected")
    print(json.dumps({
        "ok": True,
        "code": 0,
        "folder_mode": mode,
        "mount_dir": best,
        "target_dir": target,
        "connected_folders": [canon(c) for c in connected],
    }, ensure_ascii=False))
    sys.exit(0)

if cmd == "connect-folder":
    target = canon(arg_val("--dir"))
    t0 = time.time()
    already = target in [canon(c) for c in connected]
    with log_file.open("a", encoding="utf-8") as f:
        f.write(json.dumps({"cmd": cmd, "dir": target, "already": already, "t0": t0}, ensure_ascii=False) + "\n")
    print(json.dumps({
        "ok": True,
        "code": 0,
        "message": "already" if already else "added",
        "folder_mode": "already_connected" if already else "added",
        "mount_dir": target,
        "target_dir": target,
        "foreground_sec": 0.0 if already else 1.2,
    }, ensure_ascii=False))
    sys.exit(0)

if cmd == "dispatch":
    t0 = time.time()
    prompt = arg_val("--prompt")
    delay = float(os.environ.get("FAKE_DISPATCH_DELAY", "0"))
    slow_marker = os.environ.get("FAKE_SLOW_DISPATCH_MARKER", "")
    if slow_marker and slow_marker in prompt:
        delay = float(os.environ.get("FAKE_SLOW_DISPATCH_DELAY", str(delay)))
    if delay > 0:
        time.sleep(delay)
    t1 = time.time()
    target = canon(arg_val("--dir"))
    mount = arg_val("--mount-dir")
    allow_open = "--allow-open-panel" in args
    allow_folder_menu = "--allow-folder-menu" in args
    preferred_convs = [args[i + 1] for i in range(len(args) - 1) if args[i] == "--preferred-conv"]
    excluded_convs = [args[i + 1] for i in range(len(args) - 1) if args[i] == "--exclude-conv"]
    rec = {
        "cmd": cmd,
        "dir": target,
        "mount_dir": mount,
        "prompt": prompt,
        "model": arg_val("--model"),
        "allow_open_panel": allow_open,
        "allow_folder_menu": allow_folder_menu,
        "preferred_convs": preferred_convs,
        "excluded_convs": excluded_convs,
        "t0": t0,
        "t1": t1,
        "pid": os.getpid(),
    }
    with log_file.open("a", encoding="utf-8") as f:
        f.write(json.dumps(rec, ensure_ascii=False) + "\n")

    dcnt_f = log_file.with_suffix(".dispatch_count")
    dispatch_cnt = int(dcnt_f.read_text(encoding="utf-8").strip()) if dcnt_f.exists() else 0
    dispatch_cnt += 1
    dcnt_f.write_text(str(dispatch_cnt), encoding="utf-8")

    fail_calls_raw = os.environ.get("FAKE_DISPATCH_FAIL_ON_CALLS", "")
    fail_calls = set(json.loads(fail_calls_raw)) if fail_calls_raw else set()
    if dispatch_cnt in fail_calls:
        fcode = int(os.environ.get("FAKE_DISPATCH_FAIL_CODE", "14"))
        fail_payload = {
            "ok": False,
            "code": fcode,
            "error": f"模拟派发发送失败(call={dispatch_cnt}, code={fcode})" + ("（MAYBE_SENT）" if os.environ.get("FAKE_DISPATCH_FAIL_MAYBE_SENT") == "1" else ""),
            "dispatch_mode": "new_menu" if (not preferred_convs and allow_folder_menu) else "reuse",
        }
        extra_fail_raw = os.environ.get("FAKE_DISPATCH_FAIL_EXTRA_JSON", "").strip()
        if extra_fail_raw:
            fail_payload.update(json.loads(extra_fail_raw))
        print(json.dumps(fail_payload, ensure_ascii=False))
        sys.exit(fcode)

    busy_once_flag = log_file.with_suffix(".busy_once")
    if os.environ.get("FAKE_POOL_BUSY_ONCE") == "1" and not busy_once_flag.exists():
        busy_once_flag.write_text("1", encoding="utf-8")
        print(json.dumps({
            "ok": False,
            "code": 13,
            "error": "all pool slots busy",
            "pool_all_busy": True,
        }, ensure_ascii=False))
        sys.exit(13)

    if os.environ.get("FAKE_POOL_BUSY_ALWAYS") == "1":
        clear_pids_path = os.environ.get("FAKE_CLEAR_PIDS_ON_DISPATCH", "").strip()
        if clear_pids_path:
            Path(clear_pids_path).write_text("", encoding="utf-8")
        print(json.dumps({
            "ok": False,
            "code": 13,
            "error": "all pool slots busy",
            "pool_all_busy": True,
        }, ensure_ascii=False))
        sys.exit(13)

    fake_invalid_convs_raw = os.environ.get("FAKE_DISPATCH_INVALID_CONVS", "").strip()
    if fake_invalid_convs_raw:
        print(json.dumps({
            "ok": False,
            "code": 13,
            "error": "已登记槽位目录不匹配",
            "dispatch_mode": "reuse_failed",
            "pool_all_busy": False,
            "invalid_convs": json.loads(fake_invalid_convs_raw),
        }, ensure_ascii=False))
        sys.exit(13)

    # 立刻模拟 Gemini 把 result.md 写进对应的 .gemini-task/<task_id>/result.md
    # 若设置 FAKE_WAIT_FOR_BACKUP_DISMISS=1 或 FAKE_SKIP_INITIAL_RESULT=1，则先不写 DONE
    wait_dismiss = os.environ.get("FAKE_WAIT_FOR_BACKUP_DISMISS") == "1"
    skip_initial = os.environ.get("FAKE_SKIP_INITIAL_RESULT") == "1"
    partial_initial = os.environ.get("FAKE_INITIAL_PARTIAL_RESULT", "")
    redispatch_done = os.environ.get("FAKE_REDISPATCH_DONE") == "1" and dispatch_cnt >= 2
    if not wait_dismiss:
        task_root = Path(target) / ".gemini-task"
        if task_root.is_dir():
            for sub in sorted(task_root.iterdir()):
                if sub.is_dir() and (sub / "brief.md").is_file():
                    if redispatch_done:
                        prev = (sub / "result.md").read_text(encoding="utf-8") if (sub / "result.md").exists() else ""
                        (sub / "result.md").write_text(prev + f"redispatched_call={dispatch_cnt}\nDONE\n", encoding="utf-8")
                    elif not (sub / "result.md").exists():
                        if partial_initial:
                            (sub / "result.md").write_text(partial_initial, encoding="utf-8")
                        elif not skip_initial:
                            (sub / "result.md").write_text(f"mounted={mount or target}\nDONE\n", encoding="utf-8")

    mode = "existing" if canon(mount) == target else ("parent" if mount else "added")
    backup_skipped = os.environ.get("FAKE_DISPATCH_BACKUP_SKIPPED") == "1"
    simulate_new_menu = os.environ.get("FAKE_SIMULATE_NEW_MENU") == "1"
    if simulate_new_menu and not preferred_convs:
        if not allow_folder_menu:
            print(json.dumps({
                "ok": False,
                "code": 13,
                "error": "no idle conv and allow_folder_menu not set",
                "dispatch_mode": "reuse_failed",
                "pool_all_busy": False,
            }, ensure_ascii=False))
            sys.exit(13)
        cnt_f = log_file.with_suffix(".new_menu_count")
        cnt = int(cnt_f.read_text(encoding="utf-8").strip()) if cnt_f.exists() else 0
        cnt += 1
        cnt_f.write_text(str(cnt), encoding="utf-8")
        conv_id = f"sidebar.conversation.c_new{cnt:03d}"
        new_menu_out = {
            "ok": True,
            "code": 0,
            "folder_mode": mode,
            "mount_dir": mount or target,
            "target_dir": target,
            "foreground_sec": 0.0,
            "prev_app": "Claude",
            "backup_skipped": backup_skipped,
            "conv_id": conv_id,
            "dispatch_mode": "new_menu",
            "desktop_restored": True,
            "gemini_prev_state": os.environ.get("FAKE_GEMINI_PREV_STATE", "minimized"),
            "restore_steps": ["minimize_gemini", "reactivate_prev_app", "restore_prev_focus"],
            "restore_sec": 0.05,
        }
        req_model = arg_val("--model")
        if req_model:
            new_menu_out.update({"model_tier": req_model, "model_readable": True, "model_changed": True})
        print(json.dumps(new_menu_out, ensure_ascii=False))
        sys.exit(0)

    conv_id = preferred_convs[0] if (simulate_new_menu and preferred_convs) else os.environ.get("FAKE_CONV_ID", "sidebar.conversation.c_fake001")
    req_model = arg_val("--model")
    dispatch_out = {
        "ok": True,
        "code": 0,
        "folder_mode": mode,
        "mount_dir": mount or target,
        "target_dir": target,
        "foreground_sec": 0.0 if mount else 2.5,
        "prev_app": "Claude",
        "backup_skipped": backup_skipped,
        "conv_id": conv_id,
        "dispatch_mode": "reuse",
    }
    if req_model:
        dispatch_out["model_tier"] = req_model
        dispatch_out["model_readable"] = True
        dispatch_out["model_changed"] = True
    print(json.dumps(dispatch_out, ensure_ascii=False))
    sys.exit(0)

if cmd == "prepare-pool-slot":
    target = canon(arg_val("--dir"))
    prep_fail_raw = os.environ.get("FAKE_PREPARE_POOL_FAIL_JSON", "").strip()
    if prep_fail_raw:
        payload = json.loads(prep_fail_raw)
        fcode = int(payload.get("code", 11))
        print(json.dumps(payload, ensure_ascii=False))
        sys.exit(fcode)
    cnt_f = log_file.with_suffix(".prep_count")
    cnt = int(cnt_f.read_text(encoding="utf-8").strip()) if cnt_f.exists() else 0
    cnt += 1
    cnt_f.write_text(str(cnt), encoding="utf-8")
    cid = f"sidebar.conversation.c_pool{cnt:03d}"
    prep_model = arg_val("--model")
    with log_file.open("a", encoding="utf-8") as f:
        f.write(json.dumps({"cmd": cmd, "dir": target, "conv_id": cid, "model": prep_model}, ensure_ascii=False) + "\n")
    payload = {
        "ok": True,
        "code": 0,
        "mount_dir": target,
        "target_dir": target,
        "conv_id": cid,
        "dispatch_mode": "prepare_pool",
    }
    if prep_model:
        payload["model_tier"] = prep_model
        payload["model_readable"] = True
        payload["model_changed"] = True
    print(json.dumps(payload, ensure_ascii=False))
    sys.exit(0)

if cmd == "dismiss-backup-prompt":
    count_file = log_file.with_suffix(".dismiss_count")
    cnt = int(count_file.read_text(encoding="utf-8").strip()) if count_file.exists() else 0
    cnt += 1
    count_file.write_text(str(cnt), encoding="utf-8")
    hit_on = int(os.environ.get("FAKE_DISMISS_HIT_ON_CALL", "0"))
    skipped = (hit_on > 0 and cnt == hit_on)
    with log_file.open("a", encoding="utf-8") as f:
        f.write(json.dumps({"cmd": cmd, "call": cnt, "backup_skipped": skipped, "t": time.time()}, ensure_ascii=False) + "\n")
    if skipped and os.environ.get("FAKE_DISMISS_UNBLOCK_DIR"):
        task_root = Path(os.environ["FAKE_DISMISS_UNBLOCK_DIR"]) / ".gemini-task"
        if task_root.is_dir():
            for sub in sorted(task_root.iterdir()):
                if sub.is_dir() and (sub / "brief.md").is_file() and not (sub / "result.md").exists():
                    (sub / "result.md").write_text("unblocked_after_backup_skip\nDONE\n", encoding="utf-8")
    print(json.dumps({
        "ok": True,
        "code": 0,
        "backup_skipped": skipped,
        "message": "skipped" if skipped else "none",
    }, ensure_ascii=False))
    sys.exit(0)

if cmd == "conv-status":
    cid = arg_val("--conv-id")
    cnt_f = log_file.with_suffix(".conv_status_count")
    cnt = int(cnt_f.read_text(encoding="utf-8").strip()) if cnt_f.exists() else 0
    cnt += 1
    cnt_f.write_text(str(cnt), encoding="utf-8")
    by_id_raw = os.environ.get("FAKE_CONV_STATUS_BY_ID", "")
    by_id = json.loads(by_id_raw) if by_id_raw else {}
    seq_raw = os.environ.get("FAKE_CONV_STATUS_SEQ", "")
    seq = json.loads(seq_raw) if seq_raw else ["idle"]
    state_tok = by_id.get(cid, seq[min(cnt - 1, len(seq) - 1)])
    conv_found = state_tok != "not_found"
    scrolled = state_tok == "scrolled_idle"
    scroll_before = float(os.environ.get("FAKE_SCROLL_BEFORE", "0.12"))
    scroll_after = scroll_before
    tool_allowed = state_tok == "tool_confirmation" and "--allow-tool-confirmation" in args
    needs_attention = state_tok in ("needs_attention", "tool_confirmation")
    in_progress = state_tok in ("busy", "busy_and_done")
    with log_file.open("a", encoding="utf-8") as f:
        f.write(json.dumps({
            "cmd": cmd,
            "conv_id": cid,
            "call": cnt,
            "conv_found": conv_found,
            "in_progress": in_progress,
            "needs_attention": needs_attention,
            "sidebar_scrolled": scrolled,
            "sidebar_scroll_before": scroll_before,
            "sidebar_scroll_after": scroll_after,
            "tok": state_tok,
            "tool_allowed": tool_allowed,
            "t": time.time(),
        }, ensure_ascii=False) + "\n")
    if state_tok in ("busy_and_done", "idle_with_file_progress", "idle_with_result_grow") and os.environ.get("FAKE_CONTINUE_RESULT_DIR"):
        task_root = Path(os.environ["FAKE_CONTINUE_RESULT_DIR"]) / ".gemini-task"
        if task_root.is_dir():
            for sub in sorted(task_root.iterdir()):
                if sub.is_dir() and (sub / "brief.md").is_file():
                    if state_tok == "busy_and_done":
                        (sub / "result.md").write_text("finished_while_busy\nDONE\n", encoding="utf-8")
                    elif state_tok == "idle_with_result_grow":
                        prev = (sub / "result.md").read_text(encoding="utf-8") if (sub / "result.md").exists() else ""
                        (sub / "result.md").write_text(prev + f"step-{cnt}\n", encoding="utf-8")
                    else:
                        (sub / "upload-progress.txt").write_text("fixture", encoding="utf-8")
    conv_status_payload = {
        "ok": True,
        "code": 0,
        "gemini_running": True,
        "conv_id": cid,
        "conv_found": conv_found,
        "in_progress": in_progress,
        "needs_attention": needs_attention,
        "tool_allowed": "Start Process" if tool_allowed else None,
        "sidebar_busy": in_progress,
        "has_stop_button": in_progress,
        "sidebar_desc": "任务，需要注意" if needs_attention else ("任务，进行中" if in_progress else ("任务" if conv_found else "")),
        "sidebar_scrolled": scrolled,
        "sidebar_scroll_before": scroll_before,
        "sidebar_scroll_after": scroll_after,
    }
    conv_status_extra_raw = os.environ.get("FAKE_CONV_STATUS_EXTRA_JSON", "")
    if conv_status_extra_raw:
        conv_status_payload.update(json.loads(conv_status_extra_raw))
    print(json.dumps(conv_status_payload, ensure_ascii=False))
    sys.exit(0)

if cmd == "continue-conv":
    cid = arg_val("--conv-id")
    mount = arg_val("--mount-dir")
    prompt = arg_val("--prompt")
    cnt_f = log_file.with_suffix(".continue_count")
    cnt = int(cnt_f.read_text(encoding="utf-8").strip()) if cnt_f.exists() else 0
    cnt += 1
    cnt_f.write_text(str(cnt), encoding="utf-8")
    press_err = os.environ.get("FAKE_CONTINUE_PRESS_ERR", "")
    already_selected = os.environ.get("FAKE_CONTINUE_ALREADY_SELECTED", "0") == "1"
    scrolled = os.environ.get("FAKE_CONTINUE_SCROLLED", "0") == "1"
    scroll_before = float(os.environ.get("FAKE_SCROLL_BEFORE", "0.12"))
    scroll_after = scroll_before
    press_failed_unselected = bool(press_err) and not already_selected
    with log_file.open("a", encoding="utf-8") as f:
        f.write(json.dumps({
            "cmd": cmd,
            "conv_id": cid,
            "mount_dir": mount,
            "prompt": prompt,
            "model": arg_val("--model"),
            "call": cnt,
            "press_err": press_err,
            "already_selected": already_selected,
            "sidebar_scrolled": scrolled,
            "sidebar_scroll_before": scroll_before,
            "sidebar_scroll_after": scroll_after,
            "t": time.time(),
        }, ensure_ascii=False) + "\n")
    continue_fail_raw = os.environ.get("FAKE_CONTINUE_FAIL_JSON", "")
    if continue_fail_raw:
        fail_payload = json.loads(continue_fail_raw)
        fail_payload.setdefault("ok", False)
        fail_code = int(fail_payload.get("code", 11))
        fail_payload["code"] = fail_code
        fail_payload.setdefault("conv_id", cid)
        fail_payload.setdefault("continued", False)
        print(json.dumps(fail_payload, ensure_ascii=False))
        sys.exit(fail_code)
    if os.environ.get("FAKE_CONTINUE_FAIL_CODE0") == "1":
        print(json.dumps({
            "ok": True,
            "code": 0,
            "mount_dir": mount,
            "conv_id": cid,
            "conv_found": True,
            "in_progress": False,
            "continued": False,
        }, ensure_ascii=False))
        sys.exit(0)
    if press_failed_unselected:
        print(json.dumps({
            "ok": False,
            "code": 14,
            "error": f"后台切换到会话 {cid} 失败（AXError {press_err}）",
            "mount_dir": mount,
            "conv_id": cid,
            "conv_found": True,
            "continued": False,
            "press_fallback_selected": False,
            "sidebar_scrolled": scrolled,
            "sidebar_scroll_before": scroll_before,
            "sidebar_scroll_after": scroll_after,
        }, ensure_ascii=False))
        sys.exit(14)
    if os.environ.get("FAKE_CONTINUE_MAYBE_SENT") == "1":
        print(json.dumps({
            "ok": False,
            "code": 14,
            "error": "后台点击发送按钮后输入框未清空，任务可能已发出（MAYBE_SENT），为避免重复发送不再重试",
            "mount_dir": mount,
            "conv_id": cid,
            "conv_found": True,
            "continued": False,
        }, ensure_ascii=False))
        sys.exit(14)
    if os.environ.get("FAKE_CONTINUE_MOUNT_MISMATCH") == "1":
        print(json.dumps({
            "ok": False,
            "code": 13,
            "error": f"防串话护栏拦截：会话 {cid} 正文未包含本件挂载路径 {mount} 或目录标签不匹配，拒绝发送续跑提示",
            "mount_dir": mount,
            "conv_id": cid,
            "conv_found": True,
            "continued": False,
        }, ensure_ascii=False))
        sys.exit(13)
    done_on = int(os.environ.get("FAKE_CONTINUE_DONE_ON_CALL", "0"))
    if done_on > 0 and cnt >= done_on and os.environ.get("FAKE_CONTINUE_RESULT_DIR"):
        base_dir = Path(os.environ["FAKE_CONTINUE_RESULT_DIR"])
        extra_file = os.environ.get("FAKE_CONTINUE_CREATE_FILE", "")
        if extra_file:
            (base_dir / extra_file).write_text("created by followup\n", encoding="utf-8")
        task_root = base_dir / ".gemini-task"
        if task_root.is_dir():
            for sub in sorted(task_root.iterdir()):
                if sub.is_dir() and (sub / "brief.md").is_file():
                    custom_text = os.environ.get("FAKE_CONTINUE_WRITE_RESULT_TEXT", "")
                    if custom_text:
                        (sub / "result.md").write_text(custom_text, encoding="utf-8")
                    else:
                        prev = (sub / "result.md").read_text(encoding="utf-8") if (sub / "result.md").exists() else ""
                        (sub / "result.md").write_text(prev + f"continued_call={cnt}\nDONE\n", encoding="utf-8")
    print(json.dumps({
        "ok": True,
        "code": 0,
        "gemini_running": True,
        "conv_id": cid,
        "mount_dir": mount,
        "conv_found": True,
        "in_progress": False,
        "continued": True,
        "press_fallback_selected": bool(press_err) and already_selected,
        "sidebar_scrolled": scrolled,
        "sidebar_scroll_before": scroll_before,
        "sidebar_scroll_after": scroll_after,
        "backup_skipped": False,
        "message": "continued",
    }, ensure_ascii=False))
    sys.exit(0)

if cmd == "click-stop" and os.environ.get("FAKE_CLICK_STOP_UNSUPPORTED") != "1":
    cid = arg_val("--conv-id")
    with log_file.open("a", encoding="utf-8") as f:
        f.write(json.dumps({"cmd": "click-stop", "conv_id": cid, "t": time.time()}, ensure_ascii=False) + "\n")
    print(json.dumps({
        "ok": True,
        "code": 0,
        "gemini_running": True,
        "conv_id": cid,
        "conv_found": True,
        "in_progress": False,
        "has_stop_button": False,
        "stopped": True,
        "message": "click-stopped",
    }, ensure_ascii=False))
    sys.exit(0)

if cmd == "stop-conv":
    cid = arg_val("--conv-id")
    with log_file.open("a", encoding="utf-8") as f:
        f.write(json.dumps({"cmd": "stop-conv", "conv_id": cid, "t": time.time()}, ensure_ascii=False) + "\n")
    print(json.dumps({
        "ok": True,
        "code": 0,
        "gemini_running": True,
        "conv_id": cid,
        "conv_found": True,
        "in_progress": False,
        "has_stop_button": False,
        "stopped": True,
        "message": "stopped",
    }, ensure_ascii=False))
    sys.exit(0)

if cmd == "rename-conv":
    cid = arg_val("--conv-id")
    title = arg_val("--title")
    with log_file.open("a", encoding="utf-8") as f:
        f.write(json.dumps({"cmd": "rename-conv", "conv_id": cid, "title": title, "t": time.time()}, ensure_ascii=False) + "\n")
    if os.environ.get("FAKE_RENAME_FAIL") == "1":
        print(json.dumps({
            "ok": False,
            "code": 14,
            "error": "侧边栏会话菜单未找到「重命名/Rename」菜单项，已取消不盲点",
            "conv_id": cid,
            "conv_found": True,
            "renamed": False,
        }, ensure_ascii=False))
        sys.exit(14)
    print(json.dumps({
        "ok": True,
        "code": 0,
        "gemini_running": True,
        "conv_id": cid,
        "conv_found": True,
        "renamed": True,
        "conv_title": title,
        "sidebar_desc": title,
    }, ensure_ascii=False))
    sys.exit(0)

if cmd == "read-model":
    readable = os.environ.get("FAKE_MODEL_READABLE", "0") == "1"
    tier = os.environ.get("FAKE_MODEL_TIER", "")
    with log_file.open("a", encoding="utf-8") as f:
        f.write(json.dumps({"cmd": "read-model", "model_readable": readable, "model_tier": tier}, ensure_ascii=False) + "\n")
    print(json.dumps({
        "ok": True,
        "code": 0,
        "model_readable": readable,
        "model_tier": tier,
        "message": "readable" if readable else "Gemini.app 当前 AX 树未暴露模型/思考档位控件，读不到",
    }, ensure_ascii=False))
    sys.exit(0)

print(json.dumps({"ok": False, "code": 2, "error": f"unknown cmd {cmd}"}))
sys.exit(2)
'''


class TestGeminiAppRunBackground(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="gapp-bg-test-")
        self.root = Path(self.tmp.name).resolve()
        self.state_dir = self.root / "state"
        self.log_file = self.root / "helper.jsonl"
        self.fake_helper = self.root / "fake-helper"
        self.fake_helper.write_text(FAKE_HELPER_PY, encoding="utf-8")
        self.fake_helper.chmod(0o755)

        self.parent_a = self.root / "parent_work_a"
        self.child_a = self.parent_a / "work" / "1210" / "sandbox1"
        self.deeper_a = self.parent_a / "work" / "1210"
        self.unconnected = self.root / "outside_dir"
        for d in (self.child_a, self.unconnected):
            d.mkdir(parents=True, exist_ok=True)
        self.brief = self.root / "task.md"
        self.brief.write_text("测试任务书\n", encoding="utf-8")

    def tearDown(self):
        self.tmp.cleanup()

    def _base_env(self, connected=None, extra=None):
        env = dict(os.environ)
        env["GEMINI_APP_RUN_STATE_DIR"] = str(self.state_dir)
        env["GEMINI_APP_RUN_HELPER_BIN"] = str(self.fake_helper)
        env["FAKE_HELPER_LOG"] = str(self.log_file)
        env["FAKE_CONNECTED_FOLDERS"] = json.dumps([str(p) for p in (connected or [])])
        env.pop("GEMINI_APP_RUN_ALLOW_OPEN_PANEL", None)
        env.pop("GEMINI_APP_RUN_ALLOW_FOLDER_MENU", None)
        env.pop("GEMINI_APP_RUN_RESERVE_SEC", None)
        for k in (
            "GEMINI_APP_RUN_ALLOW_OPEN_PANEL",
            "GEMINI_APP_RUN_ALLOW_FOLDER_MENU",
            "GEMINI_APP_STEER_FILE",
            "GEMINI_APP_ACTIVE_WINDOW_SECS",
            "GEMINI_APP_ACTIVITY_FILE",
            "GEMINI_APP_EXTEND_STEP_SECS",
            "GEMINI_APP_TIMING_FILE",
            "GEMINI_APP_QUALITY_GATE",
            "GEMINI_APP_BRIEF_FIRST_LINE",
            "GEMINI_APP_RUN_PLIST",
            "GEMINI_APP_RUN_ACCOUNT_CONFIG",
            "GEMINI_APP_RUN_USER_ALIAS",
        ):
            env.pop(k, None)
        if extra:
            env.update(extra)
        return env

    def _read_logs(self):
        if not self.log_file.exists():
            return []
        return [json.loads(line) for line in self.log_file.read_text(encoding="utf-8").splitlines() if line.strip()]

    @staticmethod
    def _encode_pb_varint(value):
        out = bytearray()
        while True:
            b = value & 0x7F
            value >>= 7
            if value:
                out.append(b | 0x80)
            else:
                out.append(b)
                return bytes(out)

    @classmethod
    def _encode_pb_len_field(cls, field_num, payload):
        tag = cls._encode_pb_varint((field_num << 3) | 2)
        return tag + cls._encode_pb_varint(len(payload)) + payload

    @classmethod
    def _encode_account_config(cls, active_alias=None, stored_aliases=(), extra_bytes=b""):
        buf = bytearray(extra_bytes)
        if active_alias is not None:
            buf.extend(cls._encode_pb_len_field(4, active_alias.encode("utf-8")))
        for alias in stored_aliases:
            acct_msg = cls._encode_pb_len_field(1, alias.encode("utf-8")) + b"\x10\x02"
            buf.extend(cls._encode_pb_len_field(6, acct_msg))
        return bytes(buf)

    @staticmethod
    def _make_macos_bookmarks(paths):
        jxa = r'''
ObjC.import('Foundation');
function run(argv) {
  var out = {};
  for (var i = 0; i < argv.length; i++) {
    var p = argv[i];
    var url = $.NSURL.fileURLWithPath(p);
    var err = Ref();
    var data = url.bookmarkDataWithOptionsIncludingResourceValuesForKeysRelativeToURLError(0, $(), $(), err);
    if (!data || data.isNil()) {
      throw new Error("bookmark failed for " + p);
    }
    out[p] = ObjC.unwrap(data.base64EncodedStringWithOptions(0));
  }
  return JSON.stringify(out);
}
'''
        res = subprocess.run(
            ["osascript", "-l", "JavaScript", "-e", jxa, "--", *[str(p) for p in paths]],
            capture_output=True, text=True, check=True,
        )
        raw_map = json.loads(res.stdout)
        return {k: base64.b64decode(v) for k, v in raw_map.items()}

    def test_native_helper_resolve_mount_with_test_plist(self):
        """原生编译后的 gemini-ax-helper resolve-mount 正确解析最深父目录、精确匹配与未连接拒绝。"""
        self.assertTrue(HELPER_BIN.exists(), f"未编译 {HELPER_BIN}")
        plist_path = self.root / "fake.plist"
        with open(plist_path, "wb") as f:
            plistlib.dump({
                "test_connected_folders": [
                    "/",
                    "/Users",
                    str(self.parent_a),
                    str(self.deeper_a),
                ],
                "user1_connected_folders_bookmarks": {
                    "BAD-UUID": b"not-a-valid-bookmark",
                },
            }, f)

        env = dict(os.environ, GEMINI_APP_RUN_PLIST=str(plist_path))
        env.pop("GEMINI_APP_RUN_ACCOUNT_CONFIG", None)
        env.pop("GEMINI_APP_RUN_USER_ALIAS", None)
        # 1) 命中更深父目录 deeper_a（优先于 parent_a）
        p1 = subprocess.run(
            [str(HELPER_BIN), "resolve-mount", "--dir", str(self.child_a)],
            env=env, capture_output=True, text=True, check=True,
        )
        d1 = json.loads(p1.stdout.strip())
        self.assertEqual(d1["folder_mode"], "parent")
        self.assertEqual(d1["mount_dir"], str(self.deeper_a))

        # 2) 精确匹配 deeper_a
        p2 = subprocess.run(
            [str(HELPER_BIN), "resolve-mount", "--dir", str(self.deeper_a)],
            env=env, capture_output=True, text=True, check=True,
        )
        d2 = json.loads(p2.stdout.strip())
        self.assertEqual(d2["folder_mode"], "exact")
        self.assertEqual(d2["mount_dir"], str(self.deeper_a))

        # 3) 根目录与 /Users 被安全护栏忽略，未连接目录返回 unconnected
        p3 = subprocess.run(
            [str(HELPER_BIN), "resolve-mount", "--dir", str(self.unconnected)],
            env=env, capture_output=True, text=True, check=True,
        )
        d3 = json.loads(p3.stdout.strip())
        self.assertEqual(d3["folder_mode"], "unconnected")
        self.assertEqual(d3["mount_dir"], "")

    def test_native_helper_multi_account_active_user_isolation(self):
        """多账号 plist 下按 account_config 的 active_user_alias 精确读取当前账号书签，不串读其他账号目录。"""
        self.assertTrue(HELPER_BIN.exists(), f"未编译 {HELPER_BIN}")
        bms = self._make_macos_bookmarks([self.parent_a, self.deeper_a, self.unconnected])
        plist_path = self.root / "multi_account.plist"
        with open(plist_path, "wb") as f:
            plistlib.dump({
                # 模拟真实多账号场景：user1 无已连目录，user2 与 user3 各自有不同已连目录
                "user2_connected_folders_bookmarks": {
                    "UUID-U2-DEEPER": bms[str(self.deeper_a)],
                    "UUID-U2-OTHER": bms[str(self.unconnected)],
                },
                "user3_connected_folders_bookmarks": {
                    "UUID-U3-PARENT": bms[str(self.parent_a)],
                },
            }, f)

        cfg_user3 = self.root / "account_config_user3"
        cfg_user3.write_bytes(self._encode_account_config("user3", ("user1", "user2", "user3")))
        base_env = dict(os.environ, GEMINI_APP_RUN_PLIST=str(plist_path))
        base_env.pop("GEMINI_APP_RUN_ACCOUNT_CONFIG", None)
        base_env.pop("GEMINI_APP_RUN_USER_ALIAS", None)

        # 1) 当前登录 user3：命中 user3 的 parent_a，不误用 user2 更深的 deeper_a，也不泄露 user2 的 unconnected
        env_u3 = dict(base_env, GEMINI_APP_RUN_ACCOUNT_CONFIG=str(cfg_user3))
        r1 = subprocess.run(
            [str(HELPER_BIN), "resolve-mount", "--dir", str(self.child_a)],
            env=env_u3, capture_output=True, text=True, check=True,
        )
        d1 = json.loads(r1.stdout.strip())
        self.assertEqual(d1["active_user_alias"], "user3")
        self.assertEqual(d1["folder_mode"], "parent")
        self.assertEqual(d1["mount_dir"], str(self.parent_a))
        self.assertEqual(d1["connected_folders"], [str(self.parent_a)])

        r2 = subprocess.run(
            [str(HELPER_BIN), "resolve-mount", "--dir", str(self.unconnected)],
            env=env_u3, capture_output=True, text=True, check=True,
        )
        d2 = json.loads(r2.stdout.strip())
        self.assertEqual(d2["active_user_alias"], "user3")
        self.assertEqual(d2["folder_mode"], "unconnected")

        # 2) 当前登录 user1（无任何已连目录键）：严格返回空，不串读 user2/user3
        cfg_user1 = self.root / "account_config_user1"
        cfg_user1.write_bytes(self._encode_account_config("user1", ("user1", "user2", "user3")))
        env_u1 = dict(base_env, GEMINI_APP_RUN_ACCOUNT_CONFIG=str(cfg_user1))
        r3 = subprocess.run(
            [str(HELPER_BIN), "resolve-mount", "--dir", str(self.child_a)],
            env=env_u1, capture_output=True, text=True, check=True,
        )
        d3 = json.loads(r3.stdout.strip())
        self.assertEqual(d3["active_user_alias"], "user1")
        self.assertEqual(d3["folder_mode"], "unconnected")
        self.assertEqual(d3["connected_folders"], [])

        # 3) 环境变量 GEMINI_APP_RUN_USER_ALIAS 显式覆盖 account_config
        env_override = dict(env_u3, GEMINI_APP_RUN_USER_ALIAS="user2")
        r4 = subprocess.run(
            [str(HELPER_BIN), "resolve-mount", "--dir", str(self.child_a)],
            env=env_override, capture_output=True, text=True, check=True,
        )
        d4 = json.loads(r4.stdout.strip())
        self.assertEqual(d4["active_user_alias"], "user2")
        self.assertEqual(d4["folder_mode"], "parent")
        self.assertEqual(d4["mount_dir"], str(self.deeper_a))

    def test_native_helper_multi_account_fallback_without_account_config(self):
        """account_config 缺失、损坏或未指定时，回退扫描 plist 中所有 *_connected_folders_bookmarks 键。"""
        self.assertTrue(HELPER_BIN.exists(), f"未编译 {HELPER_BIN}")
        bms = self._make_macos_bookmarks([self.parent_a])
        plist_path = self.root / "only_user3.plist"
        with open(plist_path, "wb") as f:
            plistlib.dump({
                "user3_connected_folders_bookmarks": {
                    "UUID-U3-PARENT": bms[str(self.parent_a)],
                },
            }, f)

        base_env = dict(os.environ, GEMINI_APP_RUN_PLIST=str(plist_path))
        base_env.pop("GEMINI_APP_RUN_ACCOUNT_CONFIG", None)
        base_env.pop("GEMINI_APP_RUN_USER_ALIAS", None)

        # 1) 仅设 GEMINI_APP_RUN_PLIST（未指定 account_config）：不读宿主机真实 account_config，直接回退扫描
        r1 = subprocess.run(
            [str(HELPER_BIN), "resolve-mount", "--dir", str(self.child_a)],
            env=base_env, capture_output=True, text=True, check=True,
        )
        d1 = json.loads(r1.stdout.strip())
        self.assertNotIn("active_user_alias", d1)
        self.assertEqual(d1["folder_mode"], "parent")
        self.assertEqual(d1["mount_dir"], str(self.parent_a))

        # 2) GEMINI_APP_RUN_ACCOUNT_CONFIG 指向不存在文件：安全回退
        env_missing = dict(base_env, GEMINI_APP_RUN_ACCOUNT_CONFIG=str(self.root / "does_not_exist"))
        r2 = subprocess.run(
            [str(HELPER_BIN), "resolve-mount", "--dir", str(self.child_a)],
            env=env_missing, capture_output=True, text=True, check=True,
        )
        d2 = json.loads(r2.stdout.strip())
        self.assertEqual(d2["folder_mode"], "parent")
        self.assertEqual(d2["mount_dir"], str(self.parent_a))

        # 3) GEMINI_APP_RUN_ACCOUNT_CONFIG 内容截断/损坏：不崩溃，安全回退
        bad_cfg = self.root / "corrupt_account_config"
        bad_cfg.write_bytes(b"\x22\x10short")
        env_corrupt = dict(base_env, GEMINI_APP_RUN_ACCOUNT_CONFIG=str(bad_cfg))
        r3 = subprocess.run(
            [str(HELPER_BIN), "resolve-mount", "--dir", str(self.child_a)],
            env=env_corrupt, capture_output=True, text=True, check=True,
        )
        d3 = json.loads(r3.stdout.strip())
        self.assertEqual(d3["folder_mode"], "parent")
        self.assertEqual(d3["mount_dir"], str(self.parent_a))

    def test_native_helper_account_config_protobuf_wire_types(self):
        """account_config 解析器兼容 varint/fixed64/fixed32 未知字段以及重复 field 4（last-one-wins）。"""
        self.assertTrue(HELPER_BIN.exists(), f"未编译 {HELPER_BIN}")
        bms = self._make_macos_bookmarks([self.parent_a, self.deeper_a])
        plist_path = self.root / "wire_types.plist"
        with open(plist_path, "wb") as f:
            plistlib.dump({
                "user1_connected_folders_bookmarks": {"U1": bms[str(self.deeper_a)]},
                "user3_connected_folders_bookmarks": {"U3": bms[str(self.parent_a)]},
            }, f)

        # field 1 (varint=300), field 2 (fixed64), first field 4="user1", field 5 (fixed32), second field 4="user3"
        extra = (
            self._encode_pb_varint((1 << 3) | 0) + self._encode_pb_varint(300)
            + self._encode_pb_varint((2 << 3) | 1) + (b"\x01" * 8)
            + self._encode_pb_len_field(4, b"user1")
            + self._encode_pb_varint((5 << 3) | 5) + (b"\x02" * 4)
        )
        cfg = self.root / "account_config_wire"
        cfg.write_bytes(self._encode_account_config("user3", ("user1", "user3"), extra_bytes=extra))

        env = dict(
            os.environ,
            GEMINI_APP_RUN_PLIST=str(plist_path),
            GEMINI_APP_RUN_ACCOUNT_CONFIG=str(cfg),
        )
        env.pop("GEMINI_APP_RUN_USER_ALIAS", None)
        r = subprocess.run(
            [str(HELPER_BIN), "resolve-mount", "--dir", str(self.child_a)],
            env=env, capture_output=True, text=True, check=True,
        )
        d = json.loads(r.stdout.strip())
        self.assertEqual(d["active_user_alias"], "user3")
        self.assertEqual(d["mount_dir"], str(self.parent_a))
        self.assertEqual(d["connected_folders"], [str(self.parent_a)])

    def test_parent_mount_prompt_uses_relative_subdir_path(self):
        """命中预连父目录时，prompt 携带子目录相对路径与工作目录范围，且 foreground_sec=0。"""
        env = self._base_env(connected=[self.parent_a])
        p = subprocess.run(
            [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief), "--timeout", "1", "--poll", "0.5"],
            env=env, capture_output=True, text=True,
        )
        self.assertEqual(p.returncode, 0, (p.stdout, p.stderr))
        logs = self._read_logs()
        self.assertEqual(len(logs), 1)
        rec = logs[0]
        self.assertEqual(rec["mount_dir"], str(self.parent_a))
        self.assertIn("work/1210/sandbox1/.gemini-task/", rec["prompt"])
        self.assertIn("项目工作目录是 work/1210/sandbox1", rec["prompt"])
        self.assertFalse(rec["allow_open_panel"])
        self.assertIn("占用前台 0.00s", p.stderr)

    def test_exact_mount_keeps_short_prompt(self):
        """精确目录已连接时保持原短开场词格式。"""
        env = self._base_env(connected=[self.child_a])
        p = subprocess.run(
            [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief), "--timeout", "1", "--poll", "0.5"],
            env=env, capture_output=True, text=True,
        )
        self.assertEqual(p.returncode, 0, (p.stdout, p.stderr))
        logs = self._read_logs()
        self.assertEqual(len(logs), 1)
        self.assertTrue(logs[0]["prompt"].startswith("读 .gemini-task/"))

    def test_unconnected_dir_fails_fast_without_touching_ui(self):
        """未命中任何已连接父目录且未传 --allow-open-panel 时直接退 13，不调用 dispatch。"""
        env = self._base_env(connected=[self.parent_a])
        p = subprocess.run(
            [str(CLI_BIN), "--dir", str(self.unconnected), "--brief", str(self.brief), "--timeout", "1"],
            env=env, capture_output=True, text=True,
        )
        self.assertEqual(p.returncode, 13, (p.stdout, p.stderr))
        self.assertIn("setup-roots", p.stderr)
        self.assertEqual(self._read_logs(), [], "未授权目录不应调用 dispatch 碰 UI")

    def test_allow_open_panel_flag_passes_through(self):
        """显式传 --allow-open-panel 时透传给 helper。"""
        env = self._base_env(connected=[self.parent_a])
        p = subprocess.run(
            [
                str(CLI_BIN), "--dir", str(self.unconnected), "--brief", str(self.brief),
                "--timeout", "1", "--poll", "0.5", "--allow-open-panel",
            ],
            env=env, capture_output=True, text=True,
        )
        self.assertEqual(p.returncode, 0, (p.stdout, p.stderr))
        logs = self._read_logs()
        self.assertEqual(len(logs), 1)
        self.assertTrue(logs[0]["allow_open_panel"])

    def test_setup_roots_skips_already_connected(self):
        """setup-roots 对已连接父目录返回 already_connected 且前台耗时 0。"""
        env = self._base_env(connected=[self.parent_a])
        p = subprocess.run(
            [str(CLI_BIN), "setup-roots", str(self.parent_a), str(self.unconnected)],
            env=env, capture_output=True, text=True,
        )
        self.assertEqual(p.returncode, 0, (p.stdout, p.stderr))
        self.assertIn("already_connected", p.stdout)
        self.assertIn("mode=added", p.stdout)

    def test_dispatch_lock_serializes_concurrent_dispatches(self):
        """多进程并发派发时 dispatch.lock 严格串行化 UI 派发阶段（时间区间不交叠）。"""
        env = self._base_env(connected=[self.parent_a], extra={"FAKE_DISPATCH_DELAY": "0.35"})
        procs = [
            subprocess.Popen(
                [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief), "--timeout", "1", "--poll", "0.5"],
                env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            )
            for _ in range(3)
        ]
        try:
            for pr in procs:
                out, err = pr.communicate(timeout=20)
                self.assertEqual(pr.returncode, 0, (out, err))
        finally:
            for pr in procs:
                if pr.poll() is None:
                    pr.kill()

        logs = sorted(self._read_logs(), key=lambda r: r["t0"])
        self.assertEqual(len(logs), 3)
        for i in range(1, len(logs)):
            self.assertGreaterEqual(
                logs[i]["t0"], logs[i - 1]["t1"] - 0.02,
                f"dispatch.lock 未能串行化派发区间：{logs}",
            )

    def test_dispatch_backup_skipped_recorded_in_state(self):
        """派发阶段命中备份上限提示卡片并后台跳过时，状态文件记录 backup_skipped=true 且日志提示已跳过。"""
        env = self._base_env(
            connected=[self.parent_a],
            extra={"FAKE_DISPATCH_BACKUP_SKIPPED": "1"},
        )
        p = subprocess.run(
            [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief), "--timeout", "1", "--poll", "0.5"],
            env=env, capture_output=True, text=True,
        )
        self.assertEqual(p.returncode, 0, (p.stdout, p.stderr))
        self.assertIn("已后台跳过备份上限提示", p.stderr)
        state_files = list((self.state_dir / "tasks").glob("*.json"))
        self.assertEqual(len(state_files), 1)
        st = json.loads(state_files[0].read_text(encoding="utf-8"))
        self.assertTrue(st.get("backup_skipped"))
        self.assertEqual(st.get("backup_skipped_count"), 1)

    def test_polling_loop_dismisses_delayed_backup_prompt(self):
        """派发后才弹出备份上限卡片时，等待轮询定期调用 dismiss-backup-prompt 后台点「继续」并恢复跑完。"""
        env = self._base_env(
            connected=[self.parent_a],
            extra={
                "FAKE_WAIT_FOR_BACKUP_DISMISS": "1",
                "FAKE_DISMISS_HIT_ON_CALL": "2",
                "FAKE_DISMISS_UNBLOCK_DIR": str(self.child_a),
                "GEMINI_APP_RUN_BACKUP_CHECK_SEC": "0.3",
            },
        )
        p = subprocess.run(
            [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief), "--timeout", "1", "--poll", "0.5"],
            env=env, capture_output=True, text=True,
        )
        self.assertEqual(p.returncode, 0, (p.stdout, p.stderr))
        self.assertIn("等待期间检测到备份上限提示", p.stderr)
        logs = self._read_logs()
        dismiss_calls = [r for r in logs if r["cmd"] == "dismiss-backup-prompt"]
        self.assertGreaterEqual(len(dismiss_calls), 2, f"应至少巡检 2 次 dismiss-backup-prompt: {logs}")
        self.assertTrue(any(r["backup_skipped"] for r in dismiss_calls))
        state_files = list((self.state_dir / "tasks").glob("*.json"))
        self.assertEqual(len(state_files), 1)
        st = json.loads(state_files[0].read_text(encoding="utf-8"))
        self.assertTrue(st.get("backup_skipped"))
        self.assertEqual(st.get("backup_skipped_count"), 1)
        result_file = Path(p.stdout.strip())
        self.assertIn("unblocked_after_backup_skip", result_file.read_text(encoding="utf-8"))

    def test_dismiss_backup_prompt_subcommand_cli(self):
        """gemini-app-run dismiss-backup-prompt 子命令正确透传 helper 并输出 JSON。"""
        env = self._base_env(
            connected=[self.parent_a],
            extra={"FAKE_DISMISS_HIT_ON_CALL": "1"},
        )
        p = subprocess.run(
            [str(CLI_BIN), "dismiss-backup-prompt"],
            env=env, capture_output=True, text=True,
        )
        self.assertEqual(p.returncode, 0, (p.stdout, p.stderr))
        data = json.loads(p.stdout.strip())
        self.assertTrue(data["ok"])
        self.assertTrue(data["backup_skipped"])

    def test_pool_lease_reuses_idle_and_excludes_busy_and_other_mount(self):
        """会话复用池防串话：活跃占用与其他父目录会话进 --exclude-conv，空闲同目录进 --preferred-conv，死进程租约自动回收。"""
        self.state_dir.mkdir(parents=True, exist_ok=True)
        other_root = self.root / "other_root"
        other_root.mkdir(parents=True, exist_ok=True)
        pool_file = self.state_dir / "conv_pool.json"
        pool_file.write_text(json.dumps({
            "conversations": {
                "sidebar.conversation.c_busy_live": {
                    "mount_dir": str(self.parent_a),
                    "status": "busy",
                    "busy_pid": os.getpid(),  # 当前测试进程存活，应被排除
                    "turns": 1,
                    "last_used_ts": 100.0,
                },
                "sidebar.conversation.c_stale_dead": {
                    "mount_dir": str(self.parent_a),
                    "status": "busy",
                    "busy_pid": 999999,  # 死 PID，应自动回收成空闲
                    "turns": 1,
                    "last_used_ts": 50.0,
                },
                "sidebar.conversation.c_idle_more_turns": {
                    "mount_dir": str(self.parent_a),
                    "status": "idle",
                    "busy_pid": 0,
                    "turns": 4,
                    "last_used_ts": 200.0,
                },
                "sidebar.conversation.c_other_root": {
                    "mount_dir": str(other_root),
                    "status": "idle",
                    "busy_pid": 0,
                    "turns": 0,
                    "last_used_ts": 10.0,
                },
            }
        }), encoding="utf-8")

        env = self._base_env(
            connected=[self.parent_a, other_root],
            extra={"FAKE_CONV_ID": "sidebar.conversation.c_stale_dead"},
        )
        p = subprocess.run(
            [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief), "--timeout", "1", "--poll", "0.5"],
            env=env, capture_output=True, text=True,
        )
        self.assertEqual(p.returncode, 0, (p.stdout, p.stderr))
        logs = self._read_logs()
        dispatch_logs = [r for r in logs if r["cmd"] == "dispatch"]
        self.assertEqual(len(dispatch_logs), 1, logs)
        rec = dispatch_logs[0]
        # c_stale_dead 轮数=1 排在 c_idle_more_turns(轮数=5) 前面
        self.assertEqual(
            rec["preferred_convs"],
            ["sidebar.conversation.c_stale_dead", "sidebar.conversation.c_idle_more_turns"],
        )
        # 活跃 busy 与其他父目录会话均被排除，杜绝串话与挂错目录
        self.assertIn("sidebar.conversation.c_busy_live", rec["excluded_convs"])
        self.assertIn("sidebar.conversation.c_other_root", rec["excluded_convs"])
        # 任务结束后租约自动释放为 idle，turns 递增
        pool_after = json.loads(pool_file.read_text(encoding="utf-8"))
        e = pool_after["conversations"]["sidebar.conversation.c_stale_dead"]
        self.assertEqual(e["status"], "idle")
        self.assertEqual(e["busy_pid"], 0)
        self.assertEqual(e["turns"], 2)

    def test_pool_all_busy_retries_until_slot_free(self):
        """当池内槽位全忙（pool_all_busy=true）时，派活循环自动等待并重试成功。"""
        env = self._base_env(
            connected=[self.parent_a],
            extra={
                "FAKE_POOL_BUSY_ONCE": "1",
                "GEMINI_APP_POOL_BUSY_RETRY_WAIT_SECS": "0.2",
            },
        )
        p = subprocess.run(
            [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief), "--timeout", "1", "--poll", "0.5"],
            env=env, capture_output=True, text=True,
        )
        self.assertEqual(p.returncode, 0, (p.stdout, p.stderr))
        logs = self._read_logs()
        self.assertEqual(len(logs), 2, f"应先遇到全忙再重试成功：{logs}")

    def test_prepare_pool_and_pool_status_cli(self):
        """prepare-pool 预建槽位写入 conv_pool.json，pool-status 正确展示。"""
        env = self._base_env(connected=[self.parent_a])
        p1 = subprocess.run(
            [str(CLI_BIN), "prepare-pool", "--dir", str(self.parent_a), "--count", "2"],
            env=env, capture_output=True, text=True,
        )
        self.assertEqual(p1.returncode, 0, (p1.stdout, p1.stderr))
        p2 = subprocess.run(
            [str(CLI_BIN), "pool-status"],
            env=env, capture_output=True, text=True,
        )
        self.assertEqual(p2.returncode, 0, (p2.stdout, p2.stderr))
        self.assertIn("sidebar.conversation.c_pool001", p2.stdout)
        self.assertIn("sidebar.conversation.c_pool002", p2.stdout)

    def test_pool_free_subcommand(self):
        """pool-free 毫秒级只读检查挂载父目录是否有 idle 对话：空池/全忙/未连退 1，有 idle 或死 PID 租约退 0，且不触碰 UI。"""
        other_root = self.root / "other_root"
        other_root.mkdir(parents=True, exist_ok=True)
        env = self._base_env(connected=[self.parent_a, other_root])

        # 1) 空池 -> 退 1
        p_empty = subprocess.run(
            [str(CLI_BIN), "pool-free", "--dir", str(self.child_a), "--json"],
            env=env, capture_output=True, text=True,
        )
        self.assertEqual(p_empty.returncode, 1, (p_empty.stdout, p_empty.stderr))
        d_empty = json.loads(p_empty.stdout.strip())
        self.assertFalse(d_empty["ok"])
        self.assertEqual(d_empty["free_count"], 0)
        self.assertEqual(d_empty["mount_dir"], str(self.parent_a))

        # 2) 未连接目录 -> 退 1
        p_unconn = subprocess.run(
            [str(CLI_BIN), "pool-free", "--dir", str(self.unconnected), "--json"],
            env=env, capture_output=True, text=True,
        )
        self.assertEqual(p_unconn.returncode, 1, (p_unconn.stdout, p_unconn.stderr))
        d_unconn = json.loads(p_unconn.stdout.strip())
        self.assertEqual(d_unconn["mount_dir"], "")

        # 3) parent_a 仅有活跃 busy 槽位，other_root 有 idle 槽位 -> parent_a 退 1，other_root 退 0
        self.state_dir.mkdir(parents=True, exist_ok=True)
        pool_file = self.state_dir / "conv_pool.json"
        pool_file.write_text(json.dumps({
            "conversations": {
                "sidebar.conversation.c_live": {
                    "mount_dir": str(self.parent_a),
                    "status": "busy",
                    "busy_pid": os.getpid(),
                    "turns": 1,
                },
                "sidebar.conversation.c_other": {
                    "mount_dir": str(other_root),
                    "status": "idle",
                    "busy_pid": 0,
                    "turns": 0,
                },
            }
        }), encoding="utf-8")

        p_busy = subprocess.run(
            [str(CLI_BIN), "pool-free", "--dir", str(self.child_a)],
            env=env, capture_output=True, text=True,
        )
        self.assertEqual(p_busy.returncode, 1, (p_busy.stdout, p_busy.stderr))

        p_other = subprocess.run(
            [str(CLI_BIN), "pool-free", "--dir", str(other_root)],
            env=env, capture_output=True, text=True,
        )
        self.assertEqual(p_other.returncode, 0, (p_other.stdout, p_other.stderr))

        # 4) 死 PID 的 busy 租约按 idle 算 -> 退 0
        pool_file.write_text(json.dumps({
            "conversations": {
                "sidebar.conversation.c_dead": {
                    "mount_dir": str(self.parent_a),
                    "status": "busy",
                    "busy_pid": 999999,
                    "turns": 1,
                },
            }
        }), encoding="utf-8")
        p_dead = subprocess.run(
            [str(CLI_BIN), "pool-free", "--dir", str(self.child_a), "--json"],
            env=env, capture_output=True, text=True,
        )
        self.assertEqual(p_dead.returncode, 0, (p_dead.stdout, p_dead.stderr))
        d_dead = json.loads(p_dead.stdout.strip())
        self.assertTrue(d_dead["ok"])
        self.assertEqual(d_dead["free_count"], 1)

        # 全程不调用 dispatch / prepare-pool-slot 等 UI 操作
        self.assertEqual(self._read_logs(), [])

    def test_allow_folder_menu_creates_registers_and_releases_pool_slot(self):
        """带上 --allow-folder-menu 或环境变量现开新对话后，应登记进 conv_pool.json 并在完成后释放为 idle，后续派活直接复用；并发现开由 dispatch.lock 串行化。"""
        pool_file = self.state_dir / "conv_pool.json"
        env_base = self._base_env(connected=[self.parent_a], extra={"FAKE_SIMULATE_NEW_MENU": "1", "GEMINI_APP_RUN_RESERVE_SEC": "0"})

        # 1) 空池不带授权 -> 失败退 13
        p_denied = subprocess.run(
            [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief), "--timeout", "1", "--poll", "0.5"],
            env=env_base, capture_output=True, text=True,
        )
        self.assertEqual(p_denied.returncode, 13, (p_denied.stdout, p_denied.stderr))

        # 2) 带 --allow-folder-menu -> 现开 c_new001，登记入池，完成后释放为 idle，turns=1
        p1 = subprocess.run(
            [
                str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief),
                "--timeout", "1", "--poll", "0.5", "--allow-folder-menu",
            ],
            env=env_base, capture_output=True, text=True,
        )
        self.assertEqual(p1.returncode, 0, (p1.stdout, p1.stderr))
        self.assertIn("模式=new_menu", p1.stderr)
        self.assertIn("桌面恢复=True", p1.stderr)
        pool1 = json.loads(pool_file.read_text(encoding="utf-8"))
        self.assertIn("sidebar.conversation.c_new001", pool1["conversations"])
        e1 = pool1["conversations"]["sidebar.conversation.c_new001"]
        self.assertEqual(e1["mount_dir"], str(self.parent_a))
        self.assertEqual(e1["status"], "idle")
        self.assertEqual(e1["busy_pid"], 0)
        self.assertEqual(e1["turns"], 1)

        # 3) 再次派活（即使不带 --allow-folder-menu）直接复用刚入池的 c_new001
        p2 = subprocess.run(
            [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief), "--timeout", "1", "--poll", "0.5"],
            env=env_base, capture_output=True, text=True,
        )
        self.assertEqual(p2.returncode, 0, (p2.stdout, p2.stderr))
        self.assertIn("模式=reuse", p2.stderr)
        pool2 = json.loads(pool_file.read_text(encoding="utf-8"))
        self.assertEqual(pool2["conversations"]["sidebar.conversation.c_new001"]["turns"], 2)

        # 4) 清空池，用环境变量 GEMINI_APP_RUN_ALLOW_FOLDER_MENU=1 并发 2 件现开 -> dispatch.lock 串行化，且两件各登记入池
        pool_file.unlink()
        self.log_file.unlink()
        env_conc = self._base_env(
            connected=[self.parent_a],
            extra={
                "FAKE_SIMULATE_NEW_MENU": "1",
                "GEMINI_APP_RUN_ALLOW_FOLDER_MENU": "1",
                "FAKE_DISPATCH_DELAY": "0.25",
            },
        )
        procs = [
            subprocess.Popen(
                [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief), "--timeout", "1", "--poll", "0.5"],
                env=env_conc, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            )
            for _ in range(2)
        ]
        try:
            for pr in procs:
                out, err = pr.communicate(timeout=20)
                self.assertEqual(pr.returncode, 0, (out, err))
        finally:
            for pr in procs:
                if pr.poll() is None:
                    pr.kill()
        logs = sorted(self._read_logs(), key=lambda r: r["t0"])
        self.assertEqual(len(logs), 2)
        self.assertGreaterEqual(logs[1]["t0"], logs[0]["t1"] - 0.02, f"并发建槽未串行：{logs}")
        pool3 = json.loads(pool_file.read_text(encoding="utf-8"))
        self.assertGreaterEqual(len(pool3["conversations"]), 1)
        for entry in pool3["conversations"].values():
            self.assertEqual(entry["status"], "idle")
            self.assertEqual(entry["busy_pid"], 0)

    def test_desktop_restore_plan_and_state_recording(self):
        """原生 gemini-ax-helper plan-desktop-restore 覆盖 4 种 Gemini 窗口原态与原非 Gemini 焦点恢复，且 CLI 任务状态文件完整记录。"""
        self.assertTrue(HELPER_BIN.exists(), f"未编译 {HELPER_BIN}")
        cases = [
            ("minimized", True, True, ["minimize_gemini", "reactivate_prev_app", "restore_prev_focus"]),
            ("hidden", True, False, ["hide_gemini", "reactivate_prev_app"]),
            ("behind", True, True, ["reactivate_prev_app", "restore_prev_focus"]),
            ("front", False, False, []),
        ]
        for state_name, has_prev, has_focus, expected_steps in cases:
            cmd = [str(HELPER_BIN), "plan-desktop-restore", "--gemini-state", state_name]
            if has_prev:
                cmd.append("--has-prev-app")
            if has_focus:
                cmd.append("--has-prev-focus")
            p = subprocess.run(cmd, capture_output=True, text=True, check=True)
            data = json.loads(p.stdout.strip())
            self.assertTrue(data["ok"], data)
            self.assertEqual(data["gemini_prev_state"], state_name)
            self.assertEqual(data["restore_steps"], expected_steps, (state_name, data))
            self.assertEqual(data["desktop_restored"], bool(expected_steps))

        # 验证 CLI 在 new_menu 派发后把恢复字段落入任务状态 JSON
        env = self._base_env(
            connected=[self.parent_a],
            extra={
                "FAKE_SIMULATE_NEW_MENU": "1",
                "FAKE_GEMINI_PREV_STATE": "hidden",
            },
        )
        p_cli = subprocess.run(
            [
                str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief),
                "--timeout", "1", "--poll", "0.5", "--allow-folder-menu",
            ],
            env=env, capture_output=True, text=True,
        )
        self.assertEqual(p_cli.returncode, 0, (p_cli.stdout, p_cli.stderr))
        state_files = list((self.state_dir / "tasks").glob("*.json"))
        self.assertEqual(len(state_files), 1)
        st = json.loads(state_files[0].read_text(encoding="utf-8"))
        self.assertTrue(st.get("desktop_restored"))
        self.assertEqual(st.get("gemini_prev_state"), "hidden")
        self.assertEqual(st.get("restore_steps"), ["minimize_gemini", "reactivate_prev_app", "restore_prev_focus"])
        self.assertAlmostEqual(st.get("restore_sec"), 0.05, places=3)

    def test_ax_helper_static_safety_invariants(self):
        """静态护栏：ax_helper.swift 与 gemini-app-run 禁止对 Gemini 调用 AXRaise/activate/unhide/NSApp.activate/不带 -g 的 open；仅允许隔离函数 restorePreviousNonGeminiApp 在排除 Gemini 后切回原非 Gemini 应用。"""
        src = HELPER_SRC.read_text(encoding="utf-8")
        cli_src = CLI_BIN.read_text(encoding="utf-8")
        code_only = "\n".join(re.sub(r"//.*", "", ln) for ln in src.splitlines())
        cli_code_only = "\n".join(re.sub(r"#.*", "", ln) for ln in cli_src.splitlines())
        combined = code_only + "\n" + cli_code_only

        # 严格禁止窗口抬升/取消隐藏/NSApp.activate
        self.assertIsNone(re.search(r"AXRaise", combined, re.IGNORECASE), "禁止出现 AXRaise / kAXRaiseAction")
        self.assertIsNone(re.search(r"unhide", combined, re.IGNORECASE), "禁止出现 unhide")
        self.assertIsNone(re.search(r"NSApp\s*\.\s*activate|NSApp\s+activate", combined, re.IGNORECASE), "禁止出现 NSApp activate")

        # 校验唯一允许 activate 的隔离函数 restorePreviousNonGeminiApp 必须显式排除 Gemini，其余任何位置严禁出现 activate
        helper_fn_match = re.search(
            r"func\s+restorePreviousNonGeminiApp\b[^{]*\{(?:[^{}]|\{[^{}]*\})*\}",
            code_only,
            re.DOTALL,
        )
        self.assertIsNotNone(helper_fn_match, "缺少隔离函数 restorePreviousNonGeminiApp")
        helper_fn_body = helper_fn_match.group(0)
        self.assertIn("prevApp.bundleIdentifier != kGeminiBundleID", helper_fn_body, "restorePreviousNonGeminiApp 必须排除 kGeminiBundleID")
        self.assertIn("prevApp.processIdentifier != geminiPID", helper_fn_body, "restorePreviousNonGeminiApp 必须排除 geminiPID")
        code_without_restore_fn = code_only[:helper_fn_match.start()] + code_only[helper_fn_match.end():]
        self.assertIsNone(
            re.search(r"\bactivate\w*", code_without_restore_fn + "\n" + cli_code_only, re.IGNORECASE),
            "除 restorePreviousNonGeminiApp 外，严禁在任何其他位置出现 activate",
        )

        # 检查所有 /usr/bin/open 调用必须携带 -g
        for m in re.finditer(r'runProcess\s*\(\s*"/usr/bin/open"\s*,\s*\[([^\]]*)\]', code_only):
            arg_list = m.group(1)
            self.assertIn('"-g"', arg_list, f"发现不带 -g 的 open 调用：{m.group(0)}")
        self.assertIsNone(re.search(r'\["open"\s*,(?![^\]]*"-g")', cli_code_only), "CLI 中禁止不带 -g 的 open 调用")

        # 禁止模拟鼠标移动
        self.assertNotIn("CGWarpMouseCursorPosition", code_only, "禁止使用 CGWarpMouseCursorPosition 移动鼠标")
        self.assertNotIn("mouseEventSource", code_only, "禁止构造 CGEvent 鼠标事件")

        # 核心功能与护栏保留
        self.assertIn("backup_skipped", code_only, "ax_helper.swift 需在 JSONResult 中输出 backup_skipped")
        self.assertIn("dismiss-backup-prompt", code_only, "ax_helper.swift 需提供 dismiss-backup-prompt 子命令")
        self.assertIn("tab_stop_继续", code_only, "ax_helper.swift 需支持后台点击 tab_stop_继续")
        self.assertIn("selectReusableMountedConversation", code_only, "ax_helper.swift 需支持零弹窗复用已挂载会话")
        self.assertIn("captureDesktopSnapshot", code_only, "ax_helper.swift 需在文件夹菜单建槽前拍摄桌面快照")
        self.assertIn("restoreDesktopAfterFolderMenu", code_only, "ax_helper.swift 需在文件夹菜单建槽后恢复桌面")
        self.assertIn("findSplitGroupPanes", code_only, "ax_helper.swift 需过滤 AXSplitter 定位侧栏与内容容器")
        self.assertIn('"AXSplitter"', code_only, "ax_helper.swift 需显式过滤 AXSplitter")
        self.assertIn("checkAccessibilityTrustedForGemini", code_only, "ax_helper.swift 需支持 macOS 27.3 按应用授权检测")
        self.assertIn('"kAXTrustedCheckOptionTargetBundleIdentifier"', code_only, "ax_helper.swift 需用 dlsym 动态查找 27.3 权限键")
        self.assertIsNone(
            re.search(r'(?<!")kAXTrustedCheckOptionTargetBundleIdentifier(?!")', code_only),
            "禁止直接硬引用 kAXTrustedCheckOptionTargetBundleIdentifier，以免低版本 macOS SDK 编译失败",
        )
        self.assertIn("findRenameSheetOrDialog", code_only, "ax_helper.swift 需支持重命名弹窗查找")
        self.assertIn("dismissRenameDialogIfPresent", code_only, "ax_helper.swift 需在重命名失败时关闭残留弹窗")
        self.assertIn("func findStopButton(", code_only, "ax_helper.swift 需提供内容区限定版 findStopButton")
        self.assertIn("func findSendButton(", code_only, "ax_helper.swift 需提供内容区限定版 findSendButton")
        self.assertIn("func isPasswordRequired(", code_only, "ax_helper.swift 需区分真密码锁屏与免密宽限期")
        self.assertIn("func wakeDisplayAndDismissGraceLockIfSafe(", code_only, "ax_helper.swift 需提供免密宽限期安全唤醒")
        self.assertIn("func readScreenLockSleepSnapshot(", code_only, "ax_helper.swift 需通过原子快照消除锁屏状态双次读取撕裂")
        self.assertIn("func runSafeWakeLoop", code_only, "ax_helper.swift 需提供带过渡期防抖与真锁屏零延迟中止的唤醒状态机")

        # 校验顶层常量旁带 依据: / 实测: / 未验证: 标注
        const_lines = [
            ln for ln in src.splitlines()[:60]
            if re.match(r"^let\s+k[A-Z]\w+", ln)
        ]
        self.assertGreaterEqual(len(const_lines), 12)
        for ln in const_lines:
            if ln.rstrip().endswith("["):
                continue
            self.assertTrue(
                ("依据:" in ln or "实测:" in ln or "未验证:" in ln),
                f"常量缺少依据标注：{ln}",
            )


    def test_continue_once_when_conv_stopped_without_done_then_succeeds(self):
        """对话不再进行中且 result.md 无 DONE 时，向同一会话发续跑指令；收到 DONE 后正常退 0。"""
        env = self._base_env(
            connected=[self.parent_a],
            extra={
                "FAKE_CONV_ID": "sidebar.conversation.c_cont001",
                "FAKE_INITIAL_PARTIAL_RESULT": "已完成 2/8 项，回合提前结束\n",
                "FAKE_CONV_STATUS_SEQ": json.dumps(["idle"]),
                "FAKE_CONTINUE_DONE_ON_CALL": "1",
                "FAKE_CONTINUE_RESULT_DIR": str(self.child_a),
                "GEMINI_APP_RUN_CONTINUE_CHECK_SEC": "0.25",
            },
        )
        p = subprocess.run(
            [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief), "--timeout", "1", "--poll", "0.2"],
            env=env, capture_output=True, text=True,
        )
        self.assertEqual(p.returncode, 0, (p.stdout, p.stderr))
        logs = self._read_logs()
        cont_calls = [r for r in logs if r["cmd"] == "continue-conv"]
        self.assertEqual(len(cont_calls), 1, f"应只续跑 1 次: {logs}")
        self.assertEqual(cont_calls[0]["conv_id"], "sidebar.conversation.c_cont001")
        self.assertEqual(cont_calls[0]["mount_dir"], str(self.parent_a))
        self.assertIn("继续按", cont_calls[0]["prompt"])
        self.assertIn("brief.md", cont_calls[0]["prompt"])
        self.assertIn("result.md", cont_calls[0]["prompt"])
        self.assertIn("DONE", cont_calls[0]["prompt"])
        state_files = list((self.state_dir / "tasks").glob("*.json"))
        self.assertEqual(len(state_files), 1)
        st = json.loads(state_files[0].read_text(encoding="utf-8"))
        self.assertEqual(st.get("continue_count"), 1)
        self.assertEqual(st.get("status"), "done")
        result_file = Path(p.stdout.strip())
        self.assertTrue(result_file.read_text(encoding="utf-8").strip().endswith("DONE"))

    def test_continue_exhausted_after_two_attempts_exits_distinct_from_timeout(self):
        """续跑 2 次后仍无 DONE 且对话再次结束时，退出码 16（区别于超时 124），不再发第 3 次续跑，并释放池租约。"""
        env = self._base_env(
            connected=[self.parent_a],
            extra={
                "FAKE_CONV_ID": "sidebar.conversation.c_cont002",
                "FAKE_INITIAL_PARTIAL_RESULT": "已完成 1/8 项\n",
                "FAKE_CONV_STATUS_SEQ": json.dumps(["idle"]),
                "FAKE_CONTINUE_DONE_ON_CALL": "0",
                "FAKE_CONTINUE_RESULT_DIR": str(self.child_a),
                "GEMINI_APP_RUN_CONTINUE_CHECK_SEC": "0.25",
            },
        )
        p = subprocess.run(
            [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief), "--timeout", "1", "--poll", "0.2"],
            env=env, capture_output=True, text=True,
        )
        self.assertEqual(p.returncode, 16, (p.stdout, p.stderr))
        self.assertNotEqual(p.returncode, 124)
        logs = self._read_logs()
        cont_calls = [r for r in logs if r["cmd"] == "continue-conv"]
        self.assertEqual(len(cont_calls), 2, f"最多续跑 2 次: {logs}")
        self.assertTrue(all(r["conv_id"] == "sidebar.conversation.c_cont002" for r in cont_calls))
        state_files = list((self.state_dir / "tasks").glob("*.json"))
        self.assertEqual(len(state_files), 1)
        st = json.loads(state_files[0].read_text(encoding="utf-8"))
        self.assertEqual(st.get("continue_count"), 2)
        self.assertEqual(st.get("status"), "failed")
        self.assertEqual(st.get("exit_code"), 16)
        pool = json.loads((self.state_dir / "conv_pool.json").read_text(encoding="utf-8"))
        entry = pool["conversations"]["sidebar.conversation.c_cont002"]
        self.assertEqual(entry["status"], "idle")
        self.assertEqual(entry["busy_pid"], 0)

    def test_no_continue_while_conv_in_progress(self):
        """对话仍在进行中（conv-status 返回 in_progress=true）时绝不误发续跑，直到正常写 DONE 退 0。"""
        env = self._base_env(
            connected=[self.parent_a],
            extra={
                "FAKE_CONV_ID": "sidebar.conversation.c_cont003",
                "FAKE_SKIP_INITIAL_RESULT": "1",
                "FAKE_CONV_STATUS_SEQ": json.dumps(["busy", "busy", "busy_and_done"]),
                "FAKE_CONTINUE_RESULT_DIR": str(self.child_a),
                "GEMINI_APP_RUN_CONTINUE_CHECK_SEC": "0.25",
            },
        )
        p = subprocess.run(
            [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief), "--timeout", "1", "--poll", "0.2"],
            env=env, capture_output=True, text=True,
        )
        self.assertEqual(p.returncode, 0, (p.stdout, p.stderr))
        logs = self._read_logs()
        status_calls = [r for r in logs if r["cmd"] == "conv-status"]
        cont_calls = [r for r in logs if r["cmd"] == "continue-conv"]
        self.assertGreaterEqual(len(status_calls), 2, f"应多次检查 conv-status: {logs}")
        self.assertEqual(len(cont_calls), 0, f"对话进行中不应触发续跑: {logs}")
        state_files = list((self.state_dir / "tasks").glob("*.json"))
        self.assertEqual(len(state_files), 1)
        st = json.loads(state_files[0].read_text(encoding="utf-8"))
        self.assertEqual(st.get("continue_count"), 0)
        self.assertEqual(st.get("status"), "done")

    def test_continue_press_error_but_already_selected_proceeds(self):
        """AXPress 返回 -25205 但会话已选中时，照常发送续跑提示并完成任务。"""
        env = self._base_env(
            connected=[self.parent_a],
            extra={
                "FAKE_CONV_ID": "sidebar.conversation.c_918904a58cc4b3ba",
                "FAKE_INITIAL_PARTIAL_RESULT": "第一段已完成，未写完\n",
                "FAKE_CONV_STATUS_SEQ": json.dumps(["idle"]),
                "FAKE_CONTINUE_PRESS_ERR": "-25205",
                "FAKE_CONTINUE_ALREADY_SELECTED": "1",
                "FAKE_CONTINUE_DONE_ON_CALL": "1",
                "FAKE_CONTINUE_RESULT_DIR": str(self.child_a),
                "GEMINI_APP_RUN_CONTINUE_CHECK_SEC": "0.25",
            },
        )
        p = subprocess.run(
            [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief), "--timeout", "1", "--poll", "0.2"],
            env=env, capture_output=True, text=True,
        )
        self.assertEqual(p.returncode, 0, (p.stdout, p.stderr))
        logs = self._read_logs()
        cont_calls = [r for r in logs if r["cmd"] == "continue-conv"]
        self.assertEqual(len(cont_calls), 1, logs)
        self.assertTrue(cont_calls[0]["already_selected"])
        state_files = list((self.state_dir / "tasks").glob("*.json"))
        st = json.loads(state_files[0].read_text(encoding="utf-8"))
        self.assertEqual(st.get("continue_count"), 1)
        self.assertEqual(st.get("status"), "done")
        self.assertIsNone(st.get("last_continue_error"))

    def test_continue_press_error_and_not_selected_reports_error_without_sending(self):
        """AXPress 返回 -25205 且会话未选中时，报错不发续跑提示、continue_count 保持 0 且记录 last_continue_error。"""
        env = self._base_env(
            connected=[self.parent_a],
            extra={
                "FAKE_CONV_ID": "sidebar.conversation.c_unselected",
                "FAKE_INITIAL_PARTIAL_RESULT": "第一段已完成，未写完\n",
                "FAKE_CONV_STATUS_SEQ": json.dumps(["idle"]),
                "FAKE_CONTINUE_PRESS_ERR": "-25205",
                "FAKE_CONTINUE_ALREADY_SELECTED": "0",
                "FAKE_CONTINUE_DONE_ON_CALL": "1",
                "FAKE_CONTINUE_RESULT_DIR": str(self.child_a),
                "GEMINI_APP_RUN_CONTINUE_CHECK_SEC": "0.25",
            },
        )
        p = subprocess.run(
            [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief), "--timeout", "0.02", "--poll", "0.2"],
            env=env, capture_output=True, text=True,
        )
        self.assertEqual(p.returncode, 124, (p.stdout, p.stderr))
        state_files = list((self.state_dir / "tasks").glob("*.json"))
        st = json.loads(state_files[0].read_text(encoding="utf-8"))
        self.assertEqual(st.get("continue_count"), 0)
        self.assertIn("-25205", st.get("last_continue_error", ""))
        result_path = Path(st["result_path"])
        self.assertFalse(result_path.read_text(encoding="utf-8").strip().endswith("DONE"))

    def test_sidebar_scroll_finds_old_conv_and_restores_position(self):
        """侧栏可视区找不到老会话时滚动查找并恢复滚动位置，成功触发续跑并完成。"""
        env = self._base_env(
            connected=[self.parent_a],
            extra={
                "FAKE_CONV_ID": "sidebar.conversation.c_old_scrolled",
                "FAKE_INITIAL_PARTIAL_RESULT": "第一段已完成\n",
                "FAKE_CONV_STATUS_SEQ": json.dumps(["scrolled_idle"]),
                "FAKE_CONTINUE_SCROLLED": "1",
                "FAKE_SCROLL_BEFORE": "0.25",
                "FAKE_CONTINUE_DONE_ON_CALL": "1",
                "FAKE_CONTINUE_RESULT_DIR": str(self.child_a),
                "GEMINI_APP_RUN_CONTINUE_CHECK_SEC": "0.25",
            },
        )
        p = subprocess.run(
            [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief), "--timeout", "1", "--poll", "0.2"],
            env=env, capture_output=True, text=True,
        )
        self.assertEqual(p.returncode, 0, (p.stdout, p.stderr))
        logs = self._read_logs()
        status_calls = [r for r in logs if r["cmd"] == "conv-status"]
        cont_calls = [r for r in logs if r["cmd"] == "continue-conv"]
        self.assertGreaterEqual(len(status_calls), 1)
        self.assertTrue(status_calls[0]["sidebar_scrolled"])
        self.assertAlmostEqual(status_calls[0]["sidebar_scroll_before"], status_calls[0]["sidebar_scroll_after"], places=4)
        self.assertEqual(len(cont_calls), 1)
        self.assertTrue(cont_calls[0]["sidebar_scrolled"])
        self.assertAlmostEqual(cont_calls[0]["sidebar_scroll_before"], cont_calls[0]["sidebar_scroll_after"], places=4)

    def test_conv_not_found_marks_app_state_lost_after_threshold(self):
        """conv_found 连续为 false 超过阈值且任务目录无文件变动时，状态文件记录 app_state=lost 并打一行日志。"""
        env = self._base_env(
            connected=[self.parent_a],
            extra={
                "FAKE_CONV_ID": "sidebar.conversation.c_lost001",
                "FAKE_SKIP_INITIAL_RESULT": "1",
                "FAKE_CONV_STATUS_SEQ": json.dumps(["not_found"]),
                "GEMINI_APP_RUN_CONTINUE_CHECK_SEC": "0.2",
                "GEMINI_APP_RUN_CONV_LOST_SEC": "0.35",
            },
        )
        p = subprocess.run(
            [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief), "--timeout", "0.2", "--poll", "0.2"],
            env=env, capture_output=True, text=True,
        )
        self.assertEqual(p.returncode, 19, (p.stdout, p.stderr))
        self.assertIn("app_state=lost", p.stderr)
        state_files = list((self.state_dir / "tasks").glob("*.json"))
        st = json.loads(state_files[0].read_text(encoding="utf-8"))
        self.assertEqual(st.get("app_state"), "lost")
        self.assertTrue(bool(st.get("app_state_lost_at")))

    def test_in_progress_writes_alive_heartbeat_and_app_state_fields(self):
        """conv-status 返回 in_progress=true 时刷新任务目录 .alive 心跳并写入 app_state/continue_count/app_checked_at；完成后切为 done。"""
        env = self._base_env(
            connected=[self.parent_a],
            extra={
                "FAKE_CONV_ID": "sidebar.conversation.c_alive001",
                "FAKE_SKIP_INITIAL_RESULT": "1",
                "FAKE_CONV_STATUS_SEQ": json.dumps(["busy", "busy", "busy", "busy_and_done"]),
                "FAKE_CONTINUE_RESULT_DIR": str(self.child_a),
                "GEMINI_APP_RUN_CONTINUE_CHECK_SEC": "0.25",
            },
        )
        proc = subprocess.Popen(
            [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief), "--timeout", "1", "--poll", "0.2"],
            env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
        )
        seen_alive_ts = []
        seen_working_state = False
        try:
            deadline = time.time() + 10.0
            while proc.poll() is None and time.time() < deadline:
                task_root = self.child_a / ".gemini-task"
                if task_root.is_dir():
                    for sub in task_root.iterdir():
                        alive = sub / ".alive"
                        if alive.is_file():
                            try:
                                val = float(alive.read_text(encoding="utf-8").strip())
                                if not seen_alive_ts or val > seen_alive_ts[-1]:
                                    seen_alive_ts.append(val)
                            except ValueError:
                                pass
                for sf in (self.state_dir / "tasks").glob("*.json"):
                    try:
                        st_mid = json.loads(sf.read_text(encoding="utf-8"))
                        if (
                            st_mid.get("status") == "running"
                            and st_mid.get("app_state") == "working"
                            and st_mid.get("continue_count") == 0
                            and bool(st_mid.get("app_checked_at"))
                        ):
                            seen_working_state = True
                    except Exception:
                        pass
                time.sleep(0.08)
            out, err = proc.communicate(timeout=15)
        finally:
            if proc.poll() is None:
                proc.kill()

        self.assertEqual(proc.returncode, 0, (out, err))
        self.assertGreaterEqual(len(seen_alive_ts), 2, f".alive 心跳应随 in_progress 持续刷新: {seen_alive_ts}")
        self.assertTrue(seen_working_state, "运行中状态文件应包含 app_state=working / continue_count=0 / app_checked_at")
        result_path = Path(out.strip())
        alive_path = result_path.parent / ".alive"
        self.assertTrue(alive_path.is_file(), f"缺少心跳文件 {alive_path}")
        state_files = list((self.state_dir / "tasks").glob("*.json"))
        self.assertEqual(len(state_files), 1)
        st = json.loads(state_files[0].read_text(encoding="utf-8"))
        self.assertEqual(st.get("app_state"), "done")
        self.assertEqual(st.get("continue_count"), 0)
        self.assertTrue(bool(st.get("app_checked_at")))

    def test_tool_confirmation_approved_only_in_live_poll(self):
        """活动任务获准点击工具确认，普通状态检查保持只读。"""
        cid = "sidebar.conversation.c_tool_confirm"
        env = self._base_env(connected=[self.parent_a], extra={
            "FAKE_SKIP_INITIAL_RESULT": "1",
            "FAKE_CONV_ID": cid,
            "FAKE_CONV_STATUS_SEQ": json.dumps(["tool_confirmation", "busy_and_done"]),
            "FAKE_CONTINUE_RESULT_DIR": str(self.child_a),
            # 依据: 缩短假 helper 的状态轮询时间。
            "GEMINI_APP_RUN_CONTINUE_CHECK_SEC": "0.2",
            "GEMINI_APP_RUN_NEEDS_ATTENTION_SEC": "0.3",
        })
        p = subprocess.run([str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief),
                            "--timeout", "0.1", "--poll", "0.2"], env=env,
                           capture_output=True, text=True)
        self.assertEqual(p.returncode, 0, (p.stdout, p.stderr))
        self.assertIn(f"会话 {cid} 已允许工具 Start Process", p.stderr)
        calls = [item for item in self._read_logs() if item["cmd"] == "conv-status"]
        self.assertTrue(calls[0]["tool_allowed"], calls)
        self.assertFalse(calls[1]["tool_allowed"], calls)
        active = subprocess.run([str(CLI_BIN), "conv-activity", "--conv-id", cid], env=dict(
            env, FAKE_CONV_STATUS_SEQ=json.dumps(["tool_confirmation"])), capture_output=True, text=True)
        self.assertIsNone(json.loads(active.stdout)["tool_allowed"])

    def test_file_progress_defers_resume_when_sidebar_says_idle(self):
        env = self._base_env(connected=[self.parent_a], extra={
            # 依据: 一次模拟工作目录变动后，第二次状态探查由假 helper 写 DONE。
            "FAKE_SKIP_INITIAL_RESULT": "1",
            "FAKE_CONV_STATUS_SEQ": json.dumps(["idle_with_file_progress", "busy_and_done"]),
            "FAKE_CONTINUE_RESULT_DIR": str(self.child_a),
            "GEMINI_APP_RUN_CONTINUE_CHECK_SEC": "0.2",
        })
        p = subprocess.run([str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief),
                            "--timeout", "0.1", "--poll", "0.2"], env=env,
                           capture_output=True, text=True)
        self.assertEqual(p.returncode, 0, (p.stdout, p.stderr))
        self.assertFalse(any(item["cmd"] == "continue-conv" for item in self._read_logs()))

    def test_dispatch_queue_does_not_consume_run_budget(self):
        env = self._base_env(connected=[self.parent_a], extra={
            # 依据: 1.3 秒派发慢于 0.6 秒执行预算；派发后 fake 立即交 DONE。
            "FAKE_DISPATCH_DELAY": "1.3",
        })
        p = subprocess.run([str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief),
                            "--timeout", "0.01", "--poll", "0.2"], env=env,
                           capture_output=True, text=True)
        self.assertEqual(p.returncode, 0, (p.stdout, p.stderr))
        state = json.loads(next((self.state_dir / "tasks").glob("*.json")).read_text())
        self.assertGreaterEqual(state["queue_seconds"], 1)
        self.assertAlmostEqual(state["deadline_ts"] - state["dispatched_at"], 0.6, places=2)

    def test_needs_attention_timeout_exits_17_without_alive_heartbeat(self):
        """需要注意持续超时退 17、不写 .alive 心跳、记录 app_state=needs_attention 且不触发续跑。"""
        conv_id = "sidebar.conversation.c_attn_timeout"
        env = self._base_env(
            connected=[self.parent_a],
            extra={
                "FAKE_SKIP_INITIAL_RESULT": "1",
                "FAKE_CONV_ID": conv_id,
                "FAKE_CONV_STATUS_SEQ": json.dumps(["needs_attention"]),
                "GEMINI_APP_RUN_CONTINUE_CHECK_SEC": "0.2",
                "GEMINI_APP_RUN_NEEDS_ATTENTION_SEC": "0.5",
            },
        )
        proc = subprocess.run(
            [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief), "--timeout", "0.5", "--poll", "0.2"],
            env=env,
            capture_output=True,
            text=True,
        )
        self.assertEqual(proc.returncode, 17, (proc.stdout, proc.stderr))
        self.assertIn(f"Gemini App 对话在等人确认(需要注意),会话 {conv_id}", proc.stderr)

        events = self._read_logs()
        status_events = [e for e in events if e.get("cmd") == "conv-status"]
        cont_events = [e for e in events if e.get("cmd") == "continue-conv"]
        self.assertGreaterEqual(len(status_events), 2, events)
        self.assertEqual(len(cont_events), 0, events)

        task_root = self.child_a / ".gemini-task"
        task_dirs = [p for p in task_root.iterdir() if p.is_dir()]
        self.assertEqual(len(task_dirs), 1)
        alive_path = task_dirs[0] / ".alive"
        if alive_path.is_file():
            alive_ts = float(alive_path.read_text(encoding="utf-8").strip())
            self.assertLessEqual(
                alive_ts,
                status_events[0]["t"],
                f"needs_attention 期间不得刷新 .alive 心跳: alive_ts={alive_ts}, first_status={status_events[0]['t']}",
            )

        state_files = list((self.state_dir / "tasks").glob("*.json"))
        self.assertEqual(len(state_files), 1)
        st = json.loads(state_files[0].read_text(encoding="utf-8"))
        self.assertEqual(st.get("status"), "failed")
        self.assertEqual(st.get("app_state"), "needs_attention")
        self.assertEqual(st.get("exit_code"), 17)
        self.assertIn(conv_id, st.get("error", ""))

        pool = json.loads((self.state_dir / "conv_pool.json").read_text(encoding="utf-8"))
        self.assertEqual(pool["conversations"][conv_id]["status"], "idle")

    def test_needs_attention_recovers_to_in_progress_and_completes(self):
        """需要注意后在阈值内恢复进行中，重置计时、恢复 .alive 心跳并正常完成退 0。"""
        conv_id = "sidebar.conversation.c_attn_recover"
        env = self._base_env(
            connected=[self.parent_a],
            extra={
                "FAKE_SKIP_INITIAL_RESULT": "1",
                "FAKE_CONV_ID": conv_id,
                "FAKE_CONV_STATUS_SEQ": json.dumps(["needs_attention", "busy", "busy_and_done"]),
                "FAKE_CONTINUE_RESULT_DIR": str(self.child_a),
                "GEMINI_APP_RUN_CONTINUE_CHECK_SEC": "0.2",
                "GEMINI_APP_RUN_NEEDS_ATTENTION_SEC": "0.6",
            },
        )
        proc = subprocess.run(
            [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief), "--timeout", "0.5", "--poll", "0.2"],
            env=env,
            capture_output=True,
            text=True,
        )
        self.assertEqual(proc.returncode, 0, (proc.stdout, proc.stderr))

        events = self._read_logs()
        status_events = [e for e in events if e.get("cmd") == "conv-status"]
        cont_events = [e for e in events if e.get("cmd") == "continue-conv"]
        self.assertEqual(len(cont_events), 0, events)
        self.assertGreaterEqual(len(status_events), 3, events)
        self.assertEqual([e.get("tok") for e in status_events[:3]], ["needs_attention", "busy", "busy_and_done"])

        result_path = Path(proc.stdout.strip())
        alive_path = result_path.parent / ".alive"
        self.assertTrue(alive_path.is_file(), "恢复进行中后应写入 .alive 心跳")
        alive_ts = float(alive_path.read_text(encoding="utf-8").strip())
        self.assertGreaterEqual(alive_ts, status_events[1]["t"], "恢复进行中后应刷新 .alive 心跳时间戳")

        state_files = list((self.state_dir / "tasks").glob("*.json"))
        self.assertEqual(len(state_files), 1)
        st = json.loads(state_files[0].read_text(encoding="utf-8"))
        self.assertEqual(st.get("status"), "done")
        self.assertEqual(st.get("app_state"), "done")
        self.assertNotIn("needs_attention_since", st)

    def test_pool_selection_skips_needs_attention_in_progress_and_unfinished_convs(self):
        """选对话时排除 needs_attention、in_progress 及上一件未写 DONE 的旧对话，仅选健康候选。"""
        self.state_dir.mkdir(parents=True, exist_ok=True)
        mount = str(self.parent_a.resolve())
        pool_data = {
            "conversations": {
                "sidebar.conversation.c_unfinished": {
                    "mount_dir": mount, "status": "idle", "busy_pid": 0, "task_id": "",
                    "turns": 0, "last_used_ts": 100.0, "last_done": False, "last_outcome": "timeout",
                },
                "sidebar.conversation.c_attn": {
                    "mount_dir": mount, "status": "idle", "busy_pid": 0, "task_id": "",
                    "turns": 1, "last_used_ts": 101.0, "last_done": True, "last_outcome": "done",
                },
                "sidebar.conversation.c_busy": {
                    "mount_dir": mount, "status": "idle", "busy_pid": 0, "task_id": "",
                    "turns": 2, "last_used_ts": 102.0, "last_done": True, "last_outcome": "done",
                },
                "sidebar.conversation.c_good": {
                    "mount_dir": mount, "status": "idle", "busy_pid": 0, "task_id": "",
                    "turns": 3, "last_used_ts": 103.0, "last_done": True, "last_outcome": "done",
                },
            }
        }
        (self.state_dir / "conv_pool.json").write_text(json.dumps(pool_data, ensure_ascii=False), encoding="utf-8")
        env = self._base_env(
            connected=[self.parent_a],
            extra={
                "FAKE_SIMULATE_NEW_MENU": "1",
                "FAKE_CONV_STATUS_BY_ID": json.dumps({
                    "sidebar.conversation.c_attn": "needs_attention",
                    "sidebar.conversation.c_busy": "busy",
                    "sidebar.conversation.c_good": "idle",
                }),
            },
        )
        proc = subprocess.run(
            [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief), "--timeout", "0.5", "--poll", "0.2"],
            env=env,
            capture_output=True,
            text=True,
        )
        self.assertEqual(proc.returncode, 0, (proc.stdout, proc.stderr))
        logs = self._read_logs()
        dispatch_logs = [e for e in logs if e.get("cmd") == "dispatch"]
        self.assertEqual(len(dispatch_logs), 1, logs)
        self.assertEqual(dispatch_logs[0]["preferred_convs"], ["sidebar.conversation.c_good"])
        excluded = set(dispatch_logs[0]["excluded_convs"])
        self.assertIn("sidebar.conversation.c_unfinished", excluded)
        self.assertIn("sidebar.conversation.c_attn", excluded)
        self.assertIn("sidebar.conversation.c_busy", excluded)

        pool_after = json.loads((self.state_dir / "conv_pool.json").read_text(encoding="utf-8"))
        self.assertFalse(pool_after["conversations"]["sidebar.conversation.c_attn"]["last_done"])
        self.assertEqual(pool_after["conversations"]["sidebar.conversation.c_attn"]["last_outcome"], "needs_attention")
        self.assertTrue(pool_after["conversations"]["sidebar.conversation.c_good"]["last_done"])
        self.assertEqual(pool_after["conversations"]["sidebar.conversation.c_good"]["last_outcome"], "done")

    def test_continue_send_fails_3_times_redispatches_new_conv_once_and_succeeds(self):
        """续跑连续发送 3 次失败（退出码 0）⇒ 改开新对话重派一次并成功写 DONE 退 0。"""
        self.state_dir.mkdir(parents=True, exist_ok=True)
        old_cid = "sidebar.conversation.c_stuck001"
        mount = str(self.parent_a.resolve())
        (self.state_dir / "conv_pool.json").write_text(json.dumps({
            "conversations": {
                old_cid: {
                    "mount_dir": mount, "status": "idle", "busy_pid": 0, "task_id": "",
                    "turns": 1, "last_used_ts": 100.0, "last_done": True, "last_outcome": "done",
                }
            }
        }, ensure_ascii=False), encoding="utf-8")
        env = self._base_env(
            connected=[self.parent_a],
            extra={
                "FAKE_CONV_ID": old_cid,
                "FAKE_INITIAL_PARTIAL_RESULT": "第一段已完成，未写 DONE\n",
                "FAKE_CONV_STATUS_SEQ": json.dumps(["idle"]),
                "FAKE_CONTINUE_FAIL_CODE0": "1",
                "FAKE_SIMULATE_NEW_MENU": "1",
                "FAKE_REDISPATCH_DONE": "1",
                "GEMINI_APP_RUN_CONTINUE_CHECK_SEC": "0.2",
            },
        )
        proc = subprocess.run(
            [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief), "--timeout", "5", "--poll", "0.2"],
            env=env,
            capture_output=True,
            text=True,
        )
        self.assertEqual(proc.returncode, 0, (proc.stdout, proc.stderr))
        logs = self._read_logs()
        cont_logs = [e for e in logs if e.get("cmd") == "continue-conv"]
        dispatch_logs = [e for e in logs if e.get("cmd") == "dispatch"]
        self.assertEqual(len(cont_logs), 3, logs)
        self.assertEqual(len(dispatch_logs), 2, logs)
        self.assertEqual(dispatch_logs[1]["preferred_convs"], [])
        self.assertIn(old_cid, dispatch_logs[1]["excluded_convs"])
        self.assertTrue(dispatch_logs[1]["allow_folder_menu"])

        state_files = list((self.state_dir / "tasks").glob("*.json"))
        self.assertEqual(len(state_files), 1)
        st = json.loads(state_files[0].read_text(encoding="utf-8"))
        self.assertEqual(st.get("status"), "done")
        self.assertEqual(st.get("redispatch_count"), 1)
        self.assertEqual(st.get("conv_id"), "sidebar.conversation.c_new001")

        pool_after = json.loads((self.state_dir / "conv_pool.json").read_text(encoding="utf-8"))
        self.assertFalse(pool_after["conversations"][old_cid]["last_done"])
        self.assertTrue(pool_after["conversations"]["sidebar.conversation.c_new001"]["last_done"])

    def test_continue_redispatch_fail_exits_immediately_without_timeout(self):
        """续跑连续 3 次失败后改开新对话重派仍失败 ⇒ 立刻按现有退出码 14 交回，不空等到超时。"""
        self.state_dir.mkdir(parents=True, exist_ok=True)
        old_cid = "sidebar.conversation.c_stuck002"
        mount = str(self.parent_a.resolve())
        (self.state_dir / "conv_pool.json").write_text(json.dumps({
            "conversations": {
                old_cid: {
                    "mount_dir": mount, "status": "idle", "busy_pid": 0, "task_id": "",
                    "turns": 1, "last_used_ts": 100.0, "last_done": True, "last_outcome": "done",
                }
            }
        }, ensure_ascii=False), encoding="utf-8")
        env = self._base_env(
            connected=[self.parent_a],
            extra={
                "FAKE_CONV_ID": old_cid,
                "FAKE_INITIAL_PARTIAL_RESULT": "第一段已完成，未写 DONE\n",
                "FAKE_CONV_STATUS_SEQ": json.dumps(["idle"]),
                "FAKE_CONTINUE_FAIL_CODE0": "1",
                "FAKE_SIMULATE_NEW_MENU": "1",
                "FAKE_DISPATCH_FAIL_ON_CALLS": json.dumps([2]),
                "FAKE_DISPATCH_FAIL_CODE": "14",
                "GEMINI_APP_RUN_CONTINUE_CHECK_SEC": "0.2",
            },
        )
        t0 = time.time()
        proc = subprocess.run(
            [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief), "--timeout", "5", "--poll", "0.2"],
            env=env,
            capture_output=True,
            text=True,
        )
        elapsed = time.time() - t0
        self.assertEqual(proc.returncode, 14, (proc.stdout, proc.stderr))
        self.assertLess(elapsed, 15.0, f"不应空等到超时，实际耗时 {elapsed:.1f}s")
        logs = self._read_logs()
        self.assertEqual(len([e for e in logs if e.get("cmd") == "continue-conv"]), 3, logs)
        self.assertEqual(len([e for e in logs if e.get("cmd") == "dispatch"]), 2, logs)
        st = json.loads(next((self.state_dir / "tasks").glob("*.json")).read_text(encoding="utf-8"))
        self.assertEqual(st.get("status"), "failed")
        self.assertEqual(st.get("redispatch_count"), 1)

    def test_continue_fails_again_on_new_conv_exits_16_without_second_redispatch(self):
        """换新对话后新对话也连续 3 次续跑发送失败 ⇒ 不再二次换对话，直接退 16 交回，不空等到超时。"""
        self.state_dir.mkdir(parents=True, exist_ok=True)
        old_cid = "sidebar.conversation.c_stuck003"
        mount = str(self.parent_a.resolve())
        (self.state_dir / "conv_pool.json").write_text(json.dumps({
            "conversations": {
                old_cid: {
                    "mount_dir": mount, "status": "idle", "busy_pid": 0, "task_id": "",
                    "turns": 1, "last_used_ts": 100.0, "last_done": True, "last_outcome": "done",
                }
            }
        }, ensure_ascii=False), encoding="utf-8")
        env = self._base_env(
            connected=[self.parent_a],
            extra={
                "FAKE_CONV_ID": old_cid,
                "FAKE_INITIAL_PARTIAL_RESULT": "第一段已完成，未写 DONE\n",
                "FAKE_CONV_STATUS_SEQ": json.dumps(["idle"]),
                "FAKE_CONTINUE_FAIL_CODE0": "1",
                "FAKE_SIMULATE_NEW_MENU": "1",
                "GEMINI_APP_RUN_CONTINUE_CHECK_SEC": "0.2",
            },
        )
        t0 = time.time()
        proc = subprocess.run(
            [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief), "--timeout", "5", "--poll", "0.2"],
            env=env,
            capture_output=True,
            text=True,
        )
        elapsed = time.time() - t0
        self.assertEqual(proc.returncode, 16, (proc.stdout, proc.stderr))
        self.assertLess(elapsed, 15.0, f"不应空等到超时，实际耗时 {elapsed:.1f}s")
        logs = self._read_logs()
        self.assertEqual(len([e for e in logs if e.get("cmd") == "dispatch"]), 2, logs)
        self.assertEqual(len([e for e in logs if e.get("cmd") == "continue-conv"]), 6, logs)
        st = json.loads(next((self.state_dir / "tasks").glob("*.json")).read_text(encoding="utf-8"))
        self.assertEqual(st.get("status"), "failed")
        self.assertEqual(st.get("exit_code"), 16)
        self.assertEqual(st.get("redispatch_count"), 1)

    def _seed_pool_with_conv(self, cid):
        self.state_dir.mkdir(parents=True, exist_ok=True)
        mount = str(self.parent_a.resolve())
        (self.state_dir / "conv_pool.json").write_text(json.dumps({
            "conversations": {
                cid: {
                    "mount_dir": mount, "status": "idle", "busy_pid": 0, "task_id": "",
                    "turns": 1, "last_used_ts": 100.0, "last_done": True, "last_outcome": "done",
                }
            }
        }, ensure_ascii=False), encoding="utf-8")

    def test_continue_maybe_sent_never_redispatches_new_conv(self):
        """续跑提示发送后未确认但可能已发出（MAYBE_SENT）⇒ 按已续跑计数，不累计失败、不改开新对话重派。"""
        old_cid = "sidebar.conversation.c_maybe001"
        self._seed_pool_with_conv(old_cid)
        env = self._base_env(
            connected=[self.parent_a],
            extra={
                "FAKE_CONV_ID": old_cid,
                "FAKE_INITIAL_PARTIAL_RESULT": "第一段已完成，未写 DONE\n",
                "FAKE_CONV_STATUS_SEQ": json.dumps(["idle"]),
                "FAKE_CONTINUE_MAYBE_SENT": "1",
                "FAKE_SIMULATE_NEW_MENU": "1",
                "FAKE_REDISPATCH_DONE": "1",
                "GEMINI_APP_RUN_CONTINUE_CHECK_SEC": "0.2",
            },
        )
        proc = subprocess.run(
            [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief), "--timeout", "5", "--poll", "0.2"],
            env=env,
            capture_output=True,
            text=True,
        )
        logs = self._read_logs()
        self.assertEqual(len([e for e in logs if e.get("cmd") == "dispatch"]), 1, (proc.stderr, logs))
        self.assertGreaterEqual(len([e for e in logs if e.get("cmd") == "continue-conv"]), 1, logs)
        self.assertNotEqual(proc.returncode, 0, (proc.stdout, proc.stderr))
        st = json.loads(next((self.state_dir / "tasks").glob("*.json")).read_text(encoding="utf-8"))
        self.assertEqual(st.get("redispatch_count", 0), 0)
        self.assertIn("可能已在会话", proc.stderr)

    def test_dispatch_maybe_sent_does_not_redispatch_new_conv(self):
        """首次派发发送后未确认但可能已发出（MAYBE_SENT）⇒ 不改开新对话重派，直接以 14 交回，避免同一任务进两个对话。"""
        self._seed_pool_with_conv("sidebar.conversation.c_maybe002")
        env = self._base_env(
            connected=[self.parent_a],
            extra={
                "FAKE_CONV_ID": "sidebar.conversation.c_maybe002",
                "FAKE_CONV_STATUS_SEQ": json.dumps(["idle"]),
                "FAKE_DISPATCH_FAIL_ON_CALLS": json.dumps([1]),
                "FAKE_DISPATCH_FAIL_CODE": "14",
                "FAKE_DISPATCH_FAIL_MAYBE_SENT": "1",
                "FAKE_SIMULATE_NEW_MENU": "1",
            },
        )
        proc = subprocess.run(
            [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief), "--timeout", "0.5", "--poll", "0.2"],
            env=env,
            capture_output=True,
            text=True,
        )
        self.assertEqual(proc.returncode, 14, (proc.stdout, proc.stderr))
        logs = self._read_logs()
        self.assertEqual(len([e for e in logs if e.get("cmd") == "dispatch"]), 1, logs)


    def test_cross_project_task_ids_are_unique(self):
        """并行不同项目，即便同一秒也不可产生相同 task_id。"""
        other = self.parent_a / "second"
        other.mkdir()
        env = self._base_env(connected=[self.parent_a], extra={"GEMINI_APP_RUN_RESERVE_SEC": "0"})
        cmd = lambda d: [str(CLI_BIN), "--dir", str(d), "--brief", str(self.brief), "--timeout", "1", "--poll", "0.5"]
        a = subprocess.Popen(cmd(self.child_a), env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        b = subprocess.Popen(cmd(other), env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        ao, ae = a.communicate(timeout=30)
        bo, be = b.communicate(timeout=30)
        self.assertEqual((a.returncode, b.returncode), (0, 0), (ao, ae, bo, be))
        states = [json.loads(p.read_text()) for p in (self.state_dir / "tasks").glob("*.json")]
        self.assertEqual(len(states), 2)
        self.assertEqual(len({st["task_id"] for st in states}), 2)
        self.assertEqual({st["dir"] for st in states}, {str(self.child_a), str(other)})

    def test_followup_waits_for_done_ui_to_settle(self):
        cid = "sidebar.conversation.c_ready"
        self.state_dir.mkdir()
        (self.state_dir / "conv_pool.json").write_text(json.dumps({"conversations": {
            cid: {"mount_dir": str(self.parent_a), "status": "idle", "busy_pid": 0,
                  "last_done": True, "last_outcome": "done", "turns": 1,
                  "reserved_until": time.time() + 60, "last_used_ts": time.time()}
        }}))
        env = self._base_env(connected=[self.parent_a], extra={
            "FAKE_CONV_STATUS_SEQ": json.dumps(["busy", "busy", "idle"]),
            "FAKE_CONTINUE_DONE_ON_CALL": "1", "FAKE_CONTINUE_RESULT_DIR": str(self.child_a),
            "GEMINI_APP_FOLLOWUP_READY_WAIT_SEC": "5"})
        p = subprocess.run([str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief),
                            "--conv-id", cid, "--timeout", "1", "--poll", "0.5"],
                           env=env, capture_output=True, text=True, timeout=30)
        self.assertEqual(p.returncode, 0, (p.stdout, p.stderr))
        logs = self._read_logs()
        sends = [r for r in logs if r["cmd"] == "continue-conv"]
        self.assertEqual(len(sends), 1, logs)
        self.assertEqual(sends[0]["conv_id"], cid)
        self.assertGreaterEqual(len([r for r in logs if r["cmd"] == "conv-status"]), 3)



    def test_locally_busy_lease_retries_even_if_helper_reports_zero_busy(self):
        cid = "sidebar.conversation.c_active"
        self.state_dir.mkdir()
        (self.state_dir / "conv_pool.json").write_text(json.dumps({"conversations": {
            cid: {"mount_dir": str(self.parent_a), "status": "busy", "busy_pid": os.getpid(),
                  "last_done": False, "last_outcome": "running", "turns": 1}
        }}))
        env = self._base_env(connected=[self.parent_a], extra={
            "FAKE_SIMULATE_NEW_MENU": "1", "GEMINI_APP_POOL_BUSY_RETRY_WAIT_SECS": "0.1",
            "GEMINI_APP_MAX_POOL_BUSY_RETRIES": "1"})
        p = subprocess.run([str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief),
                            "--timeout", "1", "--poll", "0.5"], env=env, capture_output=True,
                           text=True, timeout=30)
        self.assertEqual(p.returncode, 13, p.stderr)
        self.assertIn("pool_all_busy", p.stderr)
        sends = [r for r in self._read_logs() if r["cmd"] == "dispatch"]
        self.assertEqual(len(sends), 2, sends)
        self.assertTrue(all(cid in r["excluded_convs"] for r in sends))

    def test_followup_does_not_wait_or_send_when_live_lease_exists(self):
        cid = "sidebar.conversation.c_active_followup"
        self.state_dir.mkdir()
        (self.state_dir / "conv_pool.json").write_text(json.dumps({"conversations": {
            cid: {"mount_dir": str(self.parent_a), "status": "busy", "busy_pid": os.getpid(),
                  "last_done": True, "turns": 1}
        }}))
        env = self._base_env(connected=[self.parent_a], extra={"GEMINI_APP_FOLLOWUP_READY_WAIT_SEC": "5"})
        p = subprocess.run([str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief),
                            "--conv-id", cid, "--timeout", "1"], env=env, capture_output=True,
                           text=True, timeout=30)
        self.assertEqual(p.returncode, 18, p.stderr)
        self.assertFalse(any(r["cmd"] in ("conv-status", "continue-conv") for r in self._read_logs()))

    def test_prechecked_transient_busy_retries_without_new_menu(self):
        cid = "sidebar.conversation.c_transient"
        self.state_dir.mkdir()
        (self.state_dir / "conv_pool.json").write_text(json.dumps({"conversations": {
            cid: {"mount_dir": str(self.parent_a), "status": "idle", "busy_pid": 0,
                  "last_done": True, "last_outcome": "done", "turns": 1}
        }}))
        env = self._base_env(connected=[self.parent_a], extra={
            "FAKE_CONV_STATUS_SEQ": json.dumps(["busy", "idle"]),
            "FAKE_SIMULATE_NEW_MENU": "1", "GEMINI_APP_POOL_BUSY_RETRY_WAIT_SECS": "0.1",
            "GEMINI_APP_RUN_RESERVE_SEC": "0"})
        p = subprocess.run([str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief),
                            "--timeout", "1", "--poll", "0.5"], env=env, capture_output=True,
                           text=True, timeout=30)
        self.assertEqual(p.returncode, 0, p.stderr)
        sends = [r for r in self._read_logs() if r["cmd"] == "dispatch"]
        self.assertEqual(len(sends), 2, sends)
        self.assertIn(cid, sends[-1]["preferred_convs"])

    def test_reserved_pool_status_and_explicit_expansion(self):
        cid = "sidebar.conversation.c_reserved"
        self.state_dir.mkdir()
        (self.state_dir / "conv_pool.json").write_text(json.dumps({"conversations": {
            cid: {"mount_dir": str(self.parent_a), "status": "idle", "busy_pid": 0,
                  "last_done": True, "last_outcome": "done", "turns": 1,
                  "reserved_until": time.time() + 60}
        }}))
        env = self._base_env(connected=[self.parent_a], extra={"FAKE_SIMULATE_NEW_MENU": "1"})
        pf = subprocess.run([str(CLI_BIN), "pool-free", "--dir", str(self.child_a), "--json"],
                            env=env, capture_output=True, text=True)
        self.assertEqual(pf.returncode, 1)
        data = json.loads(pf.stdout)
        self.assertEqual((data["free_count"], data["reserved_count"], data["total_for_mount"]), (0, 1, 1))
        base = [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief),
                "--timeout", "1", "--poll", "0.5"]
        p = subprocess.run(base, env=env, capture_output=True, text=True)
        self.assertEqual(p.returncode, 13, p.stderr)
        self.assertIn("保留=1", p.stderr)
        p = subprocess.run(base + ["--allow-folder-menu"], env=env, capture_output=True, text=True)
        self.assertEqual(p.returncode, 0, p.stderr)
        pool = json.loads((self.state_dir / "conv_pool.json").read_text())
        self.assertIn(cid, pool["conversations"])
        self.assertGreater(pool["conversations"][cid]["reserved_until"], time.time())

    def test_followup_same_conv_succeeds(self):
        """追问(--conv-id)校验健康后在同一对话发送追问并产出新 result.md。"""
        cid = "sidebar.conversation.c_fu001"
        env = self._base_env(
            connected=[self.parent_a],
            extra={
                "FAKE_CONV_STATUS_SEQ": json.dumps(["idle"]),
                "FAKE_CONTINUE_DONE_ON_CALL": "1",
                "FAKE_CONTINUE_RESULT_DIR": str(self.child_a),
            },
        )
        # 依据: 单元测试用 1 分钟超时和 0.2s 轮询保证快速结束。
        p = subprocess.run(
            [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief), "--conv-id", cid, "--timeout", "1", "--poll", "0.2"],
            env=env, capture_output=True, text=True,
        )
        self.assertEqual(p.returncode, 0, (p.stdout, p.stderr))
        logs = self._read_logs()
        cont_calls = [r for r in logs if r["cmd"] == "continue-conv"]
        self.assertEqual(len(cont_calls), 1, logs)
        self.assertEqual(cont_calls[0]["conv_id"], cid)
        self.assertIn("【追问】", cont_calls[0]["prompt"])
        self.assertIn("DONE", cont_calls[0]["prompt"])
        st = json.loads(next((self.state_dir / "tasks").glob("*.json")).read_text(encoding="utf-8"))
        self.assertEqual(st.get("dispatch_mode"), "followup")
        self.assertEqual(st.get("conv_id"), cid)

    def test_followup_unhealthy_conv_rejected(self):
        """目标会话处于需要注意 / 在跑 / 找不到时，conv-health 与 --conv-id 均拒绝并提示改用新派。"""
        cid = "sidebar.conversation.c_bad001"
        # 依据: 17=需要注意、18=在跑或找不到，均应拒绝追问。
        for status_token, expect_rc in (("needs_attention", 17), ("busy", 18), ("not_found", 18)):
            env = self._base_env(
                connected=[self.parent_a],
                extra={"FAKE_CONV_STATUS_SEQ": json.dumps([status_token])},
            )
            p1 = subprocess.run([str(CLI_BIN), "conv-health", "--conv-id", cid], env=env, capture_output=True, text=True)
            self.assertEqual(p1.returncode, expect_rc, (status_token, p1.stdout, p1.stderr))
            self.assertIn("请改用新派", p1.stderr)
            p2 = subprocess.run(
                [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief), "--conv-id", cid, "--timeout", "1", "--poll", "0.2"],
                env=env, capture_output=True, text=True,
            )
            self.assertEqual(p2.returncode, expect_rc, (status_token, p2.stdout, p2.stderr))
            self.assertIn("请改用新派", p2.stderr)

    def test_steer_file_stops_and_sends_new_instruction(self):
        """中途插话(--steer-file): 先 conv-status 确认在跑，再 stop-conv，再 continue-conv 发「停下手上的,改做:」，原进程收结果。"""
        cid = "sidebar.conversation.c_steer001"
        steer_file = self.root / "steer-now"
        env = self._base_env(
            connected=[self.parent_a],
            extra={
                "FAKE_CONV_ID": cid,
                "FAKE_SKIP_INITIAL_RESULT": "1",
                "FAKE_CONV_STATUS_SEQ": json.dumps(["busy"]),
                "FAKE_CONTINUE_DONE_ON_CALL": "1",
                "FAKE_CONTINUE_RESULT_DIR": str(self.child_a),
                # 依据: 调大续跑巡检间隔，确保本次 continue-conv 完全由 steer 触发。
                "GEMINI_APP_RUN_CONTINUE_CHECK_SEC": "60",
            },
        )
        proc = subprocess.Popen(
            [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief), "--steer-file", str(steer_file), "--timeout", "1", "--poll", "0.2"],
            env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
        )
        try:
            # 依据: 最多等 5 秒待派发完成写状态文件后注入 steer-now。
            deadline = time.time() + 5.0
            while time.time() < deadline and not list((self.state_dir / "tasks").glob("*.json")):
                time.sleep(0.1)
            steer_file.write_text("改写为简短摘要", encoding="utf-8")
            out, err = proc.communicate(timeout=15)
        finally:
            if proc.poll() is None:
                proc.kill()
        self.assertEqual(proc.returncode, 0, (out, err))
        logs = self._read_logs()
        cmds = [r["cmd"] for r in logs]
        self.assertIn("stop-conv", cmds, logs)
        cont_calls = [r for r in logs if r["cmd"] == "continue-conv"]
        self.assertEqual(len(cont_calls), 1, logs)
        self.assertIn("停下手上的,改做:", cont_calls[0]["prompt"])
        self.assertIn("改写为简短摘要", cont_calls[0]["prompt"])
        st = json.loads(next((self.state_dir / "tasks").glob("*.json")).read_text(encoding="utf-8"))
        self.assertEqual(st.get("steered"), 1, st)

    def test_timeout_extends_when_producing(self):
        """时限到点时若仍在产出(result.md 变大)，自动延长时限并成功收结果，state 记 extended>=1。"""
        env = self._base_env(
            connected=[self.parent_a],
            extra={
                "FAKE_CONV_ID": "sidebar.conversation.c_ext001",
                "FAKE_SKIP_INITIAL_RESULT": "1",
                "GEMINI_APP_RUN_CONTINUE_CHECK_SEC": "60",
                # 依据: 单元测试用 1.5s 活跃窗口与 2.0s 延时步长加速验证。
                "GEMINI_APP_ACTIVE_WINDOW_SECS": "1.5",
                "GEMINI_APP_EXTEND_STEP_SECS": "2.0",
            },
        )
        # 依据: 基础时限 0.025 分钟(1.5 秒)，在 0.8 秒写入增长内容触发延时，在 2.0 秒写 DONE 完成。
        proc = subprocess.Popen(
            [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief), "--timeout", "0.025", "--poll", "0.2"],
            env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
        )
        try:
            task_root = self.child_a / ".gemini-task"
            deadline = time.time() + 5.0
            td = None
            while time.time() < deadline:
                subs = [p for p in task_root.iterdir() if p.is_dir()] if task_root.is_dir() else []
                if subs:
                    td = subs[0]
                    break
                time.sleep(0.05)
            self.assertIsNotNone(td)
            time.sleep(0.8)
            (td / "result.md").write_text("第一批进度\n", encoding="utf-8")
            time.sleep(1.2)
            (td / "result.md").write_text("第一批进度\n全部完成\nDONE\n", encoding="utf-8")
            out, err = proc.communicate(timeout=15)
        finally:
            if proc.poll() is None:
                proc.kill()
        self.assertEqual(proc.returncode, 0, (out, err))
        st = json.loads(next((self.state_dir / "tasks").glob("*.json")).read_text(encoding="utf-8"))
        self.assertGreaterEqual(int(st.get("extended") or 0), 1, st)

    def test_timeout_stops_when_idle(self):
        """无心跳更新且无结果增长时，到点照旧退 124 且 extended=0。"""
        env = self._base_env(
            connected=[self.parent_a],
            extra={
                "FAKE_CONV_ID": "sidebar.conversation.c_idle001",
                "FAKE_SKIP_INITIAL_RESULT": "1",
                "GEMINI_APP_RUN_CONTINUE_CHECK_SEC": "60",
                # 依据: 单元测试用 0.5s 活跃窗口与 2.0s 步长，基础时限 1.2s 无产出直接超时。
                "GEMINI_APP_ACTIVE_WINDOW_SECS": "0.5",
                "GEMINI_APP_EXTEND_STEP_SECS": "2.0",
            },
        )
        p = subprocess.run(
            [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief), "--timeout", "0.02", "--poll", "0.2"],
            env=env, capture_output=True, text=True,
        )
        self.assertEqual(p.returncode, 124, (p.stdout, p.stderr))
        st = json.loads(next((self.state_dir / "tasks").glob("*.json")).read_text(encoding="utf-8"))
        self.assertEqual(int(st.get("extended") or 0), 0, st)

    def test_timeout_extension_respects_3x_cap(self):
        """持续有产出但始终不写 DONE，最多延到原时限 3 倍后退 124。"""
        env = self._base_env(
            connected=[self.parent_a],
            extra={
                "FAKE_CONV_ID": "sidebar.conversation.c_cap001",
                "FAKE_SKIP_INITIAL_RESULT": "1",
                "GEMINI_APP_RUN_CONTINUE_CHECK_SEC": "60",
                # 依据: 基础时限 0.02 分钟(1.2s)，3 倍上限为 3.6s，步长 1.2s 最多延 2 次。
                "GEMINI_APP_ACTIVE_WINDOW_SECS": "1.5",
                "GEMINI_APP_EXTEND_STEP_SECS": "1.2",
            },
        )
        t0 = time.time()
        proc = subprocess.Popen(
            [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief), "--timeout", "0.02", "--poll", "0.2"],
            env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
        )
        try:
            task_root = self.child_a / ".gemini-task"
            step = 0
            while proc.poll() is None and time.time() - t0 < 10.0:
                subs = [p for p in task_root.iterdir() if p.is_dir()] if task_root.is_dir() else []
                if subs:
                    step += 1
                    (subs[0] / "result.md").write_text(f"progress {step}\n" * step, encoding="utf-8")
                time.sleep(0.3)
            out, err = proc.communicate(timeout=10)
        finally:
            if proc.poll() is None:
                proc.kill()
        self.assertEqual(proc.returncode, 124, (out, err))
        st = json.loads(next((self.state_dir / "tasks").glob("*.json")).read_text(encoding="utf-8"))
        self.assertGreaterEqual(int(st.get("extended") or 0), 1, st)
        self.assertLessEqual(int(st.get("extended") or 0), 2, st)

    def test_pool_50_idle_convs_checks_conv_status_at_most_3_times(self):
        """池里有 50 个空闲对话时，一次派发最多调 3 次 conv-status。"""
        self.state_dir.mkdir(parents=True, exist_ok=True)
        mount = str(self.parent_a.resolve())
        # 依据: 任务书要求构造 50 个空闲对话，验证单次派发 conv-status 最多 3 次。
        convs = {}
        for i in range(50):
            convs[f"sidebar.conversation.c_many_{i:03d}"] = {
                "mount_dir": mount,
                "status": "idle",
                "busy_pid": 0,
                "task_id": "",
                "turns": i,
                "last_used_ts": 1000.0 + i,
                "last_done": True,
                "last_outcome": "done",
            }
        (self.state_dir / "conv_pool.json").write_text(
            json.dumps({"conversations": convs}, ensure_ascii=False),
            encoding="utf-8",
        )
        env = self._base_env(
            connected=[self.parent_a],
            extra={
                "FAKE_CONV_STATUS_SEQ": json.dumps(["busy"]),
                "FAKE_CONV_ID": "sidebar.conversation.c_many_003",
            },
        )
        p = subprocess.run(
            [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief), "--timeout", "1", "--poll", "0.2"],
            env=env, capture_output=True, text=True,
        )
        self.assertEqual(p.returncode, 0, (p.stdout, p.stderr))
        status_calls = [r for r in self._read_logs() if r["cmd"] == "conv-status"]
        self.assertEqual(len(status_calls), 3, f"50 个空闲对话单次派发最多查 3 次 conv-status，实际 {len(status_calls)}")

    def test_dispatch_timeout_exits_13_and_releases_lock(self):
        """派发阶段超时（helper 卡住或等锁超时）⇒ 退出 13 且释放 dispatch.lock。"""
        # 1) helper 卡住超过派发整体时限 ⇒ 退出 13 并释放 dispatch.lock
        env = self._base_env(
            connected=[self.parent_a],
            extra={
                "FAKE_DISPATCH_DELAY": "5.0",
                # 依据: 单元测试用 0.8s 派发总时限替代生产 8 分钟，验证超时退 13 并放锁。
                "GEMINI_APP_RUN_DISPATCH_TIMEOUT_SEC": "0.8",
                "GEMINI_APP_RUN_HELPER_TIMEOUT_SEC": "5.0",
            },
        )
        t0 = time.time()
        p = subprocess.run(
            [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief), "--timeout", "1", "--poll", "0.2"],
            env=env, capture_output=True, text=True,
        )
        elapsed = time.time() - t0
        self.assertEqual(p.returncode, 13, (p.stdout, p.stderr))
        self.assertLess(elapsed, 4.0, f"派发超时应尽快退 13，实际耗时 {elapsed:.2f}s")
        st = json.loads(next((self.state_dir / "tasks").glob("*.json")).read_text(encoding="utf-8"))
        self.assertEqual(st.get("status"), "failed")
        self.assertEqual(st.get("exit_code"), 13)
        # 验证 dispatch.lock 已释放（非阻塞拿锁应立即成功）
        lock_file = self.state_dir / "dispatch.lock"
        with open(lock_file, "w") as lf:
            fcntl.flock(lf.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            # 2) 在本进程持锁期间另起派发，应在派发总时限内超时退 13
            env2 = self._base_env(
                connected=[self.parent_a],
                extra={"GEMINI_APP_RUN_DISPATCH_TIMEOUT_SEC": "0.6"},
            )
            t1 = time.time()
            p2 = subprocess.run(
                [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief), "--timeout", "1", "--poll", "0.2"],
                env=env2, capture_output=True, text=True,
            )
            elapsed2 = time.time() - t1
            fcntl.flock(lf.fileno(), fcntl.LOCK_UN)
        self.assertEqual(p2.returncode, 13, (p2.stdout, p2.stderr))
        self.assertLess(elapsed2, 4.0, f"等锁超时应尽快退 13，实际耗时 {elapsed2:.2f}s")

    def test_sigterm_before_start_exits_13_and_releases_lock(self):
        """未开工（无 conv_id）时收到 SIGTERM ⇒ 退出 13 而非 130，且释放 dispatch.lock。"""
        env = self._base_env(
            connected=[self.parent_a],
            extra={"FAKE_DISPATCH_DELAY": "5.0"},
        )
        proc = subprocess.Popen(
            [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief), "--timeout", "1", "--poll", "0.2"],
            env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
        )
        try:
            # 依据: 最多等 5 秒待进程进入 dispatching 状态后发送 SIGTERM。
            deadline = time.time() + 5.0
            while time.time() < deadline and not list((self.state_dir / "tasks").glob("*.json")):
                time.sleep(0.05)
            time.sleep(0.2)
            proc.send_signal(signal.SIGTERM)
            out, err = proc.communicate(timeout=10)
        finally:
            if proc.poll() is None:
                proc.kill()
        self.assertEqual(proc.returncode, 13, (proc.returncode, out, err))
        st = json.loads(next((self.state_dir / "tasks").glob("*.json")).read_text(encoding="utf-8"))
        self.assertEqual(st.get("exit_code"), 13, st)
        self.assertEqual(st.get("status"), "failed", st)
        # 验证 dispatch.lock 已释放
        lock_file = self.state_dir / "dispatch.lock"
        with open(lock_file, "w") as lf:
            fcntl.flock(lf.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            fcntl.flock(lf.fileno(), fcntl.LOCK_UN)

    def test_pool_prunes_excess_idle_convs_per_mount(self):
        """每个挂载目录空闲对话超过上限 K=3 时从 conv_pool.json 摘除多余条目，保留最近使用的 3 个空闲及全部活跃 busy 对话。"""
        self.state_dir.mkdir(parents=True, exist_ok=True)
        other_root = self.root / "other_root"
        other_root.mkdir(parents=True, exist_ok=True)
        mount_a = str(self.parent_a.resolve())
        mount_b = str(other_root.resolve())
        convs = {}
        # 依据: 构造 10 个 mount_a 空闲 + 2 个活跃 busy + 6 个 mount_b 空闲，验证修剪后每目录仅留 3 个空闲且不碰 busy。
        for i in range(10):
            convs[f"sidebar.conversation.c_a_idle_{i:02d}"] = {
                "mount_dir": mount_a,
                "status": "idle",
                "busy_pid": 0,
                "task_id": "",
                "turns": 1,
                "last_used_ts": 100.0 + i,
                "last_done": True,
                "last_outcome": "done",
            }
        for i in range(2):
            convs[f"sidebar.conversation.c_a_busy_{i:02d}"] = {
                "mount_dir": mount_a,
                "status": "busy",
                "busy_pid": os.getpid(),
                "task_id": f"t_busy_{i}",
                "turns": 1,
                "last_used_ts": 50.0 + i,
                "last_done": False,
                "last_outcome": "running",
            }
        for i in range(6):
            convs[f"sidebar.conversation.c_b_idle_{i:02d}"] = {
                "mount_dir": mount_b,
                "status": "idle",
                "busy_pid": 0,
                "task_id": "",
                "turns": 1,
                "last_used_ts": 200.0 + i,
                "last_done": True,
                "last_outcome": "done",
            }
        pool_file = self.state_dir / "conv_pool.json"
        pool_file.write_text(json.dumps({"conversations": convs}, ensure_ascii=False), encoding="utf-8")
        env = self._base_env(
            connected=[self.parent_a, other_root],
            extra={"FAKE_CONV_ID": "sidebar.conversation.c_a_idle_09", "GEMINI_APP_RUN_RESERVE_SEC": "0"},
        )
        p = subprocess.run(
            [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief), "--timeout", "1", "--poll", "0.2"],
            env=env, capture_output=True, text=True,
        )
        self.assertEqual(p.returncode, 0, (p.stdout, p.stderr))
        pool_after = json.loads(pool_file.read_text(encoding="utf-8"))["conversations"]
        a_idle = [cid for cid, e in pool_after.items() if e["mount_dir"] == mount_a and e["status"] == "idle"]
        a_busy = [cid for cid, e in pool_after.items() if e["mount_dir"] == mount_a and e["status"] == "busy"]
        b_idle = [cid for cid, e in pool_after.items() if e["mount_dir"] == mount_b and e["status"] == "idle"]
        self.assertEqual(len(a_idle), 3, a_idle)
        self.assertEqual(sorted(a_idle), ["sidebar.conversation.c_a_idle_07", "sidebar.conversation.c_a_idle_08", "sidebar.conversation.c_a_idle_09"])
        self.assertEqual(sorted(a_busy), ["sidebar.conversation.c_a_busy_00", "sidebar.conversation.c_a_busy_01"])
        self.assertEqual(len(b_idle), 3, b_idle)
        self.assertEqual(sorted(b_idle), ["sidebar.conversation.c_b_idle_03", "sidebar.conversation.c_b_idle_04", "sidebar.conversation.c_b_idle_05"])

    def test_dispatch_calls_rename_conv_and_reuse_renames_again(self):
        """派发拿到 conv_id 后调 rename-conv 改名，复用对话时同样改成新名字，且标题不超过 28 字。"""
        cid = "sidebar.conversation.c_ren001"
        title1 = "AI-Harness·改名测试·#a1b2"
        env1 = self._base_env(
            connected=[self.parent_a],
            extra={"FAKE_CONV_ID": cid, "GEMINI_APP_RUN_RESERVE_SEC": "0"},
        )
        p1 = subprocess.run(
            [
                str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief),
                "--line", "AI-Harness", "--app-tag", "a1b2", "--conv-title", title1,
                "--timeout", "1", "--poll", "0.2",
            ],
            env=env1, capture_output=True, text=True,
        )
        self.assertEqual(p1.returncode, 0, (p1.stdout, p1.stderr))
        rename_logs = [r for r in self._read_logs() if r["cmd"] == "rename-conv"]
        self.assertEqual(len(rename_logs), 1, rename_logs)
        self.assertEqual(rename_logs[0]["conv_id"], cid)
        self.assertEqual(rename_logs[0]["title"], title1)
        self.assertLessEqual(len(rename_logs[0]["title"]), 28)
        st = json.loads(next((self.state_dir / "tasks").glob("*.json")).read_text(encoding="utf-8"))
        self.assertTrue(st.get("rename_ok"), st)
        self.assertEqual(st.get("conv_title"), title1)
        self.assertEqual(st.get("app_tag"), "a1b2")

        # 复用同一对话派第二件时同样改成新名字
        title2 = "AI-Harness·第二件复用·#c3d4"
        p2 = subprocess.run(
            [
                str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief),
                "--line", "AI-Harness", "--app-tag", "c3d4", "--conv-title", title2,
                "--timeout", "1", "--poll", "0.2",
            ],
            env=env1, capture_output=True, text=True,
        )
        self.assertEqual(p2.returncode, 0, (p2.stdout, p2.stderr))
        rename_logs2 = [r for r in self._read_logs() if r["cmd"] == "rename-conv"]
        self.assertEqual(len(rename_logs2), 2, rename_logs2)
        self.assertEqual(rename_logs2[1]["conv_id"], cid)
        self.assertEqual(rename_logs2[1]["title"], title2)
        pool = json.loads((self.state_dir / "conv_pool.json").read_text(encoding="utf-8"))
        self.assertEqual(pool["conversations"][cid]["conv_title"], title2)
        self.assertEqual(pool["conversations"][cid]["app_tag"], "c3d4")

    def test_rename_conv_failure_warns_without_failing_task(self):
        """rename-conv 失败时只记警告与 rename_error，不影响派活与结果产出。"""
        cid = "sidebar.conversation.c_ren_fail"
        title = "AI-Harness·改名失败·#e5f6"
        env = self._base_env(
            connected=[self.parent_a],
            extra={"FAKE_CONV_ID": cid, "FAKE_RENAME_FAIL": "1"},
        )
        p = subprocess.run(
            [
                str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief),
                "--line", "AI-Harness", "--app-tag", "e5f6", "--conv-title", title,
                "--timeout", "1", "--poll", "0.2",
            ],
            env=env, capture_output=True, text=True,
        )
        self.assertEqual(p.returncode, 0, (p.stdout, p.stderr))
        self.assertIn("重命名会话", p.stderr)
        self.assertIn("不影响任务继续", p.stderr)
        result_path = Path(p.stdout.strip())
        self.assertTrue(result_path.is_file())
        st = json.loads(next((self.state_dir / "tasks").glob("*.json")).read_text(encoding="utf-8"))
        self.assertFalse(st.get("rename_ok"), st)
        self.assertIn("重命名", st.get("rename_error", ""))

    def test_reserved_conv_excluded_for_new_dispatch_after_done(self):
        """件结束后对话进入 reserved_until 保留期，期间 pool-free 不可用、新件不复用它而改开新对话。"""
        cid = "sidebar.conversation.c_res001"
        # 依据: 单元测试用 60 秒保留期替代生产 2 小时，足以覆盖相邻两次派发
        env1 = self._base_env(
            connected=[self.parent_a],
            extra={"FAKE_CONV_ID": cid, "GEMINI_APP_RUN_RESERVE_SEC": "60"},
        )
        t_before = time.time()
        p1 = subprocess.run(
            [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief), "--timeout", "1", "--poll", "0.2"],
            env=env1, capture_output=True, text=True,
        )
        self.assertEqual(p1.returncode, 0, (p1.stdout, p1.stderr))
        pool = json.loads((self.state_dir / "conv_pool.json").read_text(encoding="utf-8"))
        self.assertGreater(pool["conversations"][cid].get("reserved_until", 0), t_before + 30.0)

        # 保留期内 pool-free 不应计为空闲可复用
        pf = subprocess.run([str(CLI_BIN), "pool-free", "--dir", str(self.child_a), "--json"], env=env1, capture_output=True, text=True)
        self.assertEqual(pf.returncode, 1, (pf.stdout, pf.stderr))
        self.assertEqual(json.loads(pf.stdout)["free_count"], 0)

        # 新件派发应把 c_res001 放进 excluded_convs，改开新对话
        env2 = self._base_env(
            connected=[self.parent_a],
            extra={"FAKE_SIMULATE_NEW_MENU": "1", "GEMINI_APP_RUN_RESERVE_SEC": "60"},
        )
        p2 = subprocess.run(
            [
                str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief),
                "--timeout", "1", "--poll", "0.2", "--allow-folder-menu",
            ],
            env=env2, capture_output=True, text=True,
        )
        self.assertEqual(p2.returncode, 0, (p2.stdout, p2.stderr))
        dispatches = [r for r in self._read_logs() if r["cmd"] == "dispatch"]
        self.assertEqual(len(dispatches), 2, dispatches)
        self.assertNotIn(cid, dispatches[1]["preferred_convs"])
        self.assertIn(cid, dispatches[1]["excluded_convs"])
        self.assertIn("模式=new_menu", p2.stderr)

    def test_followup_allowed_during_reserve_and_extends_reserved_until(self):
        """reserved 期内原主人 followup(--conv-id) 可正常使用，完成后顺延 reserved_until。"""
        self.state_dir.mkdir(parents=True, exist_ok=True)
        cid = "sidebar.conversation.c_res_fu"
        old_reserved = time.time() + 5.0
        (self.state_dir / "conv_pool.json").write_text(json.dumps({
            "conversations": {
                cid: {
                    "mount_dir": str(self.parent_a.resolve()),
                    "status": "idle",
                    "busy_pid": 0,
                    "task_id": "",
                    "turns": 1,
                    "last_used_ts": time.time() - 10.0,
                    "last_done": True,
                    "last_outcome": "done",
                    "reserved_until": old_reserved,
                }
            }
        }, ensure_ascii=False), encoding="utf-8")
        # 依据: 追问完成后按 120 秒新保留期顺延，显著大于原 5 秒剩余
        env = self._base_env(
            connected=[self.parent_a],
            extra={
                "FAKE_CONV_STATUS_SEQ": json.dumps(["idle"]),
                "FAKE_CONTINUE_DONE_ON_CALL": "1",
                "FAKE_CONTINUE_RESULT_DIR": str(self.child_a),
                "GEMINI_APP_RUN_RESERVE_SEC": "120",
            },
        )
        p = subprocess.run(
            [
                str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief),
                "--conv-id", cid, "--timeout", "1", "--poll", "0.2",
            ],
            env=env, capture_output=True, text=True,
        )
        self.assertEqual(p.returncode, 0, (p.stdout, p.stderr))
        pool_after = json.loads((self.state_dir / "conv_pool.json").read_text(encoding="utf-8"))
        new_reserved = pool_after["conversations"][cid].get("reserved_until", 0.0)
        self.assertGreater(new_reserved, old_reserved + 60.0, f"followup 后应顺延 reserved_until: old={old_reserved}, new={new_reserved}")

    def test_expired_reserve_returns_to_reusable_pool(self):
        """reserved_until 过期后，对话回到可复用池，pool-free 与新件派发均可选中它。"""
        self.state_dir.mkdir(parents=True, exist_ok=True)
        cid = "sidebar.conversation.c_res_exp"
        (self.state_dir / "conv_pool.json").write_text(json.dumps({
            "conversations": {
                cid: {
                    "mount_dir": str(self.parent_a.resolve()),
                    "status": "idle",
                    "busy_pid": 0,
                    "task_id": "",
                    "turns": 1,
                    "last_used_ts": time.time() - 8000.0,
                    "last_done": True,
                    "last_outcome": "done",
                    "reserved_until": time.time() - 10.0,
                }
            }
        }, ensure_ascii=False), encoding="utf-8")
        env = self._base_env(
            connected=[self.parent_a],
            extra={"FAKE_SIMULATE_NEW_MENU": "1"},
        )
        pf = subprocess.run([str(CLI_BIN), "pool-free", "--dir", str(self.child_a), "--json"], env=env, capture_output=True, text=True)
        self.assertEqual(pf.returncode, 0, (pf.stdout, pf.stderr))
        self.assertIn(cid, json.loads(pf.stdout)["free_conv_ids"])

        p = subprocess.run(
            [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief), "--timeout", "1", "--poll", "0.2"],
            env=env, capture_output=True, text=True,
        )
        self.assertEqual(p.returncode, 0, (p.stdout, p.stderr))
        dispatches = [r for r in self._read_logs() if r["cmd"] == "dispatch"]
        self.assertEqual(len(dispatches), 1, dispatches)
        self.assertEqual(dispatches[0]["preferred_convs"], [cid])
        self.assertIn("模式=reuse", p.stderr)

    def test_rename_conv_subcommand_cli_and_native_arg_validation(self):
        """gemini-app-run rename-conv 子命令透传 helper（含失败透传），且原生 gemini-ax-helper 缺参安全拒绝。"""
        env = self._base_env(connected=[self.parent_a])
        p_ok = subprocess.run(
            [str(CLI_BIN), "rename-conv", "--conv-id", "sidebar.conversation.c_cli01", "--title", "FDE·核查·#1a2b"],
            env=env, capture_output=True, text=True,
        )
        self.assertEqual(p_ok.returncode, 0, (p_ok.stdout, p_ok.stderr))
        self.assertTrue(json.loads(p_ok.stdout.strip())["renamed"])

        env_fail = self._base_env(connected=[self.parent_a], extra={"FAKE_RENAME_FAIL": "1"})
        p_fail = subprocess.run(
            [str(CLI_BIN), "rename-conv", "--conv-id", "sidebar.conversation.c_cli01", "--title", "FDE·核查·#1a2b"],
            env=env_fail, capture_output=True, text=True,
        )
        self.assertEqual(p_fail.returncode, 14, (p_fail.stdout, p_fail.stderr))
        self.assertFalse(json.loads(p_fail.stdout.strip())["renamed"])

        p_bad = subprocess.run([str(HELPER_BIN), "rename-conv"], capture_output=True, text=True)
        self.assertIn(p_bad.returncode, (2, 10), (p_bad.stdout, p_bad.stderr))
        self.assertFalse(json.loads(p_bad.stdout.strip())["ok"])

    def test_fair_lock_priority_and_fcfs_order(self):
        """两级优先级 + FCFS 排队锁：高优(0级 conv-status/stop-conv) 优先于低优(1级 dispatch)，同级先来先服务，且记录 lock_hold.jsonl。"""
        self.state_dir.mkdir(parents=True, exist_ok=True)
        worker_code = (
            "import importlib.util, sys, time; "
            "from pathlib import Path; "
            "from importlib.machinery import SourceFileLoader; "
            "spec = importlib.util.spec_from_loader('gar', SourceFileLoader('gar', sys.argv[1])); "
            "m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m); "
            "action, prio, hold = sys.argv[2], int(sys.argv[3]), float(sys.argv[4]); "
            "\nwith m.fair_lock(action, prio) as ok:\n"
            "    assert ok\n"
            "    time.sleep(hold)\n"
        )
        env = dict(os.environ, GEMINI_APP_RUN_STATE_DIR=str(self.state_dir), PYTHONPATH=str(WORK_DIR))
        p_holder = subprocess.Popen([sys.executable, "-c", worker_code, str(CLI_BIN), "dispatch_holder", "1", "1.0"], env=env)
        time.sleep(0.15)
        p_low1 = subprocess.Popen([sys.executable, "-c", worker_code, str(CLI_BIN), "dispatch_low_1", "1", "0.05"], env=env)
        time.sleep(0.1)
        p_low2 = subprocess.Popen([sys.executable, "-c", worker_code, str(CLI_BIN), "dispatch_low_2", "1", "0.05"], env=env)
        time.sleep(0.1)
        p_high1 = subprocess.Popen([sys.executable, "-c", worker_code, str(CLI_BIN), "conv-status_high_1", "0", "0.05"], env=env)
        time.sleep(0.1)
        p_high2 = subprocess.Popen([sys.executable, "-c", worker_code, str(CLI_BIN), "stop-conv_high_2", "0", "0.05"], env=env)
        for p in (p_holder, p_low1, p_low2, p_high1, p_high2):
            self.assertEqual(p.wait(timeout=15), 0)
        records = [
            json.loads(line)
            for line in (self.state_dir / "lock_hold.jsonl").read_text(encoding="utf-8").splitlines()
            if line.strip()
        ]
        actions = [r["action"] for r in records]
        self.assertEqual(
            actions,
            ["dispatch_holder", "conv-status_high_1", "stop-conv_high_2", "dispatch_low_1", "dispatch_low_2"],
            records,
        )
        for r in records:
            self.assertIn("wait_sec", r)
            self.assertIn("hold_sec", r)

    def test_fair_lock_cleans_dead_ticket(self):
        """队列前端存在已死进程的残留票据时，后续进程应自动清理死票并成功拿到锁。"""
        qdir = self.state_dir / "lock_queue"
        qdir.mkdir(parents=True, exist_ok=True)
        dead_p = subprocess.Popen([sys.executable, "-c", "pass"])
        dead_p.wait(timeout=5)
        dead_ticket = qdir / f"0_0000000000000000001_{dead_p.pid}_000001.ticket"
        dead_ticket.write_text(f"{dead_p.pid} dead\n", encoding="utf-8")
        old_ts = time.time() - 5.0
        os.utime(dead_ticket, (old_ts, old_ts))
        worker_code = (
            "import importlib.util, sys; "
            "from importlib.machinery import SourceFileLoader; "
            "spec = importlib.util.spec_from_loader('gar', SourceFileLoader('gar', sys.argv[1])); "
            "m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m); "
            "\nwith m.fair_lock('conv-status', 0, wait_sec=2.0) as ok:\n"
            "    assert ok\n"
        )
        env = dict(os.environ, GEMINI_APP_RUN_STATE_DIR=str(self.state_dir), PYTHONPATH=str(WORK_DIR))
        res = subprocess.run([sys.executable, "-c", worker_code, str(CLI_BIN)], env=env, capture_output=True, text=True, timeout=10)
        self.assertEqual(res.returncode, 0, (res.stdout, res.stderr))
        self.assertFalse(dead_ticket.exists())

    def test_lock_busy_writes_alive_and_alerts_local(self):
        """锁忙时只要进程活着且结果文件/任务目录在变就照样写 .alive；连续超时抢不到锁记录一次本地告警。"""
        self.state_dir.mkdir(parents=True, exist_ok=True)
        alerts_log = self.state_dir / "alerts.jsonl"
        env = self._base_env(
            connected=[self.parent_a],
            extra={
                "FAKE_SKIP_INITIAL_RESULT": "1",
                "FAKE_CONV_STATUS_SEQ": json.dumps(["busy"]),
                "GEMINI_APP_RUN_CONTINUE_CHECK_SEC": "0.3",
                "GEMINI_APP_STATUS_LOCK_WAIT_SEC": "0.25",
                "GEMINI_APP_LOCK_BUSY_ALERT_SECS": "0.8",
            },
        )
        proc = subprocess.Popen(
            [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief), "--timeout", "0.5", "--poll", "0.2", "--allow-folder-menu"],
            env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
        )
        blocker = None
        try:
            # 等派发完成进入 running 状态
            deadline = time.time() + 8.0
            state_file = None
            task_dir = None
            while time.time() < deadline:
                files = list((self.state_dir / "tasks").glob(f"*-{proc.pid}.json"))
                if files:
                    st = json.loads(files[0].read_text(encoding="utf-8"))
                    if st.get("status") == "running":
                        state_file = files[0]
                        task_dir = Path(st["result_path"]).parent
                        break
                time.sleep(0.05)
            self.assertIsNotNone(state_file, "未进入 running 状态")

            # 占住 dispatch.lock 约 3.5 秒，期间持续向 result.md 追加内容
            lock_ready = self.root / "blocker.ready"
            lock_code = (
                "import fcntl, pathlib, sys, time; "
                "f = open(sys.argv[1], 'a+'); "
                "fcntl.flock(f.fileno(), fcntl.LOCK_EX); "
                "pathlib.Path(sys.argv[2]).write_text('1'); "
                "time.sleep(3.5); "
                "fcntl.flock(f.fileno(), fcntl.LOCK_UN)"
            )
            blocker = subprocess.Popen([sys.executable, "-c", lock_code, str(self.state_dir / "dispatch.lock"), str(lock_ready)])
            ready_dl = time.time() + 5.0
            while time.time() < ready_dl and not lock_ready.exists():
                time.sleep(0.02)
            self.assertTrue(lock_ready.exists())
            alive_file = task_dir / ".alive"
            result_file = task_dir / "result.md"
            initial_alive = alive_file.read_text(encoding="utf-8") if alive_file.exists() else ""
            time.sleep(0.4)
            result_file.write_text("step1\n", encoding="utf-8")
            time.sleep(1.0)
            result_file.write_text("step1\nstep2\n", encoding="utf-8")
            time.sleep(1.4)
            # 锁忙期间应刷新 .alive，且记录 lock_busy=True 并触发一次信箱告警
            self.assertTrue(alive_file.exists())
            self.assertNotEqual(alive_file.read_text(encoding="utf-8"), initial_alive)
            st_mid = json.loads(state_file.read_text(encoding="utf-8"))
            self.assertTrue(st_mid.get("lock_busy"), st_mid)
            self.assertTrue(st_mid.get("lock_busy_alerted"), st_mid)
            blocker.wait(timeout=5)
            blocker = None

            # 写 DONE 正常收尾
            result_file.write_text("step1\nstep2\nDONE\n", encoding="utf-8")
            out, err = proc.communicate(timeout=15)
            self.assertEqual(proc.returncode, 0, (proc.returncode, out, err))
        finally:
            if blocker is not None and blocker.poll() is None:
                blocker.kill()
            if proc.poll() is None:
                proc.kill()

        self.assertTrue(alerts_log.exists(), "连续锁忙超时未记录本地告警")
        alert_calls = [json.loads(line) for line in alerts_log.read_text(encoding="utf-8").splitlines() if line.strip()]
        self.assertEqual(len(alert_calls), 1, alert_calls)
        self.assertEqual(alert_calls[0].get("kind"), "lock_busy", alert_calls)
        self.assertIn("dispatch.lock", alert_calls[0].get("text", ""))

    def test_stress_40_concurrent_dispatch_and_polling_with_30s_hold(self):
        """压测：40 个件同时派发+轮询（每次慢派发持锁 30 秒），断言每个轮询件两次状态查询间隔<=3分钟、停对话2分钟内拿到锁。"""
        self.state_dir.mkdir(parents=True, exist_ok=True)
        slow_brief = self.root / "slow_brief.md"
        slow_brief.write_text("SLOW_DISPATCH\n请完成任务并写入 result.md。\n", encoding="utf-8")

        n_pollers = 30
        n_slow_dispatchers = 10
        poller_procs = []
        # 1) 先启动 30 个轮询件（瞬间完成派发，进入 conv-status 轮询阶段）
        for i in range(n_pollers):
            env = self._base_env(
                connected=[self.parent_a],
                extra={
                    "FAKE_SIMULATE_NEW_MENU": "1",
                    "FAKE_SKIP_INITIAL_RESULT": "1",
                    "FAKE_CONV_STATUS_SEQ": json.dumps(["busy"]),
                    "GEMINI_APP_RUN_CONTINUE_CHECK_SEC": "5.0",
                    "GEMINI_APP_RUN_DISABLE_INBOX": "1",
                },
            )
            p = subprocess.Popen(
                [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief), "--timeout", "4", "--poll", "1.0", "--allow-folder-menu"],
                env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            )
            poller_procs.append(p)

        # 等待 30 个轮询件都进入 running 状态
        poller_states = {}
        deadline_ready = time.time() + 25.0
        while time.time() < deadline_ready:
            for p in poller_procs:
                if p.pid in poller_states:
                    continue
                files = list((self.state_dir / "tasks").glob(f"*-{p.pid}.json"))
                if files:
                    try:
                        st = json.loads(files[0].read_text(encoding="utf-8"))
                        if st.get("status") == "running":
                            poller_states[p.pid] = (files[0], st)
                    except Exception:
                        pass
            if len(poller_states) == n_pollers:
                break
            time.sleep(0.2)
        self.assertEqual(len(poller_states), n_pollers, f"仅 {len(poller_states)}/{n_pollers} 轮询件进入 running")

        # 2) 同时启动 10 个慢派发件（每次派发持锁 30 秒，共 40 个件同时运行）
        slow_procs = []
        for i in range(n_slow_dispatchers):
            env = self._base_env(
                connected=[self.parent_a],
                extra={
                    "FAKE_SIMULATE_NEW_MENU": "1",
                    "FAKE_SLOW_DISPATCH_MARKER": "SLOW_DISPATCH",
                    "FAKE_SLOW_DISPATCH_DELAY": "30.0",
                    "FAKE_SKIP_INITIAL_RESULT": "1",
                    "FAKE_CONV_STATUS_SEQ": json.dumps(["busy"]),
                    "GEMINI_APP_RUN_CONTINUE_CHECK_SEC": "5.0",
                    "GEMINI_APP_RUN_DISPATCH_TIMEOUT_SEC": "120",
                    "GEMINI_APP_RUN_DISABLE_INBOX": "1",
                },
            )
            p = subprocess.Popen(
                [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(slow_brief), "--timeout", "3", "--poll", "1.0", "--allow-folder-menu"],
                env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            )
            slow_procs.append(p)

        stop_target_conv = ""
        stop_sent_ts = 0.0
        try:
            # 等待跨越两轮 30 秒派发持锁（至少 75 秒），在第 15 秒时向第 0 个轮询件发 SIGTERM 测停对话延迟
            t_slow_start = time.time()
            time.sleep(15.0)
            stop_target_conv = poller_states[poller_procs[0].pid][1].get("conv_id", "")
            stop_sent_ts = time.time()
            poller_procs[0].send_signal(signal.SIGTERM)
            poller_procs[0].wait(timeout=120)

            rem_sleep = (t_slow_start + 75.0) - time.time()
            if rem_sleep > 0:
                time.sleep(rem_sleep)
            # 结束所有剩余件
            for p in poller_procs[1:]:
                rpath = Path(poller_states[p.pid][1]["result_path"])
                rpath.parent.mkdir(parents=True, exist_ok=True)
                rpath.write_text("stress_done\nDONE\n", encoding="utf-8")
            for p in poller_procs[1:]:
                self.assertEqual(p.wait(timeout=30), 0)
            for p in slow_procs:
                if p.poll() is None:
                    p.terminate()
            for p in slow_procs:
                try:
                    p.wait(timeout=15)
                except subprocess.TimeoutExpired:
                    p.kill()
        finally:
            for p in poller_procs + slow_procs:
                if p.poll() is None:
                    p.kill()

        logs = self._read_logs()
        # 3) 断言 click-stop / stop-conv 在 2 分钟(120秒)内拿到锁
        stop_logs = [e for e in logs if e.get("cmd") in ("click-stop", "stop-conv") and e.get("conv_id") == stop_target_conv]
        self.assertTrue(stop_logs, "未记录到 click-stop / stop-conv 调用")
        stop_latency = stop_logs[0]["t"] - stop_sent_ts
        self.assertLessEqual(stop_latency, 120.0, f"stop-conv 拿锁超时: {stop_latency:.2f}s")

        # 4) 断言每个活着的轮询件两次状态查询间隔不超过 3 分钟(180秒)
        by_conv = {}
        for e in logs:
            if e.get("cmd") == "conv-status" and e.get("conv_id"):
                by_conv.setdefault(e["conv_id"], []).append(e["t"])
        checked_convs = 0
        for p in poller_procs[1:]:
            st = poller_states[p.pid][1]
            cid = st.get("conv_id", "")
            ts_list = sorted(by_conv.get(cid, []))
            self.assertGreaterEqual(len(ts_list), 2, f"{cid} 轮询次数不足 2 次: {len(ts_list)}")
            checked_convs += 1
            for a, b in zip(ts_list, ts_list[1:]):
                self.assertLessEqual(b - a, 180.0, f"{cid} 两次状态查询间隔超过 3 分钟: {b - a:.2f}s")
        self.assertEqual(checked_convs, n_pollers - 1)

    def _load_cli_module(self, state_dir: Path):
        loader = importlib.machinery.SourceFileLoader("gemini_app_run_mod", str(CLI_BIN))
        spec = importlib.util.spec_from_loader("gemini_app_run_mod", loader)
        mod = importlib.util.module_from_spec(spec)
        loader.exec_module(mod)
        mod.STATE_DIR = state_dir
        mod.TASKS_DIR = state_dir / "tasks"
        mod.LOCK_FILE = state_dir / "dispatch.lock"
        mod.LOCK_QUEUE_DIR = state_dir / "lock_queue"
        mod.LOCK_HOLD_LOG_FILE = state_dir / "lock_hold.jsonl"
        mod.HELPER_METRICS_FILE = state_dir / "helper_metrics.jsonl"
        mod.APP_HEALTH_STATE_FILE = state_dir / "app_health.json"
        mod.POOL_FILE = state_dir / "conv_pool.json"
        mod.ensure_state_dirs()
        return mod

    def test_app_slow_criteria_hit_and_miss(self):
        """判据命中/不命中：conv-status 中位数超阈值、连续 dispatch 超时及滚动截断。"""
        mod = self._load_cli_module(self.state_dir)
        # 1) 样本不足 5 条不命中
        for dur in (25.0, 25.0, 25.0, 25.0):
            mod.record_helper_metric("conv-status", dur, ok=True, timeout=False, code=0)
        slow, _reason, _details = mod.evaluate_app_slow()
        self.assertFalse(slow)

        # 2) 再补 1 条正常值不够拉低，但先测中位数<=15.0s 不命中
        mod.save_app_health_state({"last_restart_ts": time.time()})
        time.sleep(0.01)
        for dur in (3.1, 3.0, 25.0, 3.2, 2.9):
            mod.record_helper_metric("conv-status", dur, ok=True, timeout=False, code=0)
        slow, _reason, details = mod.evaluate_app_slow()
        self.assertFalse(slow)
        self.assertAlmostEqual(details["conv_status_median_sec"], 3.1, places=1)

        # 3) 最近 5 条 conv-status 中位数 > 15.0s -> 命中
        for dur in (22.0, 25.0, 18.0, 20.0, 26.0):
            mod.record_helper_metric("conv-status", dur, ok=True, timeout=False, code=0)
        slow, reason, details = mod.evaluate_app_slow()
        self.assertTrue(slow)
        self.assertIn("conv-status 中位数", reason)
        self.assertEqual(details["reason_type"], "conv_status_slow")

        # 4) 连续 2 次 dispatch 超时 -> 命中（1 次不命中）
        mod.save_app_health_state({"last_restart_ts": time.time()})
        time.sleep(0.01)
        mod.record_helper_metric("dispatch", 150.0, ok=False, timeout=True, code=13)
        self.assertFalse(mod.evaluate_app_slow()[0])
        mod.record_helper_metric("dispatch", 150.0, ok=False, timeout=True, code=13)
        slow_dp, reason_dp, details_dp = mod.evaluate_app_slow()
        self.assertTrue(slow_dp)
        self.assertIn("dispatch 超时", reason_dp)
        self.assertEqual(details_dp["reason_type"], "dispatch_timeout_streak")

        # 5) 滚动文件超过上限后自动截断
        for _ in range(mod.HELPER_METRICS_MAX_LINES + 10):
            mod.record_helper_metric("conv-status", 3.0, ok=True, timeout=False, code=0)
        line_count = len(mod.HELPER_METRICS_FILE.read_text(encoding="utf-8").splitlines())
        self.assertLessEqual(line_count, mod.HELPER_METRICS_MAX_LINES)

    def test_app_restart_cooldown_blocks_repeat_restart(self):
        """冷却生效：冷却期内不重复重启，过冷却期后允许重启。"""
        mod = self._load_cli_module(self.state_dir)
        old_env = os.environ.get("GEMINI_APP_RUN_ENABLE_AUTO_RESTART")
        os.environ["GEMINI_APP_RUN_ENABLE_AUTO_RESTART"] = "1"
        try:
            now = time.time()
            mod.save_app_health_state({"last_restart_ts": now - 60.0})
            for dur in (24.0, 25.0, 26.0, 22.0, 25.0):
                mod.record_helper_metric("conv-status", dur, ok=True, timeout=False, code=0)

            restart_calls = []
            mod.restart_gemini_app_process = lambda probe_conv_id="": (
                restart_calls.append(probe_conv_id) or (True, "重启后 conv-status 3.1s", 3.5)
            )
            mod.record_app_restart_event = lambda *a, **kw: True

            restarted, info = mod.maybe_auto_restart_gemini_app_locked({"conversations": {}}, now_ts=now)
            self.assertFalse(restarted)
            self.assertEqual(info.get("skipped"), "cooldown")
            self.assertEqual(len(restart_calls), 0)

            # 过冷却期（>1800s）后允许再次重启
            mod.save_app_health_state({"last_restart_ts": now - 2000.0})
            restarted2, info2 = mod.maybe_auto_restart_gemini_app_locked({"conversations": {}}, now_ts=now)
            self.assertTrue(restarted2)
            self.assertTrue(info2.get("restarted"))
            self.assertEqual(len(restart_calls), 1)
        finally:
            if old_env is None:
                os.environ.pop("GEMINI_APP_RUN_ENABLE_AUTO_RESTART", None)
            else:
                os.environ["GEMINI_APP_RUN_ENABLE_AUTO_RESTART"] = old_env

    def test_preventive_restart_skipped_when_busy_and_runs_when_idle(self):
        """有 busy 会话时不做预防性重启，无 busy 会话且超过运行时长阈值时触发预防性重启。"""
        mod = self._load_cli_module(self.state_dir)
        old_env = os.environ.get("GEMINI_APP_RUN_ENABLE_AUTO_RESTART")
        os.environ["GEMINI_APP_RUN_ENABLE_AUTO_RESTART"] = "1"
        try:
            mod.get_gemini_app_uptime_sec = lambda: 80000.0
            mod.inspect_composer_draft = lambda include_text=False: (False, 0, "")
            restart_calls = []
            mod.restart_gemini_app_process = lambda probe_conv_id="": (
                restart_calls.append(probe_conv_id) or (True, "重启后 dump 1.2s", 2.8)
            )
            mod.record_app_restart_event = lambda *a, **kw: True

            busy_pool = {
                "conversations": {
                    "conv-busy-1": {
                        "mount_dir": str(self.parent_a),
                        "status": "busy",
                        "busy_pid": os.getpid(),
                        "task_id": "t-busy-1",
                    }
                }
            }
            restarted_busy, info_busy = mod.maybe_auto_restart_gemini_app_locked(busy_pool)
            self.assertFalse(restarted_busy)
            self.assertEqual(info_busy.get("skipped"), "healthy")
            self.assertEqual(len(restart_calls), 0)

            idle_pool = {
                "conversations": {
                    "conv-idle-1": {
                        "mount_dir": str(self.parent_a),
                        "status": "idle",
                        "busy_pid": 0,
                        "task_id": "",
                    }
                }
            }
            restarted_idle, info_idle = mod.maybe_auto_restart_gemini_app_locked(idle_pool)
            self.assertTrue(restarted_idle)
            self.assertIn("主动预防", info_idle.get("reason", ""))
            self.assertEqual(len(restart_calls), 1)
        finally:
            if old_env is None:
                os.environ.pop("GEMINI_APP_RUN_ENABLE_AUTO_RESTART", None)
            else:
                os.environ["GEMINI_APP_RUN_ENABLE_AUTO_RESTART"] = old_env

    def test_preventive_restart_skips_with_composer_draft_and_slow_restart_backs_up_draft(self):
        """主动预防重启检测到输入框草稿时跳过；故障慢速重启前将草稿安全落盘备份（0600）。"""
        mod = self._load_cli_module(self.state_dir)
        old_env = os.environ.get("GEMINI_APP_RUN_ENABLE_AUTO_RESTART")
        os.environ["GEMINI_APP_RUN_ENABLE_AUTO_RESTART"] = "1"
        try:
            mod.get_gemini_app_uptime_sec = lambda: 80000.0
            draft_text = "还没发出去的重要提示词草稿"
            mod.inspect_composer_draft = lambda include_text=False: (
                True, len(draft_text), draft_text if include_text else ""
            )
            restart_calls = []
            mod.restart_gemini_app_process = lambda probe_conv_id="": (
                restart_calls.append(probe_conv_id) or (True, "重启后 dump 1.0s", 2.0)
            )
            mod.record_app_restart_event = lambda *a, **kw: True

            idle_pool = {"conversations": {}}
            restarted, info = mod.maybe_auto_restart_gemini_app_locked(idle_pool)
            self.assertFalse(restarted)
            self.assertEqual(info.get("skipped"), "composer_draft")
            self.assertEqual(info.get("draft_len"), len(draft_text))
            self.assertEqual(len(restart_calls), 0)

            # 注入慢速样本触发故障重启：允许重启但必须先把草稿落盘备份
            for dur in (25.0, 26.0, 24.0, 28.0, 25.0):
                mod.record_helper_metric("conv-status", dur, ok=True, timeout=False, code=0)
            restarted_slow, info_slow = mod.maybe_auto_restart_gemini_app_locked(idle_pool)
            self.assertTrue(restarted_slow)
            self.assertEqual(len(restart_calls), 1)
            backup_path = Path(info_slow.get("draft_backup_path") or "")
            self.assertTrue(backup_path.is_file(), f"缺少草稿备份文件: {info_slow}")
            self.assertEqual(backup_path.read_text(encoding="utf-8"), draft_text)
            self.assertEqual(backup_path.stat().st_mode & 0o777, 0o600)
        finally:
            if old_env is None:
                os.environ.pop("GEMINI_APP_RUN_ENABLE_AUTO_RESTART", None)
            else:
                os.environ["GEMINI_APP_RUN_ENABLE_AUTO_RESTART"] = old_env

    def test_prepare_pool_waits_for_slot_idle_when_helper_reports_not_idle(self):
        """prepare-pool-slot 返回 slot_idle_ready=false 时，cmd_prepare_pool 补轮询直至槽位空闲再返回。"""
        mod = self._load_cli_module(self.state_dir)
        calls = []
        status_seq = iter([
            (0, {"ok": True, "conv_found": True, "in_progress": True, "needs_attention": False}),
            (0, {"ok": True, "conv_found": True, "in_progress": False, "needs_attention": False}),
        ])

        def fake_run_helper(args, timeout_sec=None):
            calls.append(list(args))
            if args[0] == "prepare-pool-slot":
                return 0, {
                    "ok": True,
                    "code": 0,
                    "conv_id": "sidebar.conversation.c_waitidle01",
                    "mount_dir": str(self.parent_a),
                    "slot_idle_ready": False,
                }
            if args[0] == "conv-status":
                return next(status_seq)
            return 0, {"ok": True}

        mod.run_helper_json = fake_run_helper
        orig_sleep = mod.time.sleep
        mod.time.sleep = lambda _s: None
        try:
            ns = mod.argparse.Namespace(dir=str(self.parent_a), count=1)
            rc = mod.cmd_prepare_pool(ns)
            self.assertEqual(rc, 0)
            conv_status_calls = [c for c in calls if c[0] == "conv-status"]
            self.assertEqual(len(conv_status_calls), 2, f"应轮询到空闲为止: {calls}")
            pool = mod.load_pool()
            self.assertIn("sidebar.conversation.c_waitidle01", pool["conversations"])
        finally:
            mod.time.sleep = orig_sleep

    def test_native_helper_folder_menu_error_distinguishes_menu_empty_from_unconnected(self):
        """原生 helper 明确区分「已授权但菜单为空(未就绪)」「已授权但菜单不匹配」与「目录未授权」。"""
        self.assertTrue(HELPER_BIN.exists(), f"未编译 {HELPER_BIN}")
        r_empty = subprocess.run(
            [str(HELPER_BIN), "self-test-folder-menu-error", "--dir", str(self.child_a), "--authorized", str(self.parent_a), "--menu", ""],
            capture_output=True, text=True,
        )
        d_empty = json.loads(r_empty.stdout.strip())
        self.assertEqual(r_empty.returncode, 13)
        self.assertEqual(d_empty["folder_mode"], "menu_empty")
        self.assertIn("菜单为空", d_empty["error"])
        self.assertIn("唤醒", d_empty["error"])

        r_mis = subprocess.run(
            [str(HELPER_BIN), "self-test-folder-menu-error", "--dir", str(self.child_a), "--authorized", str(self.parent_a), "--menu", str(self.unconnected)],
            capture_output=True, text=True,
        )
        d_mis = json.loads(r_mis.stdout.strip())
        self.assertEqual(d_mis["folder_mode"], "menu_mismatch")
        self.assertIn("未出现匹配项", d_mis["error"])

        r_unconn = subprocess.run(
            [str(HELPER_BIN), "self-test-folder-menu-error", "--dir", str(self.unconnected), "--authorized", str(self.parent_a), "--menu", str(self.parent_a)],
            capture_output=True, text=True,
        )
        d_unconn = json.loads(r_unconn.stdout.strip())
        self.assertEqual(d_unconn["folder_mode"], "unconnected")
        self.assertIn("不在任何已连接父目录内", d_unconn["error"])

    def test_restart_resumes_busy_conversations(self):
        """重启后对池里状态为 busy 的会话逐个触发已有的续跑逻辑。"""
        mod = self._load_cli_module(self.state_dir)
        old_env = os.environ.get("GEMINI_APP_RUN_ENABLE_AUTO_RESTART")
        os.environ["GEMINI_APP_RUN_ENABLE_AUTO_RESTART"] = "1"
        try:
            for dur in (25.0, 26.0, 24.0, 28.0, 25.0):
                mod.record_helper_metric("conv-status", dur, ok=True, timeout=False, code=0)
            (self.state_dir / "tasks" / "task-1.json").write_text(
                json.dumps({"project_dir": str(self.child_a)}), encoding="utf-8"
            )
            (self.state_dir / "tasks" / "task-2.json").write_text(
                json.dumps({"project_dir": str(self.child_a)}), encoding="utf-8"
            )
            pool = {
                "conversations": {
                    "conv-b1": {"mount_dir": str(self.parent_a), "status": "busy", "busy_pid": os.getpid(), "task_id": "task-1"},
                    "conv-b2": {"mount_dir": str(self.parent_a), "status": "busy", "busy_pid": os.getpid(), "task_id": "task-2"},
                    "conv-idle": {"mount_dir": str(self.parent_a), "status": "idle", "busy_pid": 0, "task_id": ""},
                }
            }
            mod.restart_gemini_app_process = lambda probe_conv_id="": (True, "重启后 conv-status 3.1s", 4.0)
            resumed_calls = []
            mod.continue_conv_locked = lambda cid, mdir, prompt: (
                resumed_calls.append((cid, mdir, prompt)) or (0, {"ok": True, "continued": True})
            )
            mod.record_app_restart_event = lambda *a, **kw: True

            restarted, info = mod.maybe_auto_restart_gemini_app_locked(pool)
            self.assertTrue(restarted)
            self.assertEqual(info["resumed_count"], 2)
            self.assertEqual(info["total_busy"], 2)
            self.assertEqual(sorted(c[0] for c in resumed_calls), ["conv-b1", "conv-b2"])
        finally:
            if old_env is None:
                os.environ.pop("GEMINI_APP_RUN_ENABLE_AUTO_RESTART", None)
            else:
                os.environ["GEMINI_APP_RUN_ENABLE_AUTO_RESTART"] = old_env

    def test_restart_records_local_event_with_reason_and_timings(self):
        """每次重启记录本地恢复事件，包含原因与前后耗时。"""
        mod = self._load_cli_module(self.state_dir)
        alerts_log = self.state_dir / "alerts.jsonl"
        old_restart_env = os.environ.get("GEMINI_APP_RUN_ENABLE_AUTO_RESTART")
        os.environ["GEMINI_APP_RUN_ENABLE_AUTO_RESTART"] = "1"
        try:
            for dur in (25.0, 25.0, 25.0, 25.0, 25.0):
                mod.record_helper_metric("conv-status", dur, ok=True, timeout=False, code=0)
            mod.restart_gemini_app_process = lambda probe_conv_id="": (
                True, "重启后 conv-status 3.1s（总重启耗时 4.5s）", 4.5
            )
            restarted, _info = mod.maybe_auto_restart_gemini_app_locked({"conversations": {}})
            self.assertTrue(restarted)
            self.assertTrue(alerts_log.exists(), "未记录本地重启事件")
            events = [json.loads(line) for line in alerts_log.read_text(encoding="utf-8").splitlines() if line.strip()]
            restart_events = [e for e in events if e.get("kind") == "app_restart"]
            self.assertTrue(restart_events, events)
            text = restart_events[-1].get("text", "")
            self.assertIn("conv-status 中位数 25.0s", text)
            self.assertIn("3.1s", text)
        finally:
            if old_restart_env is None:
                os.environ.pop("GEMINI_APP_RUN_ENABLE_AUTO_RESTART", None)
            else:
                os.environ["GEMINI_APP_RUN_ENABLE_AUTO_RESTART"] = old_restart_env

    def test_numeric_constants_have_basis_comments(self):
        """所有新增数字常量均带「依据:」注释，满足 Numeric limits gate。"""
        src_lines = CLI_BIN.read_text(encoding="utf-8").splitlines()
        new_consts = (
            "HELPER_METRICS_MAX_LINES",
            "HELPER_METRICS_KEEP_LINES",
            "SLOW_CONV_STATUS_WINDOW",
            "SLOW_CONV_STATUS_MEDIAN_SEC",
            "SLOW_DISPATCH_TIMEOUT_STREAK",
            "APP_RESTART_COOLDOWN_SEC",
            "MIN_APP_RESTART_COOLDOWN_SEC",
            "APP_MAX_UPTIME_SEC",
            "MIN_APP_MAX_UPTIME_SEC",
            "APP_QUIT_CMD_TIMEOUT_SEC",
            "APP_QUIT_WAIT_SEC",
            "APP_KILL_WAIT_SEC",
            "APP_LAUNCH_WAIT_SEC",
            "APP_RESTART_POLL_SEC",
            "APP_POST_RESTART_PROBE_TIMEOUT_SEC",
            "MAX_TOTAL_CONTINUE_COUNT",
        )
        for name in new_consts:
            idx = next((i for i, ln in enumerate(src_lines) if ln.startswith(f"{name} =")), None)
            self.assertIsNotNone(idx, f"未找到常量 {name}")
            prev_line = src_lines[idx - 1] if idx > 0 else ""
            cur_line = src_lines[idx]
            self.assertTrue(
                ("依据:" in cur_line) or ("依据:" in prev_line),
                f"常量 {name} 缺少「依据:」注释",
            )

    def test_ax_helper_allow_button_shortcut_suffix(self):
        """ax_helper 允许按钮支持「允许/Allow」带快捷键后缀，且拒绝无关后缀。"""
        helper_bin = HELPER_BIN
        self.assertTrue(helper_bin.is_file(), f"缺少编译后的 {helper_bin}")
        for desc in ("允许，键盘快捷键为 Command Return", "Allow, keyboard shortcut Command Return"):
            p = subprocess.run([str(helper_bin), "self-test-allow-button", "--desc", desc],
                               capture_output=True, text=True, timeout=5)
            self.assertEqual(p.returncode, 0, p.stderr)
            self.assertEqual(json.loads(p.stdout).get("tool_allowed"), "matched", desc)
        for bad in ("Allow always", "不允许", "拒绝"):
            p = subprocess.run([str(helper_bin), "self-test-allow-button", "--desc", bad],
                               capture_output=True, text=True, timeout=5)
            self.assertEqual(p.returncode, 0, p.stderr)
            self.assertIsNone(json.loads(p.stdout).get("tool_allowed"), bad)

    def test_ax_helper_allow_button_tab_stop_id(self):
        """ax_helper 允许按钮支持 id 为 tab_stop_允许 / tab_stop_Allow。"""
        helper_bin = HELPER_BIN
        self.assertTrue(helper_bin.is_file(), f"缺少编译后的 {helper_bin}")
        for btn_id in ("tab_stop_允许", "tab_stop_Allow"):
            p = subprocess.run([str(helper_bin), "self-test-allow-button", "--id", btn_id],
                               capture_output=True, text=True, timeout=5)
            self.assertEqual(p.returncode, 0, p.stderr)
            self.assertEqual(json.loads(p.stdout).get("tool_allowed"), "matched", btn_id)

    def test_ax_helper_rename_context_menu_real_fixture(self):
        """基于真机 AXCell/AXMenu 夹具：同格内同 conv_id 菜单（即使 frame=0）可命中，且拒绝误命中其他会话的隐藏菜单。"""
        helper_bin = HELPER_BIN
        self.assertTrue(helper_bin.is_file(), f"缺少编译后的 {helper_bin}")
        target_cid = "sidebar.conversation.c_54c384f52324b79c"
        # 真机实测结构：AXCell 内与按钮同级的 AXMenu（id=conv_id，关闭态 frame_w=0，含「重命名」项）
        p_match = subprocess.run(
            [
                str(helper_bin), "self-test-rename-fixture",
                "--mode", "menu",
                "--conv-id", target_cid,
                "--menu-id", target_cid,
                "--has-rename", "1",
                "--frame-w", "0",
                "--in-cell", "1",
            ],
            capture_output=True, text=True, timeout=5,
        )
        self.assertEqual(p_match.returncode, 0, p_match.stderr)
        self.assertTrue(json.loads(p_match.stdout).get("renamed"), "同格同 conv_id AXMenu 应命中")

        # 拒绝其他会话的隐藏 AXMenu（frame_w=0 且 menu_id 不匹配）
        p_other = subprocess.run(
            [
                str(helper_bin), "self-test-rename-fixture",
                "--mode", "menu",
                "--conv-id", target_cid,
                "--menu-id", "sidebar.conversation.c_c43af3b40ae0d271",
                "--has-rename", "1",
                "--frame-w", "0",
                "--in-cell", "0",
            ],
            capture_output=True, text=True, timeout=5,
        )
        self.assertEqual(p_other.returncode, 0, p_other.stderr)
        self.assertFalse(json.loads(p_other.stdout).get("renamed"), "不得误命中其他会话的隐藏 AXMenu")

        # 窗口级已展开菜单（frame_w=178 且含重命名）即使无 id 也应命中
        p_open = subprocess.run(
            [
                str(helper_bin), "self-test-rename-fixture",
                "--mode", "menu",
                "--conv-id", target_cid,
                "--menu-id", "",
                "--has-rename", "1",
                "--frame-w", "178",
                "--in-cell", "0",
            ],
            capture_output=True, text=True, timeout=5,
        )
        self.assertEqual(p_open.returncode, 0, p_open.stderr)
        self.assertTrue(json.loads(p_open.stdout).get("renamed"), "已展开的可见 AXMenu 应命中")

    def test_ax_helper_rename_confirm_button_real_fixture(self):
        """基于真机 AXSheet 夹具：命中 id=tab_stop_确认 / desc=确认，拒绝取消按钮及禁用态。"""
        helper_bin = HELPER_BIN
        self.assertTrue(helper_bin.is_file(), f"缺少编译后的 {helper_bin}")
        p_ok = subprocess.run(
            [
                str(helper_bin), "self-test-rename-fixture",
                "--mode", "confirm",
                "--id", "tab_stop_确认",
                "--desc", "确认",
                "--enabled", "1",
            ],
            capture_output=True, text=True, timeout=5,
        )
        self.assertEqual(p_ok.returncode, 0, p_ok.stderr)
        self.assertTrue(json.loads(p_ok.stdout).get("renamed"), "真机确认按钮 tab_stop_确认 应命中")

        p_cancel = subprocess.run(
            [
                str(helper_bin), "self-test-rename-fixture",
                "--mode", "confirm",
                "--id", "tab_stop_取消",
                "--desc", "取消",
                "--enabled", "1",
            ],
            capture_output=True, text=True, timeout=5,
        )
        self.assertEqual(p_cancel.returncode, 0, p_cancel.stderr)
        self.assertFalse(json.loads(p_cancel.stdout).get("renamed"), "取消按钮 tab_stop_取消 不得命中")

        p_disabled = subprocess.run(
            [
                str(helper_bin), "self-test-rename-fixture",
                "--mode", "confirm",
                "--id", "tab_stop_确认",
                "--desc", "确认",
                "--enabled", "0",
            ],
            capture_output=True, text=True, timeout=5,
        )
        self.assertEqual(p_disabled.returncode, 0, p_disabled.stderr)
        self.assertFalse(json.loads(p_disabled.stdout).get("renamed"), "禁用态确认按钮不得命中")

    def test_continue_resets_quota_on_result_progress(self):
        """上次续跑后 result.md 变大应重置无进展续跑额度，累计可超过 2 次最终写 DONE 成功。"""
        env = self._base_env(connected=[self.parent_a], extra={
            "FAKE_SKIP_INITIAL_RESULT": "1",
            "FAKE_CONV_ID": "sidebar.conversation.c_progress_reset",
            "FAKE_CONV_STATUS_SEQ": json.dumps([
                "idle", "idle_with_result_grow", "idle", "idle", "busy_and_done"
            ]),
            "FAKE_CONTINUE_RESULT_DIR": str(self.child_a),
            # 依据: 缩短假 helper 状态巡检间隔以加速单测。
            "GEMINI_APP_RUN_CONTINUE_CHECK_SEC": "0.2",
        })
        p = subprocess.run([str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief),
                            "--timeout", "0.2", "--poll", "0.2"], env=env,
                           capture_output=True, text=True)
        self.assertEqual(p.returncode, 0, (p.stdout, p.stderr))
        cont_calls = [item for item in self._read_logs() if item["cmd"] == "continue-conv"]
        self.assertGreaterEqual(len(cont_calls), 3, f"有进展重置后应允许续跑超过 2 次: {cont_calls}")

    def test_rechecks_conv_status_before_exit_16(self):
        """判退 16 前会最后复核一次会话状态，若会话忙则继续等待直至 DONE。"""
        env = self._base_env(connected=[self.parent_a], extra={
            "FAKE_SKIP_INITIAL_RESULT": "1",
            "FAKE_CONV_ID": "sidebar.conversation.c_recheck_16",
            "FAKE_CONV_STATUS_SEQ": json.dumps([
                "idle", "idle", "idle", "busy_and_done"
            ]),
            "FAKE_CONTINUE_RESULT_DIR": str(self.child_a),
            # 依据: 缩短假 helper 状态巡检间隔以加速单测。
            "GEMINI_APP_RUN_CONTINUE_CHECK_SEC": "0.2",
        })
        p = subprocess.run([str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief),
                            "--timeout", "0.2", "--poll", "0.2"], env=env,
                           capture_output=True, text=True)
        self.assertEqual(p.returncode, 0, (p.stdout, p.stderr))
        self.assertIn("判停前复核会话", p.stderr)
    def test_click_stop_called_on_sigterm_and_timeout(self):
        """项 3（真停）：超时与 SIGTERM 先调 click-stop 停掉对话再释放租约；旧版 helper 不支持 click-stop 时自动回退 stop-conv。"""
        cid = "sidebar.conversation.c_stop001"
        # 1) 超时触发 click-stop
        env = self._base_env(
            connected=[self.parent_a],
            extra={
                "FAKE_CONV_ID": cid,
                "FAKE_SKIP_INITIAL_RESULT": "1",
                "GEMINI_APP_RUN_CONTINUE_CHECK_SEC": "60",
                # 依据: 单元测试用 0.5s 活跃窗口与 1.2s 超时快速验证超时真停路径。
                "GEMINI_APP_ACTIVE_WINDOW_SECS": "0.5",
                "GEMINI_APP_EXTEND_STEP_SECS": "1.0",
            },
        )
        p = subprocess.run(
            [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief), "--timeout", "0.02", "--poll", "0.2"],
            env=env, capture_output=True, text=True,
        )
        self.assertEqual(p.returncode, 124, (p.stdout, p.stderr))
        stop_logs = [r for r in self._read_logs() if r["cmd"] == "click-stop"]
        self.assertEqual(len(stop_logs), 1, self._read_logs())
        self.assertEqual(stop_logs[0]["conv_id"], cid)
        st = json.loads(next((self.state_dir / "tasks").glob("*.json")).read_text(encoding="utf-8"))
        self.assertTrue(st.get("stop_verified"), st)

        # 2) 已开工后收到 SIGTERM 且旧 helper 不支持 click-stop ⇒ 自动回退 stop-conv 并退 130
        self.log_file.unlink()
        env2 = self._base_env(
            connected=[self.parent_a],
            extra={
                "FAKE_CONV_ID": cid,
                "FAKE_SKIP_INITIAL_RESULT": "1",
                "FAKE_CLICK_STOP_UNSUPPORTED": "1",
                "GEMINI_APP_RUN_CONTINUE_CHECK_SEC": "60",
            },
        )
        proc = subprocess.Popen(
            [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief), "--timeout", "1", "--poll", "0.2"],
            env=env2, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
        )
        try:
            deadline = time.time() + 5.0
            while time.time() < deadline:
                if any(r["cmd"] == "dispatch" for r in self._read_logs()):
                    break
                time.sleep(0.05)
            time.sleep(0.2)
            proc.send_signal(signal.SIGTERM)
            out, err = proc.communicate(timeout=10)
        finally:
            if proc.poll() is None:
                proc.kill()
        self.assertEqual(proc.returncode, 130, (proc.returncode, out, err))
        fallback_logs = [r for r in self._read_logs() if r["cmd"] == "stop-conv"]
        self.assertEqual(len(fallback_logs), 1, self._read_logs())

    def test_segmented_timing_recorded_in_state(self):
        """项 4（分段计时）：任务状态 JSON 完整记录 queue_seconds / queue_wait_seconds / dispatch_seconds / generate_seconds。"""
        env = self._base_env(
            connected=[self.parent_a],
            extra={"FAKE_DISPATCH_DELAY": "0.25"},
        )
        p = subprocess.run(
            [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief), "--timeout", "1", "--poll", "0.2"],
            env=env, capture_output=True, text=True,
        )
        self.assertEqual(p.returncode, 0, (p.stdout, p.stderr))
        st = json.loads(next((self.state_dir / "tasks").glob("*.json")).read_text(encoding="utf-8"))
        for key in ("queue_seconds", "queue_wait_seconds", "dispatch_seconds", "generate_seconds"):
            self.assertIn(key, st, st)
            self.assertIsInstance(st[key], (int, float), (key, st[key]))
            self.assertGreaterEqual(st[key], 0.0, (key, st[key]))
        self.assertGreaterEqual(st["dispatch_seconds"], 0.2, st)

    def test_quality_gate_auto_followup_passes_on_retry(self):
        """项 5a（交回自检追问补全通过）：首交缺五段及验收文件时自动去 DONE 并在同会话追问，补齐后通过。"""
        brief_q = self.root / "brief_q.md"
        brief_q.write_text("# 测试任务\n\n## 怎么算过\n- 生成 `report.txt`\n- 跑 pytest 全部通过\n", encoding="utf-8")
        good_result = (
            "状态: ok\n"
            "## 结果\n已完成\n"
            "## 改动\n新增 report.txt\n"
            "## 验证\npytest 10 passed\n"
            "## 没做完\n无\n"
            "## 要我接手\n无\n"
            "DONE\n"
        )
        env = self._base_env(
            connected=[self.parent_a],
            extra={
                "FAKE_CONV_ID": "sidebar.conversation.c_qpass001",
                "FAKE_INITIAL_PARTIAL_RESULT": "随便写一句没有五段\nDONE\n",
                "FAKE_CONTINUE_DONE_ON_CALL": "1",
                "FAKE_CONTINUE_RESULT_DIR": str(self.child_a),
                "FAKE_CONTINUE_CREATE_FILE": "report.txt",
                "FAKE_CONTINUE_WRITE_RESULT_TEXT": good_result,
                "GEMINI_APP_RUN_CONTINUE_CHECK_SEC": "60",
            },
        )
        p = subprocess.run(
            [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(brief_q), "--quality-gate", "--timeout", "1", "--poll", "0.2"],
            env=env, capture_output=True, text=True,
        )
        self.assertEqual(p.returncode, 0, (p.stdout, p.stderr))
        cont_logs = [r for r in self._read_logs() if r["cmd"] == "continue-conv"]
        self.assertEqual(len(cont_logs), 1, self._read_logs())
        self.assertIn("交回自检未过·第 1/2 轮追问", cont_logs[0]["prompt"])
        self.assertIn("report.txt", cont_logs[0]["prompt"])
        st = json.loads(next((self.state_dir / "tasks").glob("*.json")).read_text(encoding="utf-8"))
        self.assertEqual(st.get("quality_followups"), 1, st)
        self.assertFalse(st.get("quality_downgraded", False), st)
        res_text = Path(p.stdout.strip()).read_text(encoding="utf-8")
        self.assertTrue(res_text.startswith("状态: ok"), res_text)

    def test_quality_gate_downgrades_to_partial_after_two_followups(self):
        """项 5b（交回自检 2 轮仍不合格降级 partial）：追问满 2 轮仍缺段时自动改首行为 状态: partial 并交回主线。"""
        bad_result = "依然没写五段\nDONE\n"
        env = self._base_env(
            connected=[self.parent_a],
            extra={
                "FAKE_CONV_ID": "sidebar.conversation.c_qfail001",
                "FAKE_INITIAL_PARTIAL_RESULT": bad_result,
                "FAKE_CONTINUE_DONE_ON_CALL": "1",
                "FAKE_CONTINUE_RESULT_DIR": str(self.child_a),
                "FAKE_CONTINUE_WRITE_RESULT_TEXT": bad_result,
                "GEMINI_APP_RUN_CONTINUE_CHECK_SEC": "60",
            },
        )
        p = subprocess.run(
            [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief), "--quality-gate", "--timeout", "1", "--poll", "0.2"],
            env=env, capture_output=True, text=True,
        )
        self.assertEqual(p.returncode, 0, (p.stdout, p.stderr))
        cont_logs = [r for r in self._read_logs() if r["cmd"] == "continue-conv"]
        self.assertEqual(len(cont_logs), 2, self._read_logs())
        st = json.loads(next((self.state_dir / "tasks").glob("*.json")).read_text(encoding="utf-8"))
        self.assertEqual(st.get("quality_followups"), 2, st)
        self.assertTrue(st.get("quality_downgraded"), st)
        res_text = Path(p.stdout.strip()).read_text(encoding="utf-8")
        self.assertTrue(res_text.startswith("状态: partial"), res_text)
        self.assertIn("[自动自检降级]", res_text)

    def test_model_tier_heavy_marker_and_unreadable_ax(self):
        """项 6（模型档位识别与 AX 不可读明确上报）：首行含 [重]/[方案] 记 requested_model_tier=strongest 并调 read-model，读不到明确标 model_readable=False。"""
        heavy_brief = self.root / "heavy_brief.md"
        heavy_brief.write_text("[重] 复杂架构方案\n正文内容\n", encoding="utf-8")
        env = self._base_env(connected=[self.parent_a])
        p = subprocess.run(
            [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(heavy_brief), "--timeout", "1", "--poll", "0.2"],
            env=env, capture_output=True, text=True,
        )
        self.assertEqual(p.returncode, 0, (p.stdout, p.stderr))
        self.assertIn("模型档位 AX 不可读", p.stderr)
        read_logs = [r for r in self._read_logs() if r["cmd"] == "read-model"]
        self.assertEqual(len(read_logs), 1, self._read_logs())
        st = json.loads(next((self.state_dir / "tasks").glob("*.json")).read_text(encoding="utf-8"))
        self.assertEqual(st.get("requested_model_tier"), "strongest", st)
        self.assertFalse(st.get("model_readable"), st)
        self.assertEqual(st.get("model_tier"), "", st)

    def test_precheck_skips_ghost_conv_not_found_when_gemini_running(self):
        """候选复用会话在 Gemini 运行中但侧边栏已不存在(conv_found=False)时，预检应跳过并排除该幽灵槽位。"""
        mount = os.path.realpath(str(self.parent_a))
        self.state_dir.mkdir(parents=True, exist_ok=True)
        (self.state_dir / "conv_pool.json").write_text(json.dumps({
            "conversations": {
                "sidebar.conversation.c_ghost": {
                    "mount_dir": mount, "status": "idle", "busy_pid": 0, "task_id": "",
                    "turns": 0, "last_used_ts": 100.0, "last_done": True, "last_outcome": "done",
                },
                "sidebar.conversation.c_alive": {
                    "mount_dir": mount, "status": "idle", "busy_pid": 0, "task_id": "",
                    "turns": 1, "last_used_ts": 101.0, "last_done": True, "last_outcome": "done",
                },
            }
        }, ensure_ascii=False), encoding="utf-8")
        env = self._base_env(
            connected=[self.parent_a],
            extra={
                "FAKE_CONV_STATUS_BY_ID": json.dumps({
                    "sidebar.conversation.c_ghost": "not_found",
                    "sidebar.conversation.c_alive": "idle",
                }),
                "FAKE_CONV_ID": "sidebar.conversation.c_alive",
            },
        )
        p = subprocess.run(
            [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief), "--timeout", "1", "--poll", "0.2"],
            env=env, capture_output=True, text=True,
        )
        self.assertEqual(p.returncode, 0, (p.stdout, p.stderr))
        dispatches = [r for r in self._read_logs() if r["cmd"] == "dispatch"]
        self.assertEqual(len(dispatches), 1, dispatches)
        self.assertIn("sidebar.conversation.c_ghost", dispatches[0]["excluded_convs"])
        self.assertEqual(dispatches[0]["preferred_convs"], ["sidebar.conversation.c_alive"])

    def test_codex_setup_and_example_include_long_tool_timeout(self):
        """Codex MCP 配置模板与 setup-agent.sh 应包含 tool_timeout_sec = 3600，避免长任务 60s 超时断开。"""
        repo_root = Path(__file__).resolve().parent
        example_toml = (repo_root / "examples" / "codex-config.toml").read_text(encoding="utf-8")
        setup_sh = (repo_root / "scripts" / "setup-agent.sh").read_text(encoding="utf-8")
        self.assertIn("tool_timeout_sec = 3600", example_toml)
        self.assertIn("tool_timeout_sec = 3600", setup_sh)

    def test_explicit_model_flag_passed_to_dispatch_and_recorded_in_state(self):
        """显式传 --model 时应透传给 helper dispatch 并记录实际生效的 model_tier。"""
        env = self._base_env(connected=[self.parent_a])
        p = subprocess.run(
            [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief), "--model", "Neon", "--timeout", "1", "--poll", "0.2"],
            env=env, capture_output=True, text=True,
        )
        self.assertEqual(p.returncode, 0, (p.stdout, p.stderr))
        dispatches = [r for r in self._read_logs() if r["cmd"] == "dispatch"]
        self.assertEqual(len(dispatches), 1, dispatches)
        self.assertEqual(dispatches[0].get("model"), "Neon")
        st = json.loads(next((self.state_dir / "tasks").glob("*.json")).read_text(encoding="utf-8"))
        self.assertEqual(st.get("requested_model_tier"), "Neon", st)
        self.assertEqual(st.get("model_tier"), "Neon", st)
        self.assertTrue(st.get("model_readable"), st)

    def test_default_model_env_var_and_cli_override_precedence(self):
        """GEMINI_APP_DEFAULT_MODEL 在未传 --model 时生效，显式 --model 优先级高于环境变量。"""
        env = self._base_env(connected=[self.parent_a])
        env["GEMINI_APP_DEFAULT_MODEL"] = "Neon"
        p1 = subprocess.run(
            [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief), "--timeout", "1", "--poll", "0.2"],
            env=env, capture_output=True, text=True,
        )
        self.assertEqual(p1.returncode, 0, (p1.stdout, p1.stderr))
        p2 = subprocess.run(
            [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief), "--model", "Hydrogen", "--timeout", "1", "--poll", "0.2"],
            env=env, capture_output=True, text=True,
        )
        self.assertEqual(p2.returncode, 0, (p2.stdout, p2.stderr))
        dispatches = [r for r in self._read_logs() if r["cmd"] == "dispatch"]
        self.assertEqual([d.get("model") for d in dispatches], ["Neon", "Hydrogen"])

    def test_mcp_server_exposes_and_forwards_optional_model_param(self):
        """mcp_server.py 保持三工具列表不变，并在 dispatch/followup 上暴露可选 model 参数。"""
        mcp_script = Path(__file__).resolve().parent / "mcp_server.py"
        reqs = [
            {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2024-11-05", "capabilities": {}, "clientInfo": {"name": "test", "version": "1.0"}}},
            {"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}},
        ]
        proc = subprocess.run(
            [sys.executable, str(mcp_script)],
            input="\n".join(json.dumps(r) for r in reqs) + "\n",
            text=True, capture_output=True, timeout=15,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        resps = [json.loads(ln) for ln in proc.stdout.strip().splitlines()]
        tools = resps[1]["result"]["tools"]
        self.assertEqual([t["name"] for t in tools], ["dispatch", "followup", "status"])
        for t in tools:
            if t["name"] in ("dispatch", "followup"):
                self.assertIn("model", t["inputSchema"]["properties"])
                self.assertNotIn("model", t["inputSchema"]["required"])

    def test_pool_all_busy_stops_after_max_retries(self):
        """Issue #10: 连续 pool_all_busy 达到最大重试上限后应快速退出 13，避免死循环高频扫侧边栏。"""
        env = self._base_env(
            connected=[self.parent_a],
            extra={
                "FAKE_POOL_BUSY_ALWAYS": "1",
                "GEMINI_APP_MAX_POOL_BUSY_RETRIES": "2",
                "GEMINI_APP_POOL_BUSY_RETRY_WAIT_SECS": "0.1",
            },
        )
        p = subprocess.run(
            [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief), "--timeout", "2", "--poll", "0.2"],
            env=env, capture_output=True, text=True,
        )
        self.assertEqual(p.returncode, 13, (p.stdout, p.stderr))
        dispatches = [r for r in self._read_logs() if r["cmd"] == "dispatch"]
        self.assertEqual(len(dispatches), 3, f"首轮 1 次 + 最多重试 2 次 = 3 次：{dispatches}")
        self.assertIn("已停止重试", p.stderr)

    def test_pool_all_busy_aborts_when_gemini_app_manually_closed(self):
        """Issue #10: 重试期间检测到 Gemini.app 被手动关闭，立即退出 13，不再强行拉起客户端。"""
        pids_file = self.root / "fake_gemini_pids.txt"
        pids_file.write_text("99999\n", encoding="utf-8")
        env = self._base_env(
            connected=[self.parent_a],
            extra={
                "FAKE_POOL_BUSY_ALWAYS": "1",
                "GEMINI_APP_RUN_FAKE_PIDS_FILE": str(pids_file),
                "FAKE_CLEAR_PIDS_ON_DISPATCH": str(pids_file),
                "GEMINI_APP_MAX_POOL_BUSY_RETRIES": "5",
                "GEMINI_APP_POOL_BUSY_RETRY_WAIT_SECS": "0.5",
            },
        )
        p = subprocess.run(
            [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief), "--timeout", "2", "--poll", "0.2"],
            env=env, capture_output=True, text=True,
        )
        self.assertEqual(p.returncode, 13, (p.stdout, p.stderr))
        dispatches = [r for r in self._read_logs() if r["cmd"] == "dispatch"]
        self.assertEqual(len(dispatches), 1, f"手动关闭后不应再发起第 2 次派发：{dispatches}")
        self.assertIn("已被手动关闭", p.stderr)

    def test_invalid_convs_marked_dirty_in_pool_and_excluded(self):
        """Issue #10: ax_helper 返回 invalid_convs 时立即在 conv_pool.json 标脏并快速退出 13。"""
        bad_cid = "sidebar.conversation.c_bad_mount01"
        self._seed_pool_with_conv(bad_cid)
        env = self._base_env(
            connected=[self.parent_a],
            extra={
                "FAKE_CONV_STATUS_BY_ID": json.dumps({bad_cid: "idle"}),
                "FAKE_DISPATCH_INVALID_CONVS": json.dumps([bad_cid]),
            },
        )
        p = subprocess.run(
            [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief), "--timeout", "1", "--poll", "0.2"],
            env=env, capture_output=True, text=True,
        )
        self.assertEqual(p.returncode, 13, (p.stdout, p.stderr))
        dispatches = [r for r in self._read_logs() if r["cmd"] == "dispatch"]
        self.assertEqual(len(dispatches), 1, dispatches)
        pool_after = json.loads((self.state_dir / "conv_pool.json").read_text(encoding="utf-8"))
        entry = pool_after["conversations"][bad_cid]
        self.assertIs(entry.get("last_done"), False, entry)
        self.assertEqual(entry.get("last_outcome"), "mount_mismatch", entry)

    def test_followup_mount_mismatch_marks_slot_dirty_in_pool(self):
        """Issue #10: followup 命中防串话护栏目录不匹配时，顺手把该槽位在池中标脏，避免后续 dispatch 反复扫。"""
        bad_cid = "sidebar.conversation.c_bad_fu01"
        self._seed_pool_with_conv(bad_cid)
        env = self._base_env(
            connected=[self.parent_a],
            extra={
                "FAKE_CONV_STATUS_BY_ID": json.dumps({bad_cid: "idle"}),
                "FAKE_CONTINUE_MOUNT_MISMATCH": "1",
            },
        )
        p = subprocess.run(
            [str(CLI_BIN), "--dir", str(self.child_a), "--conv-id", bad_cid, "--brief", str(self.brief), "--timeout", "1", "--poll", "0.2"],
            env=env, capture_output=True, text=True,
        )
        self.assertEqual(p.returncode, 13, (p.stdout, p.stderr))
        pool_after = json.loads((self.state_dir / "conv_pool.json").read_text(encoding="utf-8"))
        entry = pool_after["conversations"][bad_cid]
        self.assertIs(entry.get("last_done"), False, entry)
        self.assertEqual(entry.get("last_outcome"), "mount_mismatch", entry)

    def test_check_reports_screen_locked_and_display_asleep(self):
        """cmd_check 应在屏幕锁屏或显示器息屏时明确提示对应状态。"""
        import io
        from contextlib import redirect_stdout
        from importlib.machinery import SourceFileLoader
        loader = SourceFileLoader("gemini_app_run_cov_check", str(CLI_BIN))
        spec = importlib.util.spec_from_loader(loader.name, loader)
        mod = importlib.util.module_from_spec(spec)
        loader.exec_module(mod)
        orig = mod.run_helper_json
        try:
            mod.run_helper_json = lambda _args: (0, {
                "ok": True,
                "message": "锁屏提示",
                "gemini_running": True,
                "connected_folders": [],
                "screen_locked": True,
                "display_asleep": False,
            })
            buf = io.StringIO()
            with redirect_stdout(buf):
                rc = mod.cmd_check(None)
            self.assertEqual(rc, 0)
            self.assertIn("已锁屏", buf.getvalue())

            mod.run_helper_json = lambda _args: (0, {
                "ok": True,
                "message": "息屏提示",
                "gemini_running": True,
                "connected_folders": [],
                "screen_locked": False,
                "display_asleep": True,
            })
            buf2 = io.StringIO()
            with redirect_stdout(buf2):
                rc2 = mod.cmd_check(None)
            self.assertEqual(rc2, 0)
            self.assertIn("显示器息屏", buf2.getvalue())

            mod.run_helper_json = lambda _args: (0, {
                "ok": True,
                "message": "免密宽限期提示",
                "gemini_running": True,
                "connected_folders": [],
                "screen_locked": True,
                "display_asleep": False,
                "password_required": False,
                "grace_remaining_sec": 120,
            })
            buf3 = io.StringIO()
            with redirect_stdout(buf3):
                rc3 = mod.cmd_check(None)
            self.assertEqual(rc3, 0)
            self.assertIn("免密屏保/熄屏宽限期", buf3.getvalue())
            self.assertIn("120s", buf3.getvalue())
        finally:
            mod.run_helper_json = orig

    def test_setup_and_uninstall_preserve_toml_subtables_null_mcpservers_and_user_dc(self):
        """setup-agent.sh / uninstall.sh 应兼容 mcpServers=null、清理 Codex 子表防重复键、且卸载时不误删用户自有 desktop-commander。"""
        setup_script = WORK_DIR / "scripts" / "setup-agent.sh"
        uninstall_script = WORK_DIR / "uninstall.sh"
        with tempfile.TemporaryDirectory(prefix="gapp-setup-hardening-") as td:
            fake_home = Path(td)
            agy_cfg = fake_home / ".gemini" / "config" / "mcp_config.json"
            cur_cfg = fake_home / ".cursor" / "mcp.json"
            codex_cfg = fake_home / ".codex" / "config.toml"
            agy_cfg.parent.mkdir(parents=True, exist_ok=True)
            cur_cfg.parent.mkdir(parents=True, exist_ok=True)
            codex_cfg.parent.mkdir(parents=True, exist_ok=True)

            # 1) mcpServers 为 null 时不应抛 AttributeError，并保留其他顶层键
            agy_cfg.write_text(json.dumps({"theme": "dark", "mcpServers": None}), encoding="utf-8")
            cur_cfg.write_text(
                json.dumps(
                    {
                        "mcpServers": {
                            "desktop-commander": {
                                "command": "npx",
                                "args": ["-y", "@wonderwhy-er/desktop-commander"],
                            }
                        }
                    }
                ),
                encoding="utf-8",
            )
            codex_cfg.write_text(
                '[mcp_servers.other]\ncommand = "other-bin"\n\n'
                '[mcp_servers.gemini-app]\ncommand = "/old/python3"\nargs = ["/old/mcp.py"]\n\n'
                '[mcp_servers.gemini-app.env]\nPATH = "/usr/bin"\n\n'
                '[mcp_servers.gemini-app-custom]\ncommand = "keep-me"\n',
                encoding="utf-8",
            )
            env = os.environ.copy()
            fake_bin = fake_home / "fake-bin"
            fake_bin.mkdir(parents=True, exist_ok=True)
            for stub_name in ("launchctl", "claude"):
                stub = fake_bin / stub_name
                stub.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
                stub.chmod(0o755)
            env["HOME"] = str(fake_home)
            env["PATH"] = f"{fake_bin}:{env.get('PATH', '')}"
            env["GEMINIDOCK_DIR"] = str(fake_home / ".local" / "share" / "geminidock")

            p_agy = subprocess.run(["bash", str(setup_script), "--agent", "antigravity"], env=env, capture_output=True, text=True)
            self.assertEqual(p_agy.returncode, 0, (p_agy.stdout, p_agy.stderr))
            d_agy = json.loads(agy_cfg.read_text(encoding="utf-8"))
            self.assertEqual(d_agy["theme"], "dark")
            self.assertIn("gemini-app", d_agy["mcpServers"])

            # 2) Codex 更新应移除旧 [mcp_servers.gemini-app.env] 子表（避免与行内 env 冲突），且不伤同名 prefix 的其他配置
            p_codex = subprocess.run(["bash", str(setup_script), "--agent", "codex", "--no-agents-md"], env=env, capture_output=True, text=True)
            self.assertEqual(p_codex.returncode, 0, (p_codex.stdout, p_codex.stderr))
            toml_after_setup = codex_cfg.read_text(encoding="utf-8")
            self.assertIn("[mcp_servers.gemini-app]", toml_after_setup)
            self.assertNotIn("[mcp_servers.gemini-app.env]", toml_after_setup)
            self.assertIn("[mcp_servers.other]", toml_after_setup)
            self.assertIn("[mcp_servers.gemini-app-custom]", toml_after_setup)
            if sys.version_info >= (3, 11):
                import tomllib
                parsed = tomllib.loads(toml_after_setup)
                self.assertIn("gemini-app", parsed["mcp_servers"])
                self.assertIn("gemini-app-custom", parsed["mcp_servers"])

            # 3) 卸载 --all：应移除 GeminiDock 托管的网关 desktop-commander 与 Codex 子表，同时保留用户自有 desktop-commander
            d_agy["mcpServers"]["desktop-commander"] = {
                "url": "http://127.0.0.1:18765/mcp",
                "headers": {"Authorization": "Bearer test-token"},
            }
            d_agy["mcpServers"]["colab-mcp"] = {"command": "/usr/bin/python3", "args": ["bridge.py"]}
            agy_cfg.write_text(json.dumps(d_agy), encoding="utf-8")
            codex_cfg.write_text(
                toml_after_setup
                + '\n[mcp_servers.colab-mcp]\ncommand = "/usr/bin/python3"\n\n'
                + '[mcp_servers.colab-mcp.env]\nPATH = "/usr/bin"\n',
                encoding="utf-8",
            )

            p_un = subprocess.run(["bash", str(uninstall_script), "--all"], env=env, capture_output=True, text=True)
            self.assertEqual(p_un.returncode, 0, (p_un.stdout, p_un.stderr))

            d_agy_after = json.loads(agy_cfg.read_text(encoding="utf-8"))
            self.assertNotIn("gemini-app", d_agy_after["mcpServers"])
            self.assertNotIn("colab-mcp", d_agy_after["mcpServers"])
            self.assertNotIn("desktop-commander", d_agy_after["mcpServers"])

            d_cur_after = json.loads(cur_cfg.read_text(encoding="utf-8"))
            self.assertIn("desktop-commander", d_cur_after["mcpServers"])
            self.assertEqual(d_cur_after["mcpServers"]["desktop-commander"]["command"], "npx")

            toml_after_un = codex_cfg.read_text(encoding="utf-8")
            self.assertNotIn("[mcp_servers.gemini-app]", toml_after_un)
            self.assertNotIn("[mcp_servers.colab-mcp]", toml_after_un)
            self.assertNotIn("[mcp_servers.colab-mcp.env]", toml_after_un)
            self.assertIn("[mcp_servers.other]", toml_after_un)
            self.assertIn("[mcp_servers.gemini-app-custom]", toml_after_un)
            self.assertTrue(codex_cfg.with_suffix(".toml.bak").is_file())
            self.assertTrue(agy_cfg.with_suffix(".json.bak").is_file())

            # 4) setup-colab.sh --uninstall 同样应清理 [mcp_servers.colab-mcp.env] 子表
            colab_script = WORK_DIR / "setup-colab.sh"
            codex_cfg.write_text(
                '[mcp_servers.other]\ncommand = "other-bin"\n\n'
                '[mcp_servers.colab-mcp]\ncommand = "/usr/bin/python3"\n\n'
                '[mcp_servers.colab-mcp.env]\nPATH = "/usr/bin"\n',
                encoding="utf-8",
            )
            p_cu = subprocess.run(["bash", str(colab_script), "--uninstall"], env=env, capture_output=True, text=True)
            self.assertEqual(p_cu.returncode, 0, (p_cu.stdout, p_cu.stderr))
            toml_after_cu = codex_cfg.read_text(encoding="utf-8")
            self.assertNotIn("[mcp_servers.colab-mcp]", toml_after_cu)
            self.assertNotIn("[mcp_servers.colab-mcp.env]", toml_after_cu)
            self.assertIn("[mcp_servers.other]", toml_after_cu)

            # 5) setup-mcp.sh --uninstall 仅移除 GeminiDock 托管的网关条目，保留用户自有 desktop-commander
            mcp_script = WORK_DIR / "setup-mcp.sh"
            agy_cfg.write_text(
                json.dumps({"mcpServers": {"desktop-commander": {"command": "npx", "args": ["-y", "@wonderwhy-er/desktop-commander"]}}}),
                encoding="utf-8",
            )
            p_mu_keep = subprocess.run(["bash", str(mcp_script), "--uninstall"], env=env, capture_output=True, text=True)
            self.assertEqual(p_mu_keep.returncode, 0, (p_mu_keep.stdout, p_mu_keep.stderr))
            self.assertIn("desktop-commander", json.loads(agy_cfg.read_text(encoding="utf-8"))["mcpServers"])

            agy_cfg.write_text(
                json.dumps({"mcpServers": {"desktop-commander": {"url": "http://127.0.0.1:18765/mcp", "headers": {"Authorization": "Bearer k"}}}}),
                encoding="utf-8",
            )
            p_mu_rm = subprocess.run(["bash", str(mcp_script), "--uninstall"], env=env, capture_output=True, text=True)
            self.assertEqual(p_mu_rm.returncode, 0, (p_mu_rm.stdout, p_mu_rm.stderr))
            self.assertNotIn("desktop-commander", json.loads(agy_cfg.read_text(encoding="utf-8"))["mcpServers"])

    def test_shell_scripts_safety_and_spaces_in_prefix(self):
        """离线校验 install.sh / uninstall.sh / setup-mcp.sh / setup-colab.sh / setup-agent.sh 的安全护栏、含空格路径与 JSON/TOML 边界。"""
        fake_home = self.root / "fake home with space"
        fake_home.mkdir(parents=True, exist_ok=True)
        base_env = dict(os.environ, HOME=str(fake_home))
        base_env.pop("GEMINIDOCK_DIR", None)
        base_env.pop("GEMINI_APP_KIT_DIR", None)

        # 1) install.sh: 拒绝空 prefix、根目录、$HOME、~/.local、/Users/<other>；接受相对含空格路径并转为绝对路径
        for bad_prefix in ("", "/", str(fake_home), str(fake_home / ".local"), str(fake_home / ".local" / "share"), "/Users/some_other_user"):
            p = subprocess.run(["bash", str(WORK_DIR / "install.sh"), "--dry-run", "--prefix", bad_prefix], env=base_env, capture_output=True, text=True, timeout=15)
            self.assertEqual(p.returncode, 2, (bad_prefix, p.stdout, p.stderr))

        p_rel = subprocess.run(
            ["bash", str(WORK_DIR / "install.sh"), "--dry-run", "--prefix", "./rel dir/geminidock"],
            cwd=str(self.root),
            env=base_env,
            capture_output=True,
            text=True,
            timeout=15,
        )
        self.assertEqual(p_rel.returncode, 0, p_rel.stderr + p_rel.stdout)
        self.assertIn(str((self.root / "rel dir" / "geminidock").resolve()), p_rel.stdout)

        # 2) uninstall.sh: 严禁删除 $HOME / ~/.local / /Users/<other> / 带尾斜杠 $HOME/，且非空非 GeminiDock 目录无哨兵文件必须拒删
        for bad_env, extra_args in (
            (dict(base_env, GEMINIDOCK_DIR="/"), ["--dry-run"]),
            (base_env, ["--dry-run", "--prefix", str(fake_home)]),
            (base_env, ["--dry-run", "--prefix", f"{fake_home}/"]),
            (base_env, ["--dry-run", "--prefix", str(fake_home / ".local")]),
            (base_env, ["--dry-run", "--prefix", "/Users/some_other_user"]),
        ):
            p = subprocess.run(["bash", str(WORK_DIR / "uninstall.sh"), *extra_args], env=bad_env, capture_output=True, text=True, timeout=15)
            self.assertEqual(p.returncode, 2, (extra_args, p.stdout, p.stderr))

        # 无哨兵文件的用户目录即使非 dry-run 也绝不可被 uninstall.sh 误删
        user_project = fake_home / "my-precious-project"
        user_project.mkdir(parents=True, exist_ok=True)
        precious_file = user_project / "important.txt"
        precious_file.write_text("do not delete", encoding="utf-8")
        p_sentinel = subprocess.run(
            ["bash", str(WORK_DIR / "uninstall.sh"), "--prefix", str(user_project)],
            env=base_env,
            capture_output=True,
            text=True,
            timeout=15,
        )
        self.assertEqual(p_sentinel.returncode, 2, p_sentinel.stdout + p_sentinel.stderr)
        self.assertTrue(precious_file.is_file(), "uninstall.sh must not delete non-GeminiDock directory")

        # 3) setup-mcp.sh: 拒绝非法端口、命令注入与危险 GEMINI_APP_MCP_DIR 卸载路径
        for bad_port in ("0", "70000", "abc", "18765;id"):
            p = subprocess.run(["bash", str(WORK_DIR / "setup-mcp.sh"), "--dry-run", "--port", bad_port], env=base_env, capture_output=True, text=True, timeout=15)
            self.assertEqual(p.returncode, 2, (bad_port, p.stdout, p.stderr))
        for bad_mcp_dir in ("/", str(fake_home), str(fake_home / ".local")):
            p = subprocess.run(
                ["bash", str(WORK_DIR / "setup-mcp.sh"), "--uninstall", "--dry-run"],
                env=dict(base_env, GEMINI_APP_MCP_DIR=bad_mcp_dir),
                capture_output=True,
                text=True,
                timeout=15,
            )
            self.assertEqual(p.returncode, 2, (bad_mcp_dir, p.stdout, p.stderr))

        # 4) setup-agent.sh & uninstall.sh: 兼容 mcpServers=null、保住 Dotfiles 软链且保留 0600 权限不被降级为 0644
        dotfiles_dir = fake_home / "dotfiles"
        dotfiles_dir.mkdir(parents=True, exist_ok=True)
        real_ag_cfg = dotfiles_dir / "mcp_config.json"
        real_ag_cfg.write_text('{"mcpServers": null}\n', encoding="utf-8")
        os.chmod(real_ag_cfg, 0o600)
        ag_cfg = fake_home / ".gemini" / "config" / "mcp_config.json"
        ag_cfg.parent.mkdir(parents=True, exist_ok=True)
        os.symlink(real_ag_cfg, ag_cfg)

        real_cx_cfg = dotfiles_dir / "config.toml"
        real_cx_cfg.write_text("# dotfiles codex\n", encoding="utf-8")
        os.chmod(real_cx_cfg, 0o600)
        cx_cfg = fake_home / ".codex" / "config.toml"
        cx_cfg.parent.mkdir(parents=True, exist_ok=True)
        os.symlink(real_cx_cfg, cx_cfg)

        space_prefix = fake_home / "custom dir" / "geminidock"
        space_prefix.mkdir(parents=True, exist_ok=True)
        (space_prefix / "mcp_server.py").write_text("#!/usr/bin/env python3\n", encoding="utf-8")
        (space_prefix / "skills" / "gemini-app").mkdir(parents=True, exist_ok=True)
        (space_prefix / "skills" / "gemini-app" / "SKILL.md").write_text("# skill\n", encoding="utf-8")

        p_ag = subprocess.run(
            ["bash", str(WORK_DIR / "scripts" / "setup-agent.sh"), "--agent", "antigravity", "--prefix", str(space_prefix)],
            env=base_env,
            capture_output=True,
            text=True,
            timeout=15,
        )
        self.assertEqual(p_ag.returncode, 0, p_ag.stderr + p_ag.stdout)
        self.assertTrue(ag_cfg.is_symlink(), "setup-agent.sh must preserve dotfiles symlink for mcp_config.json")
        self.assertEqual(stat.S_IMODE(real_ag_cfg.stat().st_mode), 0o600, "mcp_config.json 0600 mode must not be downgraded")
        ag_data = json.loads(real_ag_cfg.read_text(encoding="utf-8"))
        self.assertEqual(ag_data["mcpServers"]["gemini-app"]["args"], [str(space_prefix / "mcp_server.py")])

        # Codex TOML 幂等写两次，校验保留软链、0600 权限、转义路径且不重复生成节
        for _ in range(2):
            p_cx = subprocess.run(
                ["bash", str(WORK_DIR / "scripts" / "setup-agent.sh"), "--agent", "codex", "--no-agents-md", "--prefix", str(space_prefix)],
                env=base_env,
                capture_output=True,
                text=True,
                timeout=15,
            )
            self.assertEqual(p_cx.returncode, 0, p_cx.stderr + p_cx.stdout)
        self.assertTrue(cx_cfg.is_symlink(), "setup-agent.sh must preserve dotfiles symlink for config.toml")
        self.assertEqual(stat.S_IMODE(real_cx_cfg.stat().st_mode), 0o600, "config.toml 0600 mode must not be downgraded")
        toml_text = real_cx_cfg.read_text(encoding="utf-8")
        self.assertEqual(toml_text.count("[mcp_servers.gemini-app]"), 1, toml_text)
        self.assertIn(json.dumps(str(space_prefix / "mcp_server.py")), toml_text)

        # 隔离 launchctl / claude 防止非 dry-run 卸载测试影响宿主机真实 LaunchAgent 或 Claude 配置
        stub_bin = self.root / "stub_bin"
        stub_bin.mkdir(parents=True, exist_ok=True)
        for tool in ("launchctl", "claude"):
            tb = stub_bin / tool
            tb.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            tb.chmod(0o755)
        base_env["PATH"] = f"{stub_bin}:{base_env.get('PATH', '')}"

        # 含哨兵文件的目录允许正常卸载 --all，且同样保住 dotfiles 软链与 0600 权限
        p_un = subprocess.run(
            ["bash", str(WORK_DIR / "uninstall.sh"), "--all", "--prefix", str(space_prefix)],
            env=base_env,
            capture_output=True,
            text=True,
            timeout=15,
        )
        self.assertEqual(p_un.returncode, 0, p_un.stderr + p_un.stdout)
        self.assertFalse(space_prefix.exists())
        self.assertTrue(ag_cfg.is_symlink())
        self.assertTrue(cx_cfg.is_symlink())
        self.assertEqual(stat.S_IMODE(real_ag_cfg.stat().st_mode), 0o600)
        self.assertEqual(stat.S_IMODE(real_cx_cfg.stat().st_mode), 0o600)
        self.assertNotIn("gemini-app", json.loads(real_ag_cfg.read_text(encoding="utf-8")).get("mcpServers", {}))
        self.assertNotIn("[mcp_servers.gemini-app]", real_cx_cfg.read_text(encoding="utf-8"))

        # 5) setup-colab.sh: 拒绝根目录与 ~/.local prefix
        for bad_cb in ("/", str(fake_home / ".local")):
            p_cb = subprocess.run(["bash", str(WORK_DIR / "setup-colab.sh"), "--dry-run", "--prefix", bad_cb], env=base_env, capture_output=True, text=True, timeout=15)
            self.assertEqual(p_cb.returncode, 2, p_cb.stdout + p_cb.stderr)

    def test_setup_agent_handles_empty_and_invalid_mcp_json(self):
        """setup-agent.sh 遇到空的 Antigravity/Cursor MCP 配置文件应视为空对象，遇损坏 JSON 应保留备份并明确报错。"""
        setup_script = WORK_DIR / "scripts" / "setup-agent.sh"
        with tempfile.TemporaryDirectory(prefix="gapp-setup-json-") as td:
            fake_home = Path(td)
            agy_cfg = fake_home / ".gemini" / "config" / "mcp_config.json"
            cur_cfg = fake_home / ".cursor" / "mcp.json"
            agy_cfg.parent.mkdir(parents=True, exist_ok=True)
            cur_cfg.parent.mkdir(parents=True, exist_ok=True)
            agy_cfg.write_text("", encoding="utf-8")
            cur_cfg.write_text("   \n", encoding="utf-8")
            env = os.environ.copy()
            env["HOME"] = str(fake_home)

            p_agy = subprocess.run(
                ["bash", str(setup_script), "--agent", "antigravity"],
                env=env, capture_output=True, text=True,
            )
            self.assertEqual(p_agy.returncode, 0, (p_agy.stdout, p_agy.stderr))
            d_agy = json.loads(agy_cfg.read_text(encoding="utf-8"))
            self.assertIn("gemini-app", d_agy.get("mcpServers", {}))

            p_cur = subprocess.run(
                ["bash", str(setup_script), "--agent", "cursor"],
                env=env, capture_output=True, text=True,
            )
            self.assertEqual(p_cur.returncode, 0, (p_cur.stdout, p_cur.stderr))
            d_cur = json.loads(cur_cfg.read_text(encoding="utf-8"))
            self.assertIn("gemini-app", d_cur.get("mcpServers", {}))

            # 损坏的非空 JSON 应失败并保留 .json.bak
            agy_cfg.write_text("{broken json", encoding="utf-8")
            p_bad = subprocess.run(
                ["bash", str(setup_script), "--agent", "antigravity"],
                env=env, capture_output=True, text=True,
            )
            self.assertNotEqual(p_bad.returncode, 0, (p_bad.stdout, p_bad.stderr))
            self.assertIn("原文件已备份", p_bad.stderr + p_bad.stdout)
            self.assertTrue(agy_cfg.with_suffix(".json.bak").is_file())

    def test_native_helper_new_conversation_ignores_unselected_old_rows(self):
        """新建对话后认领 conv_id：刚滚进可视区的旧聊天（如置顶）不能被当成新对话，只认选中且之前没有的那一行。"""
        self.assertTrue(HELPER_BIN.exists(), f"未编译 {HELPER_BIN}")

        def pick(rows, before=()):
            cmd = [str(HELPER_BIN), "self-test-new-conversation", "--rows-json",
                   json.dumps([{"id": i, "selected": s} for i, s in rows])]
            for b in before:
                cmd += ["--before", b]
            p = subprocess.run(cmd, capture_output=True, text=True)
            return p.returncode, json.loads(p.stdout.strip()).get("conv_id")

        # 1) 置顶旧聊天排在前面、之前没列出来：仍要认到后面选中的新对话
        self.assertEqual(pick([("pinned_old", False), ("known", False), ("new", True)], ["known"]), (0, "new"))
        # 2) 新行还没画出来：宁可返回空，也不认错
        self.assertEqual(pick([("pinned_old", False), ("known", False)], ["known"]), (13, None))
        # 3) 选中的仍是派发前就有的对话：不算新对话
        self.assertEqual(pick([("known", True)], ["known"]), (13, None))
        # 4) 派发前侧边栏一行都没读到：仍只认选中的
        self.assertEqual(pick([("old", False), ("new", True)]), (0, "new"))

        # 两处建槽入口都必须走同一套判断
        src = HELPER_SRC.read_text(encoding="utf-8")
        self.assertEqual(len(re.findall(r"= findNewConversationId\(axApp, beforeIds: beforeIds", src)), 2)

        # prepare-pool-slot 要等到新对话空闲后才能还原滚动位置，否则那一行又滚出可视区，会空等到超时
        block = src[src.index('if cmd == "prepare-pool-slot" {'):src.index('if cmd == "dismiss-backup-prompt" {')]
        self.assertLess(block.index("slotIdleReady = waitUntil("), block.index("restoreSidebarScrollPosition("))

    def test_native_helper_sidebar_scroll_targets_cover_bottom_and_top(self):
        """侧边栏逐屏查找必须覆盖最底部，并从起点以上的位置补扫，相邻两屏不留空隙。"""
        self.assertTrue(HELPER_BIN.exists(), f"未编译 {HELPER_BIN}")
        for start in (0.0, 0.03, 0.5, 1.0):
            with self.subTest(start):
                p = subprocess.run([str(HELPER_BIN), "self-test-scroll-targets", str(start)], capture_output=True, text=True)
                got = sorted([start] + [float(x) for x in p.stdout.split()])
                self.assertEqual((got[0], got[-1]), (0.0, 1.0), got)
                self.assertLessEqual(max(b - a for a, b in zip(got, got[1:])), 0.09, got)

    def test_install_sh_inplace_dry_run_skips_self_copy(self):
        """在安装目录原地运行 install.sh 时应识别同目录并跳过覆盖/删除子目录。"""
        install_sh = WORK_DIR / "install.sh"
        p = subprocess.run(
            ["bash", str(install_sh), "--prefix", str(WORK_DIR), "--dry-run"],
            capture_output=True,
            text=True,
        )
        self.assertEqual(p.returncode, 0, (p.stdout, p.stderr))
        self.assertIn("原地运行", p.stdout)

    def test_native_helper_model_selection_exact_match_and_english_labels(self):
        """切模型：可解析英文「Choose model」；优先完全一致，不把 "Neon High" 当成 "Neon"；找不到时切回原模型；读不到或切不动时及时停止。"""
        self.assertTrue(HELPER_BIN.exists(), f"未编译 {HELPER_BIN}")

        def select(labels, target, *extra):
            p = subprocess.run(
                [str(HELPER_BIN), "self-test-select-model", "--labels-json", json.dumps(labels), "--target", target, *extra],
                capture_output=True, text=True,
            )
            d = json.loads(p.stdout.strip())
            return p.returncode, d["model_tier"], int(d["step_timings_ms"]["steps"])

        many = [f"Model {c}" for c in "ABCDEFGHIJKL"]
        cases = [
            # (说明, 按钮文案, 目标, 额外参数, 期望(退出码, 最终模型, 切换步数))
            ("当前是 Neon High，要 Neon", ["Neon High, Choose model", "Helium, Choose model", "Neon, Choose model"], "Neon", (), (0, "Neon", 2)),
            ("途中先遇到 Neon High", ["Helium", "Neon High", "Neon"], "Neon", (), (0, "Neon", 2)),
            ("已经是目标模型", ["Neon, Choose model", "Helium, Choose model"], "neon", (), (0, "Neon", 0)),
            ("中文文案", ["Neon，选择模型", "Helium，选择模型"], "Helium", (), (0, "Helium", 1)),
            ("旧英文文案", ["Neon, Select model", "Helium, Select model"], "Helium", (), (0, "Helium", 1)),
            ("只有包含匹配，转一圈后停在它", ["Helium", "Neon High", "Hydrogen"], "Neon", (), (0, "Neon High", 4)),
            ("当前模型就是唯一的包含匹配", ["Neon High", "Helium"], "Neon", (), (0, "Neon High", 2)),
            ("档位超过 8 个", many, "Model L", (), (0, "Model L", 11)),
            ("没有这个模型，停回原模型", ["Neon High", "Helium", "Neon"], "Argon", (), (14, "Neon High", 3)),
            ("起点读不到，转完一圈就停", ["", "Neon", "Helium", "Neon"], "Argon", (), (14, "Neon", 3)),
            ("途中读不到，立即停止", ["Neon", "", "Helium"], "Argon", (), (14, "", 1)),
            ("切不动，不空按 16 次", ["Neon", "Helium", "Hydrogen"], "Argon", ("--stuck-after", "1"), (14, "Helium", 3)),
            ("中途卡在 Neon High，不当成 Neon", ["Helium", "Neon High", "Neon"], "Neon", ("--stuck-after", "1"), (14, "Neon High", 3)),
            ("一步都切不动，沿用包含目标名称的当前模型", ["Neon High"], "Neon", ("--stuck-after", "0"), (0, "Neon High", 2)),
        ]
        for name, labels, target, extra, expected in cases:
            with self.subTest(name):
                self.assertEqual(select(labels, target, *extra), expected)

        # 没有「下一个模型」菜单项时，仍沿用包含目标名称的当前模型，不报错
        src = HELPER_SRC.read_text(encoding="utf-8")
        body = src[src.index("guard let nextItem = findNextModelMenuItem(axApp) else {"):][:400]
        self.assertLess(body.index("modelMatches(startModel, target: target)"), body.index("return (false"))

    def test_native_helper_wake_transition_race_and_fail_safe(self):
        """原生 helper 唤醒状态机：入口严格 fail-safe、解盾过渡期瞬态 nil 防抖不误早退、明确真锁屏零延迟中止、持续 nil 超时 fail-safe 中止且保留权威诊断。"""
        self.assertTrue(HELPER_BIN.exists(), f"未编译 {HELPER_BIN}")

        def run_wake(frames, extra_args=None):
            cmd = [str(HELPER_BIN), "self-test-wake-transition", "--frames-json", json.dumps(frames)]
            if extra_args:
                cmd.extend(extra_args)
            p = subprocess.run(cmd, capture_output=True, text=True)
            data = json.loads(p.stdout.strip())
            return p.returncode, data

        t0 = 1_700_000_000.0
        grace_ok_lt = t0 + 3600.0

        # 1) 入口真密码锁屏（keybag=1）-> 立即 fail-safe 拦截，零唤醒动作
        rc, d = run_wake([
            {"screen_locked": True, "display_asleep": True, "lock_ui_showing": True, "keybag_lock_state": 1, "screen_locked_time": t0 - 1.0, "screen_saver_running": False, "has_window": False, "timestamp": t0},
        ])
        self.assertEqual(rc, 11)
        self.assertEqual(d.get("window_unavailable_reason"), "password_locked")
        self.assertIs(d.get("password_required"), True)
        self.assertEqual(d["step_timings_ms"]["spawn_wake_count"], 0)
        self.assertEqual(d["step_timings_ms"]["stop_saver_count"], 0)

        # 2) 入口瞬态 nil（lock_ui_showing=None / screen_locked_time=None）-> 入口仍严格 fail-safe 零唤醒
        for bad_entry in (
            {"screen_locked": True, "display_asleep": True, "lock_ui_showing": None, "keybag_lock_state": 0, "screen_locked_time": grace_ok_lt, "screen_saver_running": False, "has_window": False, "timestamp": t0},
            {"screen_locked": True, "display_asleep": True, "lock_ui_showing": False, "keybag_lock_state": 0, "screen_locked_time": None, "screen_saver_running": False, "has_window": False, "timestamp": t0},
            {"screen_locked": True, "display_asleep": True, "lock_ui_showing": False, "keybag_lock_state": None, "screen_locked_time": grace_ok_lt, "screen_saver_running": False, "has_window": False, "timestamp": t0},
        ):
            rc, d = run_wake([bad_entry])
            self.assertEqual(rc, 11, d)
            self.assertEqual(d.get("window_unavailable_reason"), "password_locked", d)
            self.assertIs(d.get("password_required"), True, d)
            self.assertEqual(d["step_timings_ms"]["spawn_wake_count"], 0, d)
            self.assertEqual(d["step_timings_ms"]["stop_saver_count"], 0, d)

        # 3) 免密息屏宽限期唤醒过渡期：CGSSessionScreenLockedTime 先变 nil 持续 2 帧，随后 CGSSessionScreenIsLocked 变 false 且拿到主窗口 -> 不误早退且瞬态帧不调 stop_saver
        rc, d = run_wake([
            {"screen_locked": True, "display_asleep": True, "lock_ui_showing": False, "keybag_lock_state": 0, "screen_locked_time": grace_ok_lt, "screen_saver_running": False, "has_window": False, "timestamp": t0},
            {"screen_locked": True, "display_asleep": True, "lock_ui_showing": False, "keybag_lock_state": 0, "screen_locked_time": None, "screen_saver_running": False, "has_window": False, "timestamp": t0 + 0.15},
            {"screen_locked": True, "display_asleep": False, "lock_ui_showing": False, "keybag_lock_state": 0, "screen_locked_time": None, "screen_saver_running": False, "has_window": False, "timestamp": t0 + 0.70},
            {"screen_locked": False, "display_asleep": False, "lock_ui_showing": False, "keybag_lock_state": 0, "screen_locked_time": None, "screen_saver_running": False, "has_window": False, "timestamp": t0 + 0.85},
            {"screen_locked": False, "display_asleep": False, "lock_ui_showing": False, "keybag_lock_state": 0, "screen_locked_time": None, "screen_saver_running": False, "has_window": True, "timestamp": t0 + 1.00},
        ])
        self.assertEqual(rc, 0, d)
        self.assertIs(d.get("ok"), True)
        self.assertEqual(d["step_timings_ms"]["spawn_wake_count"], 1)
        self.assertEqual(d["step_timings_ms"]["stop_saver_count"], 0)

        # 4) 免密屏保唤醒过渡期：isScreenLockUIShowing 单帧返回 nil 后解盾 -> 成功拿窗
        rc, d = run_wake([
            {"screen_locked": True, "display_asleep": False, "lock_ui_showing": False, "keybag_lock_state": 0, "screen_locked_time": grace_ok_lt, "screen_saver_running": True, "has_window": False, "timestamp": t0},
            {"screen_locked": True, "display_asleep": False, "lock_ui_showing": None, "keybag_lock_state": 0, "screen_locked_time": grace_ok_lt, "screen_saver_running": True, "has_window": False, "timestamp": t0 + 0.15},
            {"screen_locked": False, "display_asleep": False, "lock_ui_showing": False, "keybag_lock_state": 0, "screen_locked_time": None, "screen_saver_running": False, "has_window": True, "timestamp": t0 + 0.30},
        ])
        self.assertEqual(rc, 0, d)
        self.assertEqual(d["step_timings_ms"]["spawn_wake_count"], 1)
        self.assertEqual(d["step_timings_ms"]["stop_saver_count"], 1)

        # 5) 唤醒中途出现明确真密码锁屏（lock_ui_showing=True 或 keybag=1）-> 零防抖当帧立即中止，且不消费后续已解盾帧
        rc, d = run_wake([
            {"screen_locked": True, "display_asleep": True, "lock_ui_showing": False, "keybag_lock_state": 0, "screen_locked_time": grace_ok_lt, "screen_saver_running": False, "has_window": False, "timestamp": t0},
            {"screen_locked": True, "display_asleep": False, "lock_ui_showing": True, "keybag_lock_state": 1, "screen_locked_time": grace_ok_lt, "screen_saver_running": False, "has_window": False, "timestamp": t0 + 0.15},
            {"screen_locked": False, "display_asleep": False, "lock_ui_showing": False, "keybag_lock_state": 0, "screen_locked_time": None, "screen_saver_running": False, "has_window": True, "timestamp": t0 + 0.30},
        ])
        self.assertEqual(rc, 11, d)
        self.assertEqual(d.get("window_unavailable_reason"), "wake_aborted_password_locked", d)
        self.assertIs(d.get("password_required"), True)
        self.assertEqual(d.get("keybag_lock_state"), 1)
        self.assertIn("安全唤醒中途检测到真密码锁屏", d.get("error", ""))
        self.assertEqual(d["step_timings_ms"]["poll_steps"], 0)

        # 6) 唤醒中途持续瞬态 nil 超过防抖上限（>=1.2s）-> 严格 fail-safe 中止，保留失败快照诊断
        rc, d = run_wake([
            {"screen_locked": True, "display_asleep": True, "lock_ui_showing": False, "keybag_lock_state": 0, "screen_locked_time": grace_ok_lt, "screen_saver_running": False, "has_window": False, "timestamp": t0},
            {"screen_locked": True, "display_asleep": True, "lock_ui_showing": False, "keybag_lock_state": 0, "screen_locked_time": None, "screen_saver_running": False, "has_window": False, "timestamp": t0 + 0.15},
            {"screen_locked": True, "display_asleep": True, "lock_ui_showing": False, "keybag_lock_state": 0, "screen_locked_time": None, "screen_saver_running": False, "has_window": False, "timestamp": t0 + 1.40},
        ])
        self.assertEqual(rc, 11, d)
        self.assertEqual(d.get("window_unavailable_reason"), "wake_aborted_indeterminate", d)
        self.assertIs(d.get("screen_locked"), True)
        self.assertIs(d.get("password_required"), True)
        self.assertIn("fail-safe 中止唤醒", d.get("error", ""))

        # 7) 唤醒超时仍显示器休眠 -> 明确归因 wake_timeout_display_asleep
        rc, d = run_wake([
            {"screen_locked": False, "display_asleep": True, "lock_ui_showing": False, "keybag_lock_state": 0, "screen_locked_time": None, "screen_saver_running": False, "has_window": False, "timestamp": t0},
            {"screen_locked": False, "display_asleep": True, "lock_ui_showing": False, "keybag_lock_state": 0, "screen_locked_time": None, "screen_saver_running": False, "has_window": False, "timestamp": t0 + 6.5},
        ])
        self.assertEqual(rc, 11, d)
        self.assertEqual(d.get("window_unavailable_reason"), "wake_timeout_display_asleep", d)
        self.assertIs(d.get("display_asleep"), True)
        self.assertIn("休眠/息屏状态", d.get("error", ""))

        # 8) 唤醒后屏幕已解盾亮起但仍无主窗口 -> 明确归因 wake_timeout_no_window
        rc, d = run_wake([
            {"screen_locked": True, "display_asleep": True, "lock_ui_showing": False, "keybag_lock_state": 0, "screen_locked_time": grace_ok_lt, "screen_saver_running": False, "has_window": False, "timestamp": t0},
            {"screen_locked": False, "display_asleep": False, "lock_ui_showing": False, "keybag_lock_state": 0, "screen_locked_time": None, "screen_saver_running": False, "has_window": False, "timestamp": t0 + 6.5},
        ])
        self.assertEqual(rc, 11, d)
        self.assertEqual(d.get("window_unavailable_reason"), "wake_timeout_no_window", d)
        self.assertIs(d.get("screen_locked"), False)
        self.assertIs(d.get("display_asleep"), False)
        self.assertIn("WindowServer 尚未暴露 Gemini 主窗口", d.get("error", ""))

        # 9) 唤醒中途宽限期进入 <=5s 临界到期 -> 零防抖立即中止 wake_aborted_password_locked
        rc, d = run_wake([
            {"screen_locked": True, "display_asleep": True, "lock_ui_showing": False, "keybag_lock_state": 0, "screen_locked_time": t0 + 10.0, "screen_saver_running": False, "has_window": False, "timestamp": t0},
            {"screen_locked": True, "display_asleep": True, "lock_ui_showing": False, "keybag_lock_state": 0, "screen_locked_time": t0 + 10.0, "screen_saver_running": False, "has_window": False, "timestamp": t0 + 5.1},
        ])
        self.assertEqual(rc, 11, d)
        self.assertEqual(d.get("window_unavailable_reason"), "wake_aborted_password_locked", d)
        self.assertIs(d.get("password_required"), True)
        self.assertIn("宽限期已到期或为立即锁屏", d.get("error", ""))

        # 10) 免密宽限期唤醒超过 0.6s 仍锁屏触发兜底 stop_saver 一次，且超时仍锁屏归因 wake_timeout_screen_locked
        rc, d = run_wake([
            {"screen_locked": True, "display_asleep": True, "lock_ui_showing": False, "keybag_lock_state": 0, "screen_locked_time": grace_ok_lt, "screen_saver_running": False, "has_window": False, "timestamp": t0},
            {"screen_locked": True, "display_asleep": False, "lock_ui_showing": False, "keybag_lock_state": 0, "screen_locked_time": grace_ok_lt, "screen_saver_running": False, "has_window": False, "timestamp": t0 + 0.7},
            {"screen_locked": True, "display_asleep": False, "lock_ui_showing": False, "keybag_lock_state": 0, "screen_locked_time": grace_ok_lt, "screen_saver_running": False, "has_window": False, "timestamp": t0 + 6.5},
        ])
        self.assertEqual(rc, 11, d)
        self.assertEqual(d.get("window_unavailable_reason"), "wake_timeout_screen_locked", d)
        self.assertIs(d.get("screen_locked"), True)
        self.assertIs(d.get("password_required"), False)
        self.assertEqual(d["step_timings_ms"]["stop_saver_count"], 1)

    def test_dispatch_exit11_preserves_ax_lock_diagnostics_in_state_and_log(self):
        """派发返回 code=11 且携带 ax_helper 锁屏/休眠诊断字段时，gemini-app-run 必须将全部诊断字段保留到 task state JSON 与失败日志中。"""
        diag_payload = {
            "error": "Gemini.app 已运行但未能获取主窗口（macOS 免密唤醒过渡期连续无法确认锁屏宽限状态）",
            "screen_locked": True,
            "display_asleep": False,
            "password_required": True,
            "keybag_lock_state": 0,
            "grace_remaining_sec": 0,
            "screen_saver_running": True,
            "window_unavailable_reason": "wake_aborted_indeterminate",
        }
        env = self._base_env(
            connected=[self.parent_a],
            extra={
                "FAKE_DISPATCH_FAIL_ON_CALLS": "[1]",
                "FAKE_DISPATCH_FAIL_CODE": "11",
                "FAKE_DISPATCH_FAIL_EXTRA_JSON": json.dumps(diag_payload, ensure_ascii=False),
            },
        )
        p = subprocess.run(
            [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief), "--timeout", "1", "--poll", "0.5"],
            env=env,
            capture_output=True,
            text=True,
        )
        self.assertEqual(p.returncode, 11, (p.stdout, p.stderr))
        self.assertIn("screen_locked=True", p.stderr)
        self.assertIn("keybag_lock_state=0", p.stderr)
        self.assertIn("window_unavailable_reason=wake_aborted_indeterminate", p.stderr)

        task_files = list((self.state_dir / "tasks").glob("*.json"))
        self.assertEqual(len(task_files), 1, task_files)
        st = json.loads(task_files[0].read_text(encoding="utf-8"))
        self.assertEqual(st.get("status"), "failed")
        self.assertEqual(st.get("exit_code"), 11)
        self.assertIs(st.get("screen_locked"), True)
        self.assertIs(st.get("display_asleep"), False)
        self.assertIs(st.get("password_required"), True)
        self.assertEqual(st.get("keybag_lock_state"), 0)
        self.assertEqual(st.get("grace_remaining_sec"), 0)
        self.assertIs(st.get("screen_saver_running"), True)
        self.assertEqual(st.get("window_unavailable_reason"), "wake_aborted_indeterminate")

    def test_prepare_pool_exit11_logs_ax_lock_diagnostics(self):
        """prepare-pool 遇到 prepare-pool-slot 返回 code=11 及锁屏/休眠诊断字段时，失败日志须保留对应诊断字段。"""
        prep_fail = {
            "ok": False,
            "code": 11,
            "error": "Gemini.app 已运行但未能获取主窗口（macOS 显示器当前处于休眠/息屏状态）",
            "screen_locked": False,
            "display_asleep": True,
            "password_required": False,
            "keybag_lock_state": 0,
            "screen_saver_running": False,
            "window_unavailable_reason": "wake_timeout_display_asleep",
        }
        env = self._base_env(
            connected=[self.parent_a],
            extra={"FAKE_PREPARE_POOL_FAIL_JSON": json.dumps(prep_fail, ensure_ascii=False)},
        )
        p = subprocess.run(
            [str(CLI_BIN), "prepare-pool", "--dir", str(self.parent_a), "--count", "1"],
            env=env,
            capture_output=True,
            text=True,
        )
        self.assertEqual(p.returncode, 11, (p.stdout, p.stderr))
        self.assertIn("display_asleep=True", p.stderr)
        self.assertIn("window_unavailable_reason=wake_timeout_display_asleep", p.stderr)

    def test_native_helper_wake_display_asleep_stopsaver_retry_and_malformed_input(self):
        """原生 helper 唤醒状态机回归：displayAsleep+has_window 不误返 wake_ok、黑屏→亮屏节流重试 stopSaver、中止释放保活、畸形帧有限步收束不死循环。"""
        self.assertTrue(HELPER_BIN.exists(), f"未编译 {HELPER_BIN}")

        def run_wake(frames, extra_args=None, timeout=5.0):
            cmd = [str(HELPER_BIN), "self-test-wake-transition", "--frames-json", json.dumps(frames)]
            if extra_args:
                cmd.extend(extra_args)
            p = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
            data = json.loads(p.stdout.strip())
            return p.returncode, data

        t0 = 1_700_000_000.0
        grace_ok_lt = t0 + 3600.0

        # 1) displayAsleep=True 且 has_window=True（残留 AX 句柄）绝不误返 wake_ok，超时必须归因 wake_timeout_display_asleep
        rc, d = run_wake([
            {"screen_locked": False, "display_asleep": True, "lock_ui_showing": False, "keybag_lock_state": 0, "screen_locked_time": None, "screen_saver_running": False, "has_window": True, "timestamp": t0},
            {"screen_locked": False, "display_asleep": True, "lock_ui_showing": False, "keybag_lock_state": 0, "screen_locked_time": None, "screen_saver_running": False, "has_window": True, "timestamp": t0 + 0.30},
            {"screen_locked": False, "display_asleep": True, "lock_ui_showing": False, "keybag_lock_state": 0, "screen_locked_time": None, "screen_saver_running": False, "has_window": True, "timestamp": t0 + 6.50},
        ])
        self.assertEqual(rc, 11, d)
        self.assertEqual(d.get("window_unavailable_reason"), "wake_timeout_display_asleep", d)
        self.assertIs(d.get("display_asleep"), True)
        self.assertEqual(d["step_timings_ms"]["spawn_wake_count"], 1)

        # 2) displayAsleep=True + has_window=True -> 仅在 display_asleep 翻转 False 后才返回 wake_ok
        rc, d = run_wake([
            {"screen_locked": False, "display_asleep": True, "lock_ui_showing": False, "keybag_lock_state": 0, "screen_locked_time": None, "screen_saver_running": False, "has_window": True, "timestamp": t0},
            {"screen_locked": False, "display_asleep": True, "lock_ui_showing": False, "keybag_lock_state": 0, "screen_locked_time": None, "screen_saver_running": False, "has_window": True, "timestamp": t0 + 0.30},
            {"screen_locked": False, "display_asleep": False, "lock_ui_showing": False, "keybag_lock_state": 0, "screen_locked_time": None, "screen_saver_running": False, "has_window": True, "timestamp": t0 + 0.60},
        ])
        self.assertEqual(rc, 0, d)
        self.assertIs(d.get("ok"), True)
        self.assertIs(d.get("display_asleep"), False)
        self.assertEqual(d["step_timings_ms"]["poll_steps"], 1)

        # 3) 黑屏态(display_asleep=True + screen_saver_running=True)首帧不消耗 stopSaver，亮屏后按 0.8s 节流重试直到解盾成功
        rc, d = run_wake([
            {"screen_locked": True, "display_asleep": True, "lock_ui_showing": False, "keybag_lock_state": 0, "screen_locked_time": grace_ok_lt, "screen_saver_running": True, "has_window": False, "timestamp": t0},
            {"screen_locked": True, "display_asleep": True, "lock_ui_showing": False, "keybag_lock_state": 0, "screen_locked_time": grace_ok_lt, "screen_saver_running": True, "has_window": False, "timestamp": t0 + 0.15},
            {"screen_locked": True, "display_asleep": False, "lock_ui_showing": False, "keybag_lock_state": 0, "screen_locked_time": grace_ok_lt, "screen_saver_running": True, "has_window": False, "timestamp": t0 + 0.30},
            {"screen_locked": True, "display_asleep": False, "lock_ui_showing": False, "keybag_lock_state": 0, "screen_locked_time": grace_ok_lt, "screen_saver_running": True, "has_window": False, "timestamp": t0 + 0.50},
            {"screen_locked": True, "display_asleep": False, "lock_ui_showing": False, "keybag_lock_state": 0, "screen_locked_time": grace_ok_lt, "screen_saver_running": True, "has_window": False, "timestamp": t0 + 1.15},
            {"screen_locked": False, "display_asleep": False, "lock_ui_showing": False, "keybag_lock_state": 0, "screen_locked_time": None, "screen_saver_running": False, "has_window": True, "timestamp": t0 + 1.30},
        ])
        self.assertEqual(rc, 0, d)
        self.assertEqual(d["step_timings_ms"]["spawn_wake_count"], 1)
        self.assertEqual(d["step_timings_ms"]["stop_saver_count"], 2)

        # 4) 持续屏保护盾态下 stopSaver 受上限 3 次约束；indeterminate 防抖帧绝不调用 stopSaver 且中止时回调释放保活
        rc, d = run_wake([
            {"screen_locked": True, "display_asleep": False, "lock_ui_showing": False, "keybag_lock_state": 0, "screen_locked_time": grace_ok_lt, "screen_saver_running": True, "has_window": False, "timestamp": t0},
            {"screen_locked": True, "display_asleep": False, "lock_ui_showing": False, "keybag_lock_state": 0, "screen_locked_time": grace_ok_lt, "screen_saver_running": True, "has_window": False, "timestamp": t0 + 0.90},
            {"screen_locked": True, "display_asleep": False, "lock_ui_showing": False, "keybag_lock_state": 0, "screen_locked_time": grace_ok_lt, "screen_saver_running": True, "has_window": False, "timestamp": t0 + 1.80},
            {"screen_locked": True, "display_asleep": False, "lock_ui_showing": False, "keybag_lock_state": 0, "screen_locked_time": grace_ok_lt, "screen_saver_running": True, "has_window": False, "timestamp": t0 + 2.70},
            {"screen_locked": True, "display_asleep": False, "lock_ui_showing": False, "keybag_lock_state": 0, "screen_locked_time": grace_ok_lt, "screen_saver_running": True, "has_window": False, "timestamp": t0 + 6.50},
        ])
        self.assertEqual(rc, 11, d)
        self.assertEqual(d.get("window_unavailable_reason"), "wake_timeout_screen_locked", d)
        self.assertEqual(d["step_timings_ms"]["stop_saver_count"], 3)

        rc, d = run_wake([
            {"screen_locked": True, "display_asleep": True, "lock_ui_showing": False, "keybag_lock_state": 0, "screen_locked_time": grace_ok_lt, "screen_saver_running": True, "has_window": False, "timestamp": t0},
            {"screen_locked": True, "display_asleep": False, "lock_ui_showing": None, "keybag_lock_state": 0, "screen_locked_time": grace_ok_lt, "screen_saver_running": True, "has_window": False, "timestamp": t0 + 0.20},
            {"screen_locked": True, "display_asleep": False, "lock_ui_showing": None, "keybag_lock_state": 0, "screen_locked_time": grace_ok_lt, "screen_saver_running": True, "has_window": False, "timestamp": t0 + 1.50},
        ])
        self.assertEqual(rc, 11, d)
        self.assertEqual(d.get("window_unavailable_reason"), "wake_aborted_indeterminate", d)
        self.assertEqual(d["step_timings_ms"]["stop_saver_count"], 0)
        self.assertEqual(d["step_timings_ms"]["abort_release_count"], 1)

        # 5) 畸形输入防死循环：单帧未达超时、重复静止时间戳 + 超大 timeout、倒退时间戳均须在有限步内快速终止
        rc, d = run_wake([
            {"screen_locked": True, "display_asleep": True, "lock_ui_showing": False, "keybag_lock_state": 0, "screen_locked_time": grace_ok_lt, "screen_saver_running": False, "has_window": False, "timestamp": t0},
        ], timeout=3.0)
        self.assertEqual(rc, 11, d)
        self.assertEqual(d.get("window_unavailable_reason"), "wake_timeout_screen_locked", d)
        self.assertLessEqual(d["step_timings_ms"]["poll_steps"], 256)

        rc, d = run_wake([
            {"screen_locked": True, "display_asleep": True, "lock_ui_showing": False, "keybag_lock_state": 0, "screen_locked_time": grace_ok_lt, "screen_saver_running": False, "has_window": False, "timestamp": t0},
            {"screen_locked": True, "display_asleep": True, "lock_ui_showing": False, "keybag_lock_state": 0, "screen_locked_time": grace_ok_lt, "screen_saver_running": False, "has_window": False, "timestamp": t0},
        ], extra_args=["--timeout-sec", "99999"], timeout=3.0)
        self.assertEqual(rc, 11, d)
        self.assertLessEqual(d["step_timings_ms"]["poll_steps"], 256)

        rc, d = run_wake([
            {"screen_locked": True, "display_asleep": True, "lock_ui_showing": False, "keybag_lock_state": 0, "screen_locked_time": grace_ok_lt, "screen_saver_running": False, "has_window": False, "timestamp": t0},
            {"screen_locked": True, "display_asleep": True, "lock_ui_showing": False, "keybag_lock_state": 0, "screen_locked_time": grace_ok_lt, "screen_saver_running": False, "has_window": False, "timestamp": t0 - 10.0},
            {"screen_locked": True, "display_asleep": True, "lock_ui_showing": False, "keybag_lock_state": 0, "screen_locked_time": grace_ok_lt, "screen_saver_running": False, "has_window": False, "timestamp": t0 - 20.0},
        ], extra_args=["--timeout-sec", "99999"], timeout=3.0)
        self.assertEqual(rc, 11, d)
        self.assertLessEqual(d["step_timings_ms"]["poll_steps"], 256)

    def test_followup_dispatch_exit11_preserves_ax_lock_diagnostics_in_state_and_log(self):
        """--conv-id 追问失败返回 code=11 且携带锁屏/休眠诊断字段时，gemini-app-run 须在 state JSON 与日志中保留全部诊断字段。"""
        cid = "sidebar.conversation.c_fu_lock11"
        cont_fail = {
            "ok": False,
            "code": 11,
            "error": "未能读取 Gemini 主窗口或侧边栏，无法续跑（macOS 当前处于真密码锁屏状态）",
            "screen_locked": True,
            "display_asleep": True,
            "password_required": True,
            "keybag_lock_state": 1,
            "grace_remaining_sec": 0,
            "screen_saver_running": False,
            "window_unavailable_reason": "password_locked",
        }
        env = self._base_env(
            connected=[self.parent_a],
            extra={
                "FAKE_CONV_STATUS_SEQ": json.dumps(["idle"]),
                "FAKE_CONTINUE_FAIL_JSON": json.dumps(cont_fail, ensure_ascii=False),
            },
        )
        p = subprocess.run(
            [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief), "--conv-id", cid, "--timeout", "1", "--poll", "0.2"],
            env=env,
            capture_output=True,
            text=True,
        )
        self.assertEqual(p.returncode, 11, (p.stdout, p.stderr))
        self.assertIn("screen_locked=True", p.stderr)
        self.assertIn("display_asleep=True", p.stderr)
        self.assertIn("keybag_lock_state=1", p.stderr)
        self.assertIn("window_unavailable_reason=password_locked", p.stderr)

        task_files = list((self.state_dir / "tasks").glob("*.json"))
        self.assertEqual(len(task_files), 1, task_files)
        st = json.loads(task_files[0].read_text(encoding="utf-8"))
        self.assertEqual(st.get("status"), "failed")
        self.assertEqual(st.get("exit_code"), 11)
        self.assertIs(st.get("screen_locked"), True)
        self.assertIs(st.get("display_asleep"), True)
        self.assertIs(st.get("password_required"), True)
        self.assertEqual(st.get("keybag_lock_state"), 1)
        self.assertEqual(st.get("window_unavailable_reason"), "password_locked")

    def test_composer_ready_and_read_model_timeouts_cover_wake_poll_window(self):
        """inspect_composer_draft 与 probe_model_tier 调用 helper 的超时必须 >= 10s，大于 kWakePollTimeoutSec(6.0s)。"""
        loader = importlib.machinery.SourceFileLoader("gemini_app_run_timeout_check", str(CLI_BIN))
        spec = importlib.util.spec_from_loader(loader.name, loader)
        mod = importlib.util.module_from_spec(spec)
        loader.exec_module(mod)

        recorded: list[tuple[list[str], float | None]] = []

        def fake_run_helper_json(args, timeout_sec=None):
            recorded.append((list(args), timeout_sec))
            if args and args[0] == "composer-ready":
                return 0, {"ok": True, "composer_has_draft": False, "composer_draft_len": 0}
            return 0, {"ok": True, "model_readable": True, "model_tier": "Pro"}

        orig = mod.run_helper_json
        mod.run_helper_json = fake_run_helper_json
        try:
            mod.inspect_composer_draft(include_text=False)
            mod.probe_model_tier()
        finally:
            mod.run_helper_json = orig

        by_cmd = {args[0]: timeout for args, timeout in recorded}
        self.assertIn("composer-ready", by_cmd)
        self.assertIn("read-model", by_cmd)
        self.assertGreaterEqual(by_cmd["composer-ready"], 10.0)
        self.assertGreaterEqual(by_cmd["read-model"], 10.0)

    def test_ax_helper_static_guards_keepalive_early_exit_and_skip_post_wait(self):
        """源码静态护栏：进程级防息屏断言边界、continue/stop/rename 锁屏早退、dispatch reuse 分支 skipPostWait 透传、建窗守卫不覆盖及诊断一致。"""
        src = (WORK_DIR / "ax_helper.swift").read_text(encoding="utf-8")

        # 1) P0-1: 进程级防息屏断言实现与 fail-safe 顺序边界
        self.assertIn("import IOKit.pwr_mgt", src)
        self.assertIn("kIOPMAssertionTypePreventUserIdleDisplaySleep", src)
        self.assertIn("IOPMAssertionCreateWithName", src)
        self.assertIn("IOPMAssertionRelease", src)
        self.assertIn("func acquireDisplaySleepAssertionIfNeeded()", src)
        self.assertIn("func releaseDisplaySleepAssertion()", src)

        for fn_sig in (
            "func getMainWindowWithSafeWakeDetailed(_ axApp: AXUIElement) -> WakeLoopOutcome<AXUIElement> {",
            "func ensureMainWindowDetailed(_ axApp: AXUIElement, app: NSRunningApplication) -> WakeLoopOutcome<AXUIElement> {",
        ):
            start = src.index(fn_sig)
            body = src[start:start + 2600]
            snap_pos = body.index("let entrySnap = readScreenLockSleepSnapshot()")
            fail_safe_pos = body.index("if entrySnap.isPasswordRequiredFailSafe {")
            get_mw_pos = body.index("getMainWindow(axApp)")
            acq_pos = body.index("acquireDisplaySleepAssertionIfNeeded()")
            self.assertLess(snap_pos, fail_safe_pos, fn_sig)
            self.assertLess(fail_safe_pos, get_mw_pos, fn_sig)
            self.assertLess(fail_safe_pos, acq_pos, fn_sig)

        # 2) P1-4: 建窗前二次守卫严禁再用旧 wakeFailure ?? 覆盖 preCreateSnap
        pre_guard_start = src.index("let preCreateSnap = readScreenLockSleepSnapshot()")
        pre_guard_block = src[pre_guard_start:pre_guard_start + 800]
        self.assertNotIn("wakeFailure ??", pre_guard_block)

        # 3) P0-2: continue-conv / stop-conv / rename-conv 遇到 getMainWindowWithSafeWakeDetailed 失败须在 ensureSidebarVisible 之前早退
        for cmd_marker in ('if cmd == "continue-conv" {', 'if cmd == "stop-conv" || cmd == "click-stop" {', 'if cmd == "rename-conv" {'):
            start = src.index(cmd_marker)
            block = src[start:start + 3000]
            wake_pos = block.index("switch getMainWindowWithSafeWakeDetailed(axApp)")
            sidebar_pos = block.index("guard ensureSidebarVisible(axApp)")
            between = block[wake_pos:sidebar_pos]
            self.assertIn("case .failed(let failure):", between, cmd_marker)
            self.assertIn("emitAndExit(JSONResult(", between, cmd_marker)
            self.assertIn("code: 11,", between, cmd_marker)
            self.assertIn("window_unavailable_reason: failure.reason.rawValue", between, cmd_marker)

        # 4) P1-1: dispatch 两个分支均须向 inputAndSendPromptBackground 透传 skipPostWait
        disp_start = src.index('if cmd == "dispatch" {')
        disp_end = src.index("func toolConfirmationName(", disp_start)
        disp_block = src[disp_start:disp_end]
        send_lines = [ln.strip() for ln in disp_block.splitlines() if "inputAndSendPromptBackground(" in ln]
        self.assertEqual(len(send_lines), 2, send_lines)
        for ln in send_lines:
            self.assertIn("skipPostWait: skipPostWait", ln, send_lines)

        # 5) P1-5: dump 使用 ensureMainWindowDetailed；conv-status 附带 screen_locked/display_asleep 诊断
        dump_start = src.index('if cmd == "dump" {')
        dump_block = src[dump_start:dump_start + 900]
        self.assertIn("ensureMainWindowDetailed(axApp, app: app)", dump_block)
        cs_start = src.index('if cmd == "conv-status" {')
        cs_end = src.index('if cmd == "continue-conv" {', cs_start)
        cs_block = src[cs_start:cs_end]
        self.assertIn("screen_locked: failure.snapshot.screenLocked", cs_block)
        self.assertIn("display_asleep: failure.snapshot.displayAsleep", cs_block)

        # 6) 消除不安全裸强转与 CF 数组类型混淆：所有 AX 转换均走 CFGetTypeID 安全封装
        code_only = "\n".join(re.sub(r"//.*", "", ln) for ln in src.splitlines())
        self.assertIn("func asAXUIElement(", code_only)
        self.assertIn("func asAXUIElementArray(", code_only)
        self.assertIn("func asAXValue(", code_only)
        self.assertNotIn("as? [AXUIElement]", code_only, "禁止绕过 CFGetTypeID 的 [AXUIElement] 直接数组转型")

    def test_ax_helper_dispatch_selects_model_before_send_in_both_branches(self):
        """源码静态护栏：dispatch 的复用与新建两个分支都必须先切到 --model 指定的模型，切不到就返回 14，不发送。"""
        src = HELPER_SRC.read_text(encoding="utf-8")
        start = src.index('if cmd == "dispatch" {')
        block = src[start:src.index("func toolConfirmationName(", start)]
        calls = re.findall(r"(selectModelIfNeeded|inputAndSendPromptBackground)\(", block)
        self.assertEqual(calls, ["selectModelIfNeeded", "inputAndSendPromptBackground"] * 2)
        new_menu = block[block.index('dispatchMode = "new_menu"'):]
        before_send = new_menu[:new_menu.index("inputAndSendPromptBackground(")]
        failure = before_send[before_send.index("if !mRes.ok {"):]
        for expected in ("emitAndExit(", "code: 14", "available_models:"):
            self.assertIn(expected, failure)

    def _run_with_model(self, extra_env, *extra_args):
        env = self._base_env(connected=[self.parent_a], extra={"FAKE_SIMULATE_NEW_MENU": "1", **extra_env})
        proc = subprocess.run(
            [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief), "--timeout", "5", "--poll", "0.2",
             "--model", "Helium", *extra_args],
            env=env, capture_output=True, text=True,
        )
        dispatches = [e for e in self._read_logs() if e.get("cmd") == "dispatch"]
        state = json.loads(next((self.state_dir / "tasks").glob("*.json")).read_text(encoding="utf-8"))
        return proc, dispatches, state

    def test_new_menu_dispatch_records_model(self):
        """新建对话派发成功时，任务状态要记下实际使用的模型。"""
        proc, dispatches, st = self._run_with_model({"FAKE_REDISPATCH_DONE": "1"}, "--allow-folder-menu")
        self.assertEqual([e["model"] for e in dispatches], ["Helium"], (proc.stdout, proc.stderr))
        self.assertEqual((st.get("dispatch_mode"), st.get("model_tier")), ("new_menu", "Helium"), st)

    def test_new_menu_model_failure_exits_14_without_redispatch(self):
        """新建对话里切不到指定模型：直接退 14，不再开第二个对话。"""
        proc, dispatches, st = self._run_with_model({
            "FAKE_DISPATCH_FAIL_ON_CALLS": "[1]",
            "FAKE_DISPATCH_FAIL_EXTRA_JSON": json.dumps({"error": "无法切换到模型", "available_models": ["Neon"]}, ensure_ascii=False),
        }, "--allow-folder-menu")
        self.assertEqual(proc.returncode, 14, (proc.stdout, proc.stderr))
        self.assertEqual(len(dispatches), 1, dispatches)
        self.assertEqual(st.get("status"), "failed")

    def test_redispatch_after_continue_failures_keeps_model(self):
        """续跑连续失败后改开新对话重派，也必须带上 --model。"""
        cid = "sidebar.conversation.c_stuck_model"
        self._seed_pool_with_conv(cid)
        proc, dispatches, st = self._run_with_model({
            "FAKE_CONV_ID": cid,
            "FAKE_INITIAL_PARTIAL_RESULT": "第一段已完成，未写 DONE\n",
            "FAKE_CONV_STATUS_SEQ": json.dumps(["idle"]),
            "FAKE_CONTINUE_FAIL_CODE0": "1",
            "FAKE_REDISPATCH_DONE": "1",
            "GEMINI_APP_RUN_CONTINUE_CHECK_SEC": "0.2",
        })
        self.assertEqual(proc.returncode, 0, (proc.stdout, proc.stderr))
        self.assertEqual([e["model"] for e in dispatches], ["Helium", "Helium"], dispatches)
        self.assertEqual((st.get("redispatch_count"), st.get("model_tier")), (1, "Helium"), st)

    def test_quality_gate_markdown_heading_verifies_section_only(self):
        """校验 check_result_quality：## 验证 缺数字时不得被 ## 改动 / 乱序章节 / 列表项劫持 / 缺章节 Fail-Open 绕过。"""
        loader = importlib.machinery.SourceFileLoader("gemini_app_run_qgate_check", str(CLI_BIN))
        spec = importlib.util.spec_from_loader(loader.name, loader)
        mod = importlib.util.module_from_spec(spec)
        loader.exec_module(mod)

        brief_f = self.root / "q_brief.md"
        brief_f.write_text("任务说明\n\n## 怎么算过\n- 单测全部通过\n", encoding="utf-8")

        bad_samples = [
            # 1) 标准顺序但 ## 验证 无数字
            "状态: ok\n\n## 结果\n已完成\n\n## 改动\n修改 3 处逻辑\n\n## 验证\n已目检通过\n\n## 没做完\n无\n\n## 要我接手\n无\n\nDONE\n",
            # 2) 乱序章节（## 验证 排在 ## 改动 前面，不得吞入后文 ## 改动 里的数字）
            "状态: ok\n\n## 结果\n已完成\n\n## 没做完\n无\n\n## 要我接手\n无\n\n## 验证\n已目检通过\n\n## 改动\n修改 3 处逻辑\n\nDONE\n",
            # 3) 前文列表项含 `- 验证：调整 2 处`，不得劫持真正的 ## 验证 章节
            "状态: ok\n\n## 结果\n已完成\n\n## 改动\n- 验证：调整 2 处逻辑\n\n## 验证\n已目检通过\n\n## 没做完\n无\n\n## 要我接手\n无\n\nDONE\n",
            # 4) 缺失 ## 验证 章节时必须 Fail-Closed，不得回退扫全文
            "状态: ok\n\n## 结果\n已完成 5 项\n\n## 改动\n修改 3 处逻辑\n\n## 没做完\n无\n\n## 要我接手\n无\n\nDONE\n",
        ]
        for idx, sample in enumerate(bad_samples):
            p = self.root / f"q_res_bad_{idx}.md"
            p.write_text(sample, encoding="utf-8")
            ok_bad, issues_bad = mod.check_result_quality(p, brief_f, self.child_a)
            self.assertFalse(ok_bad, f"sample {idx} should fail")
            self.assertTrue(any("验证" in item and "数字" in item for item in issues_bad), (idx, issues_bad))

        res_good = self.root / "q_res_good.md"
        res_good.write_text(
            "状态: ok\n\n## 结果\n已完成\n\n## 改动\n修改 3 处逻辑\n\n## 验证\n运行 12 个单测全部通过\n\n## 没做完\n无\n\n## 要我接手\n无\n\nDONE\n",
            encoding="utf-8",
        )
        ok_good, issues_good = mod.check_result_quality(res_good, brief_f, self.child_a)
        self.assertTrue(ok_good, issues_good)

    def test_quality_gate_bullet_verification_section_passes(self):
        """回归验证：列表式 `- 验证：` / `* 验证：` 带数字证据应通过，无数字时不得吞入后续列表章节的数字。"""
        mod = self._load_cli_module(self.state_dir)
        brief_f = self.root / "q_brief_bullet_pass.md"
        brief_f.write_text("任务说明\n\n## 怎么算过\n- 单测全部通过\n", encoding="utf-8")

        for idx, sample in enumerate(
            [
                "状态: ok\n- 结果：已完成\n- 改动：修改 3 处\n- 验证：运行 12 个单测全部通过\n- 没做完：无\n- 要我接手：无\nDONE\n",
                "状态: ok\n* 结果：已完成\n* 改动：修改 3 处\n* 验证：运行 8 个单测全部通过\n* 没做完：无\n* 要我接手：无\nDONE\n",
            ]
        ):
            p = self.root / f"q_res_bullet_good_{idx}.md"
            p.write_text(sample, encoding="utf-8")
            ok, issues = mod.check_result_quality(p, brief_f, self.child_a)
            self.assertTrue(ok, (idx, issues))

        res_bullet_no_digit = self.root / "q_res_bullet_bad.md"
        res_bullet_no_digit.write_text(
            "状态: ok\n- 结果：已完成\n- 验证：已目检通过，未运行测试\n- 改动：修改 3 处逻辑\n- 没做完：无\n- 要我接手：无\nDONE\n",
            encoding="utf-8",
        )
        ok_bad, issues_bad = mod.check_result_quality(res_bullet_no_digit, brief_f, self.child_a)
        self.assertFalse(ok_bad, issues_bad)
        self.assertTrue(any("验证" in item and "数字" in item for item in issues_bad), issues_bad)

    def test_quality_gate_heading_verification_stops_at_bullet_section(self):
        """回归验证：无数字的 `## 验证` 后跟带数字的列表式 `- 改动：` / `* 改动：` 时必须判定为证据不足。"""
        mod = self._load_cli_module(self.state_dir)
        brief_f = self.root / "q_brief_bullet_stop.md"
        brief_f.write_text("任务说明\n\n## 怎么算过\n- 单测全部通过\n", encoding="utf-8")

        for idx, sample in enumerate(
            [
                "状态: ok\n\n## 结果\n已完成\n\n## 验证\n已目检通过，未运行测试\n\n- 改动：修改 3 处逻辑\n- 没做完：无\n- 要我接手：无\n\nDONE\n",
                "状态: ok\n\n## 结果\n已完成\n\n## 验证\n已目检通过，未运行测试\n\n* 改动：修改 3 处逻辑\n* 没做完：无\n* 要我接手：无\n\nDONE\n",
            ]
        ):
            p = self.root / f"q_res_heading_bullet_stop_{idx}.md"
            p.write_text(sample, encoding="utf-8")
            ok, issues = mod.check_result_quality(p, brief_f, self.child_a)
            self.assertFalse(ok, f"sample {idx} should fail")
            self.assertTrue(any("验证" in item and "数字" in item for item in issues), (idx, issues))

    def test_cli_rejects_non_finite_timeout_and_poll_and_bad_env_int(self):
        env = self._base_env(connected=[self.parent_a])
        for bad_args in (
            ["--timeout", "nan"],
            ["--timeout", "inf"],
            ["--poll", "nan"],
            ["--poll", "inf"],
            ["--poll", "-1"],
        ):
            p = subprocess.run(
                [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief), *bad_args],
                env=env,
                capture_output=True,
                text=True,
                timeout=10,
            )
            self.assertEqual(p.returncode, 2, (bad_args, p.stderr))

        # 非法 GEMINI_APP_RUN_MAX_TOTAL_CONTINUE 环境变量不崩溃并正常回退
        env_bad_int = self._base_env(connected=[self.parent_a], extra={"GEMINI_APP_RUN_MAX_TOTAL_CONTINUE": "not-an-int"})
        p_ok = subprocess.run(
            [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief), "--timeout", "1", "--poll", "0.5"],
            env=env_bad_int,
            capture_output=True,
            text=True,
            timeout=15,
        )
        self.assertEqual(p_ok.returncode, 0, p_ok.stderr)

    def test_native_helper_arg_validation_and_finite_json_bounds(self):
        """原生 ax_helper 对缺值/非有限数值参数返回合法失败 JSON 与一致退出码（兼容无 TCC 权限的 CI）。"""
        self.assertTrue(HELPER_BIN.is_file(), f"缺少编译后的 {HELPER_BIN}")
        pre_trust_cases = [
            ["resolve-mount"],
            ["plan-desktop-restore", "--gemini-state"],
            ["plan-desktop-restore", "--gemini-state", "invalid_state"],
            ["self-test-wake-transition", "--frames-json", "not-json"],
        ]
        for argv in pre_trust_cases:
            p = subprocess.run([str(HELPER_BIN), *argv], capture_output=True, text=True, timeout=5)
            self.assertEqual(p.returncode, 2, (argv, p.stdout, p.stderr))
            data = json.loads(p.stdout.strip())
            self.assertFalse(data["ok"])
            self.assertEqual(data["code"], 2)

        post_trust_cases = [
            ["stop-conv", "--conv-id", "sidebar.conversation.c1", "--wait-sec", "inf"],
            ["stop-conv", "--conv-id", "sidebar.conversation.c1", "--wait-sec", "abc"],
            ["stop-conv", "--conv-id", "sidebar.conversation.c1", "--wait-sec", "-1"],
            ["unknown-subcommand"],
        ]
        for argv in post_trust_cases:
            p = subprocess.run([str(HELPER_BIN), *argv], capture_output=True, text=True, timeout=5)
            self.assertIn(p.returncode, (2, 10), (argv, p.stdout, p.stderr))
            data = json.loads(p.stdout.strip())
            self.assertFalse(data["ok"])
            self.assertEqual(data["code"], p.returncode)

        # 实测 sanitizeJSONResult：含 NaN / +Inf / -Inf 的 JSONResult 经 emitAndExit 后必须输出完整合法 JSON 并保留有限字段
        p_san = subprocess.run([str(HELPER_BIN), "self-test-json-sanitize"], capture_output=True, text=True, timeout=5)
        self.assertEqual(p_san.returncode, 0, (p_san.stdout, p_san.stderr))
        san_data = json.loads(p_san.stdout.strip())
        self.assertTrue(san_data["ok"])
        self.assertEqual(san_data["message"], "sanitized_ok")
        self.assertNotIn("foreground_sec", san_data)
        self.assertNotIn("restore_sec", san_data)
        self.assertNotIn("sidebar_scroll_before", san_data)
        self.assertAlmostEqual(san_data["sidebar_scroll_after"], 0.42, places=3)
        self.assertEqual(san_data["step_timings_ms"], {"valid_ms": 12.5})

    def test_fair_lock_same_fd_reentry_and_signal_window_safety(self):
        """P0-1 回归：同进程复用单 fd 时，即使信号落入 flock(LOCK_EX) 后、_HELD_LOCK_DEPTH+=1 前的窗口也不得自死锁。"""
        mod = self._load_cli_module(self.state_dir)
        lf = mod._get_process_lock_file()
        # 模拟信号落在刚拿到内核 flock(LOCK_EX) 但 _HELD_LOCK_DEPTH 尚未递增（仍为 0）的瞬间
        fcntl.flock(lf.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        mod._HELD_LOCK_DEPTH = 0
        try:
            t0 = time.monotonic()
            with mod.fair_lock("release-lease", mod.LOCK_PRIORITY_HIGH, wait_sec=1.5) as locked:
                self.assertTrue(locked)
            self.assertLess(time.monotonic() - t0, 0.5)
            # 再模拟信号落在 LOCK_UN 刚释放但 _HELD_LOCK_DEPTH 尚未递减（仍为 1）的瞬间：
            # 1) 若锁空闲，同 fd 重入成功并维持外层深度 1
            mod._HELD_LOCK_DEPTH = 1
            with mod.fair_lock("release-lease", mod.LOCK_PRIORITY_HIGH, wait_sec=1.5) as locked2:
                self.assertTrue(locked2)
            self.assertEqual(mod._HELD_LOCK_DEPTH, 1)

            # 2) 若外部进程此时已抢走内核锁，绝不无锁闯入临界区，安全回退排队并按 wait_sec 超时返回 False
            fcntl.flock(lf.fileno(), fcntl.LOCK_UN)
            holder = subprocess.Popen(
                [
                    sys.executable, "-c",
                    "import fcntl, sys, time; f = open(sys.argv[1], 'a+'); fcntl.flock(f.fileno(), fcntl.LOCK_EX); print('READY', flush=True); time.sleep(5)",
                    str(mod.LOCK_FILE),
                ],
                stdout=subprocess.PIPE,
                text=True,
            )
            try:
                assert holder.stdout is not None
                self.assertEqual(holder.stdout.readline().strip(), "READY")
                mod._HELD_LOCK_DEPTH = 1
                with mod.fair_lock("release-lease", mod.LOCK_PRIORITY_HIGH, wait_sec=0.15) as locked3:
                    self.assertFalse(locked3)
            finally:
                holder.kill()
                holder.wait(timeout=5)
                if holder.stdout:
                    holder.stdout.close()
        finally:
            try:
                fcntl.flock(lf.fileno(), fcntl.LOCK_UN)
            except OSError:
                pass
            mod._HELD_LOCK_DEPTH = 0

    def test_sigterm_while_waiting_in_high_priority_fair_lock_does_not_self_deadlock(self):
        """回归验证：进程在高优 fair_lock 排队等锁期间收到 SIGTERM 触发 stop-conv + release-lease，不得被自身外层旧票据自死锁。"""
        env = self._base_env(
            connected=[self.parent_a],
            extra={
                "FAKE_CONV_ID": "sidebar.conversation.c_siglock01",
                "FAKE_SKIP_INITIAL_RESULT": "1",
                "FAKE_CONV_STATUS_SEQ": json.dumps(["busy"]),
                "GEMINI_APP_RUN_CONTINUE_CHECK_SEC": "0.2",
            },
        )
        proc = subprocess.Popen(
            [str(CLI_BIN), "--dir", str(self.child_a), "--brief", str(self.brief), "--timeout", "2", "--poll", "0.5"],
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        lock_fh = None
        try:
            # 1) 等任务进入 running 状态
            deadline = time.monotonic() + 10.0
            ready = False
            while time.monotonic() < deadline:
                files = list((self.state_dir / "tasks").glob(f"*-{proc.pid}.json"))
                if files:
                    try:
                        if json.loads(files[0].read_text(encoding="utf-8")).get("status") == "running":
                            ready = True
                            break
                    except Exception:
                        pass
                time.sleep(0.05)
            self.assertTrue(ready, "被测任务未能在 10s 内进入 running")

            # 2) 外部进程抢占 dispatch.lock，等待子进程在 conv-status 高优排队中挂出自己的 0 级票据
            lock_fh = open(self.state_dir / "dispatch.lock", "a+")
            fcntl.flock(lock_fh.fileno(), fcntl.LOCK_EX)
            ticket_seen = False
            wait_t = time.monotonic() + 5.0
            while time.monotonic() < wait_t:
                tickets = list((self.state_dir / "lock_queue").glob(f"0_*_{proc.pid}_*.ticket"))
                if tickets:
                    ticket_seen = True
                    break
                time.sleep(0.05)
            self.assertTrue(ticket_seen, "未观测到子进程挂出高优排队票据")

            # 3) 在子进程仍阻塞于高优 fair_lock 等锁期间发送 SIGTERM，随后释放外层锁
            proc.send_signal(signal.SIGTERM)
            time.sleep(0.15)
            fcntl.flock(lock_fh.fileno(), fcntl.LOCK_UN)
            lock_fh.close()
            lock_fh = None

            # 4) 修复后子进程必须在数秒内完成 click-stop、释放租约并退出 130，且不遗留任何死票
            rc = proc.wait(timeout=8.0)
            self.assertEqual(rc, 130)
            leftover = list((self.state_dir / "lock_queue").glob(f"*_{proc.pid}_*.ticket"))
            self.assertEqual(leftover, [], f"退出后残留票据: {leftover}")
            stop_logs = [e for e in self._read_logs() if e.get("cmd") in ("click-stop", "stop-conv")]
            self.assertTrue(stop_logs, "收到 SIGTERM 后应正常拿到锁并调用 click-stop/stop-conv")
        finally:
            if lock_fh is not None:
                try:
                    fcntl.flock(lock_fh.fileno(), fcntl.LOCK_UN)
                except OSError:
                    pass
                lock_fh.close()
            if proc.poll() is None:
                proc.kill()
                proc.wait(timeout=5)
            for s in (proc.stdout, proc.stderr):
                if s is not None:
                    s.close()

    def test_pool_candidates_evicts_stale_turns_and_prefers_fresh_slots(self):
        """pool_candidates_for_mount 淘汰 turns>=max_turns 槽位，支持 prefer_fresh 与 max_turns=0 关闭。"""
        mod = self._load_cli_module(self.state_dir)
        pool = {
            "conversations": {
                "c_fresh_0": {"mount_dir": str(self.parent_a), "status": "idle", "busy_pid": 0, "turns": 0, "last_used_ts": 300.0},
                "c_fresh_2": {"mount_dir": str(self.parent_a), "status": "idle", "busy_pid": 0, "turns": 2, "last_used_ts": 100.0},
                "c_mid_3": {"mount_dir": str(self.parent_a), "status": "idle", "busy_pid": 0, "turns": 3, "last_used_ts": 50.0},
                "c_stale_5": {"mount_dir": str(self.parent_a), "status": "idle", "busy_pid": 0, "turns": 5, "last_used_ts": 10.0},
            }
        }
        old_max = os.environ.pop("GEMINI_APP_POOL_MAX_TURNS", None)
        old_heavy = os.environ.pop("GEMINI_APP_POOL_HEAVY_MAX_TURNS", None)
        try:
            pref, excl = mod.pool_candidates_for_mount(pool, str(self.parent_a), prefer_fresh=True)
            self.assertEqual(pref, ["c_fresh_0", "c_fresh_2", "c_mid_3"])
            self.assertIn("c_stale_5", excl)

            os.environ["GEMINI_APP_POOL_MAX_TURNS"] = "0"
            pref_all, excl_all = mod.pool_candidates_for_mount(pool, str(self.parent_a), prefer_fresh=False)
            self.assertEqual(pref_all, ["c_fresh_0", "c_fresh_2", "c_mid_3", "c_stale_5"])
            self.assertNotIn("c_stale_5", excl_all)
        finally:
            if old_max is None:
                os.environ.pop("GEMINI_APP_POOL_MAX_TURNS", None)
            else:
                os.environ["GEMINI_APP_POOL_MAX_TURNS"] = old_max
            if old_heavy is None:
                os.environ.pop("GEMINI_APP_POOL_HEAVY_MAX_TURNS", None)
            else:
                os.environ["GEMINI_APP_POOL_HEAVY_MAX_TURNS"] = old_heavy

    def test_prune_idle_pool_entries_prefers_lower_turns_and_evicts_stale(self):
        """prune_idle_pool_entries 将 turns>=max_turns 标为不健康优先淘汰，同时间健康槽位优先保留低轮数。"""
        mod = self._load_cli_module(self.state_dir)
        pool = {
            "conversations": {
                "c_stale": {"mount_dir": str(self.parent_a), "status": "idle", "busy_pid": 0, "turns": 6, "last_used_ts": 999.0},
                "c_high": {"mount_dir": str(self.parent_a), "status": "idle", "busy_pid": 0, "turns": 4, "last_used_ts": 200.0},
                "c_low_a": {"mount_dir": str(self.parent_a), "status": "idle", "busy_pid": 0, "turns": 1, "last_used_ts": 200.0},
                "c_low_b": {"mount_dir": str(self.parent_a), "status": "idle", "busy_pid": 0, "turns": 2, "last_used_ts": 200.0},
            }
        }
        pruned = mod.prune_idle_pool_entries(pool, max_idle_per_mount=2)
        self.assertEqual(pruned, 2)
        self.assertEqual(set(pool["conversations"].keys()), {"c_low_a", "c_low_b"})

    def test_pool_clean_removes_bad_and_stale_slots_but_keeps_busy(self):
        """pool-clean 清理失效与高轮数陈旧空闲槽位，绝不触碰活跃 busy 与健康空闲槽位。"""
        self.state_dir.mkdir(parents=True, exist_ok=True)
        pool_file = self.state_dir / "conv_pool.json"
        pool_file.write_text(json.dumps({
            "conversations": {
                "c_busy_live": {"mount_dir": str(self.parent_a), "status": "busy", "busy_pid": os.getpid(), "turns": 9, "last_used_ts": 100.0},
                "c_healthy": {"mount_dir": str(self.parent_a), "status": "idle", "busy_pid": 0, "turns": 1, "last_done": True, "last_outcome": "done", "last_used_ts": 200.0},
                "c_bad_failed": {"mount_dir": str(self.parent_a), "status": "idle", "busy_pid": 0, "turns": 1, "last_done": False, "last_outcome": "failed", "last_used_ts": 300.0},
                "c_bad_attn": {"mount_dir": str(self.parent_a), "status": "idle", "busy_pid": 0, "turns": 1, "last_outcome": "needs_attention", "last_used_ts": 350.0},
                "c_stale_5": {"mount_dir": str(self.parent_a), "status": "idle", "busy_pid": 0, "turns": 5, "last_done": True, "last_outcome": "done", "last_used_ts": 400.0},
            }
        }), encoding="utf-8")
        env = self._base_env(connected=[self.parent_a])
        p = subprocess.run([str(CLI_BIN), "pool-clean", "--json"], env=env, capture_output=True, text=True)
        self.assertEqual(p.returncode, 0, p.stderr)
        out = json.loads(p.stdout)
        self.assertTrue(out["ok"])
        self.assertEqual(out["removed_bad"], 2)
        self.assertEqual(out["removed_stale"], 1)
        self.assertEqual(out["remaining_total"], 2)
        after = json.loads(pool_file.read_text(encoding="utf-8"))["conversations"]
        self.assertEqual(set(after.keys()), {"c_busy_live", "c_healthy"})

    def test_effort_tier_detection_and_idempotent_protocol_injection(self):
        """detect_effort_tier 按优先级判定档位；apply_effort_protocol 幂等注入且 off 不改动原文。"""
        mod = self._load_cli_module(self.state_dir)
        old_env = os.environ.pop("GEMINI_APP_EFFORT", None)
        try:
            self.assertEqual(mod.detect_effort_tier("[重] 随便写", "fast"), "fast")
            self.assertEqual(mod.detect_effort_tier("[重] 随便写", "off"), "off")
            os.environ["GEMINI_APP_EFFORT"] = "deep"
            self.assertEqual(mod.detect_effort_tier("[轻] 改一行", "auto"), "deep")
            os.environ.pop("GEMINI_APP_EFFORT", None)

            self.assertEqual(mod.detect_effort_tier("[轻] 修正拼写\n详情"), "fast")
            self.assertEqual(mod.detect_effort_tier("[标准] 常规改动"), "standard")
            self.assertEqual(mod.detect_effort_tier("[方案] 架构设计"), "deep")
            self.assertEqual(mod.detect_effort_tier("请做一次完整重构并评估多方案"), "deep")
            self.assertEqual(mod.detect_effort_tier("改一行拼写错误"), "fast")
            self.assertEqual(mod.detect_effort_tier("给 parser 模块补充边界测试并修复返回值"), "standard")

            base = "# 任务\n实现功能\n"
            self.assertEqual(mod.apply_effort_protocol(base, "off"), base)
            once = mod.apply_effort_protocol(base, "deep")
            self.assertIn(mod.EFFORT_PROTOCOL_MARKER, once)
            self.assertIn("对抗性自审", once)
            self.assertEqual(mod.apply_effort_protocol(once, "deep"), once)
        finally:
            if old_env is None:
                os.environ.pop("GEMINI_APP_EFFORT", None)
            else:
                os.environ["GEMINI_APP_EFFORT"] = old_env

    def test_prepare_pool_forwards_model_flag_and_omits_when_empty(self):
        """prepare-pool 仅在指定 --model 或 GEMINI_APP_DEFAULT_MODEL 时透传 --model 给 prepare-pool-slot。"""
        env = self._base_env(connected=[self.parent_a])
        env.pop("GEMINI_APP_DEFAULT_MODEL", None)
        p1 = subprocess.run(
            [str(CLI_BIN), "prepare-pool", "--dir", str(self.parent_a), "--count", "1", "--model", "Neon"],
            env=env, capture_output=True, text=True,
        )
        self.assertEqual(p1.returncode, 0, p1.stderr)
        p2 = subprocess.run(
            [str(CLI_BIN), "prepare-pool", "--dir", str(self.parent_a), "--count", "1"],
            env=env, capture_output=True, text=True,
        )
        self.assertEqual(p2.returncode, 0, p2.stderr)
        prep_logs = [e for e in self._read_logs() if e.get("cmd") == "prepare-pool-slot"]
        self.assertEqual(len(prep_logs), 2)
        self.assertEqual(prep_logs[0].get("model"), "Neon")
        self.assertEqual(prep_logs[1].get("model"), "")


if __name__ == "__main__":
    unittest.main(verbosity=2)
