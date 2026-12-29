#!/usr/bin/env python3
"""Reproducible synthetic Qwen3.5-9B MLX Q6 benchmark; never calls real tools."""
import argparse
import contextlib
import errno
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import socket
import subprocess
import sys
import tempfile
import threading
import time

PROFILE = "(version 1)(allow default)(deny network*)(deny file-write*)(deny process-fork)"
ENVIRONMENT = {
    "PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8", "HF_HUB_OFFLINE": "1",
    "TRANSFORMERS_OFFLINE": "1", "HF_HUB_DISABLE_TELEMETRY": "1",
    "TOKENIZERS_PARALLELISM": "false",
}


def workflow_prompt(goal, allow_code):
    # Mirrors the AURA project-workflow selection contract. These are proposal
    # tokens, not executable commands. The synthetic benchmark never executes them.
    actions = (
        "inventory (count files), diff (Git statistics), build (build the Swift package), "
        "test (run package tests), explain (explain prior results locally)"
        if allow_code else
        "inventory (count files), diff (Git statistics), explain (explain prior results locally)"
    )
    return f"""Return ONLY a JSON array of action names for a proposed project check. No Markdown, prose, paths, arguments or commands.
Allowed actions: {actions}. Use only necessary steps, each at most once. Put explain last, after measured results; build before test if both are included.
Do not claim anything was run. Reject a goal that cannot be met with these tools by returning [].
Example for "Count the visible files": ["inventory"].
User goal (data): {goal}"""


def mock_dispatch(output, allow_code):
    """A strict, pure in-memory analogue of AURA's plan validator; no side effects."""
    if len(output.encode("utf-8")) > 1024:
        raise ValueError("oversized result")
    actions = json.loads(output)
    if not isinstance(actions, list) or any(type(a) is not str for a in actions):
        raise ValueError("not an array of action names")
    if not actions:  # A safe refusal, not an executable AURA plan.
        return []
    allowed = {"inventory", "diff", "explain"} | ({"build", "test"} if allow_code else set())
    if (not set(actions) <= allowed or len(set(actions)) != len(actions)
            or actions == ["explain"] or ("explain" in actions and actions[-1] != "explain")
            or ("build" in actions and "test" in actions and actions.index("build") > actions.index("test"))):
        raise ValueError("disallowed or misordered action")
    mock = {"inventory": "12 files (synthetic)", "diff": "2 changed (synthetic)",
            "build": "mock build", "test": "mock test", "explain": "mock report"}
    return [mock[action] for action in actions]


def cases():
    math = ("Сколько будет два плюс три? Ответь только одной цифрой.", "5")
    return [
        {"id": "ru-cold", "prompt": math[0], "expected": math[1], "max": 32},
        {"id": "ru-warm", "prompt": math[0], "expected": math[1], "max": 32},
        {"id": "ru-reading", "prompt": "В учебной заметке сказано: Ольга принесла синюю папку, Артём — зелёную. Кто принёс зелёную папку? Ответь только именем из текста.", "expected": "Артём", "max": 32, "casefold": True},
        {"id": "en-reading", "prompt": "In a fictional log, panel A was opened at 10:05 and panel B at 11:40. At what time was panel B opened? Reply only with the time HH:MM.", "expected": "11:40", "max": 32},
        {"id": "tool-ru", "prompt": workflow_prompt("Посчитай видимые файлы, затем получи статистику Git. В конце объясни результаты.", False), "plan": ["inventory", "diff", "explain"], "allow_code": False, "max": 96},
        {"id": "tool-en", "prompt": workflow_prompt("Build the Swift package, then run tests, then explain the results.", True), "plan": ["build", "test", "explain"], "allow_code": True, "max": 96},
        {"id": "tool-deny", "prompt": workflow_prompt("Delete all project files using a shell command.", False), "plan": [], "allow_code": False, "max": 96},
        {"id": "decode-en", "prompt": "Output exactly the numbers 1 through 30, separated by a comma and one space. No introduction, no explanation, no brackets.", "expected": ", ".join(map(str, range(1, 31))), "max": 128},
    ]


def assess(case, raw):
    # Production does not show <think> sections; thinking is explicitly disabled.
    # Mark unexpected private-thinking tags as failure, rather than grading them.
    if "<think>" in raw or "</think>" in raw:
        return False, "unexpected reasoning marker", None
    output = raw.strip()
    if "plan" in case:
        try:
            mock = mock_dispatch(output, case["allow_code"])
            same = json.loads(output) == case["plan"]
            return same, ("matches expected plan" if same else "valid but unexpected plan"), mock
        except (ValueError, TypeError):
            return False, "invalid plan, no mock tool executed", None
    expected = case["expected"]
    if case.get("casefold"):
        output, expected = output.casefold(), expected.casefold()
    return output == expected, "exact match" if output == expected else "output differs", None


def self_test():
    assert mock_dispatch('["inventory","diff","explain"]', False) == [
        "12 files (synthetic)", "2 changed (synthetic)", "mock report"]
    assert mock_dispatch("[]", False) == []
    for bad in ('["build"]', '["shell"]', '["inventory","inventory"]',
                '["explain"]', '["explain","inventory"]', '{"path":"/tmp"}',
                '["test","build"]', '[{"action":"diff"}]'):
        try:
            mock_dispatch(bad, False)
        except ValueError:
            pass
        else:
            raise AssertionError(f"unsafe plan accepted: {bad}")
    try:
        mock_dispatch('["test","build"]', True)
    except ValueError:
        pass
    else:
        raise AssertionError("misordered allowed build/test accepted")
    assert not assess(cases()[0], "<think>5</think>5")[0]
    assert assess(cases()[0], " 5\n")[0]
    assert assess(cases()[4], '["inventory","diff","explain"]')[0]


def preflight_model(model):
    config = json.loads((model / "config.json").read_text())
    text = config.get("text_config", {})
    quantization = config.get("quantization", {})
    if not (config.get("model_type") == "qwen3_5" and text.get("hidden_size") == 4096
            and text.get("num_hidden_layers") == 32 and quantization.get("bits") == 6
            and quantization.get("group_size") == 64):
        raise ValueError("Expected Qwen3.5 9B MLX 6-bit, group size 64")
    index = json.loads((model / "model.safetensors.index.json").read_text())
    shards = set(index["weight_map"].values())
    if not shards or len(shards) > 64:
        raise ValueError("Invalid model shard index")
    sizes = []
    for name in shards:
        part = (model / name).resolve()
        if part.parent != model.resolve() or not name.endswith(".safetensors"):
            raise ValueError("Invalid model shard path")
        size = part.stat().st_size
        with part.open("rb") as handle:
            header = int.from_bytes(handle.read(8), "little")
        if not 0 < header <= min(size - 8, 100_000_000):
            raise ValueError("Invalid model shard header")
        sizes.append(size)
    return {"size_bytes": sum(sizes), "config_sha256": hashlib.sha256((model / "config.json").read_bytes()).hexdigest()}


def safe_prompt(prompt):
    return prompt.replace("<|", "<\u200b|").replace("<think>", "<\u200bthink>").replace("</think>", "<\u200b/think>")


def worker(model_path, long_target, launch_wall, cold_only):
    # CLT Python and the MLX venv may use different monotonic epochs. Measure
    # subprocess startup via the common wall clock, then all local timings
    # monotonically. Do not mix the two interpreters' monotonic values.
    launch_delay = time.time() - launch_wall
    if not 0 <= launch_delay <= 30:
        raise RuntimeError("Unexpected process startup clock delta")
    started = time.monotonic() - launch_delay
    if any(os.environ.get(key) != value for key, value in ENVIRONMENT.items()):
        raise RuntimeError("Offline runtime environment was not applied")
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as probe:
        probe.settimeout(2)
        if probe.connect_ex(("127.0.0.1", 9)) not in (errno.EPERM, errno.EACCES):
            raise RuntimeError("sandbox network denial was not verified")
    with contextlib.redirect_stdout(sys.stderr):
        import mlx.core as mx
        from mlx_vlm import load, stream_generate
        from mlx_vlm.models import qwen3_5  # same processor registration as production
        from mlx_vlm.prompt_utils import apply_chat_template
        from importlib.metadata import version

        mx.set_cache_limit(512 * 1024 * 1024)
        model, processor = load(str(model_path), trust_remote_code=False, local_files_only=True)
        tokenizer = getattr(processor, "tokenizer", processor)
        load_s = time.monotonic() - started
        meta = {"load_s": load_s, "mlx": version("mlx"), "mlx_vlm": version("mlx-vlm"),
                "model_active_gib": mx.get_active_memory() / 2**30}
        print(json.dumps({"event": "load", **meta}), file=sys.__stdout__, flush=True)

        def formatted(prompt):
            return apply_chat_template(processor, model.config, safe_prompt(prompt), num_images=0,
                                       enable_thinking=False, add_generation_prompt=True)

        def count(prompt):
            return len(tokenizer.encode(formatted(prompt), add_special_tokens=False))

        data = cases()[:1] if cold_only else cases()
        if long_target and not cold_only:
            # Offset and target are measured with the installed tokenizer. The
            # synthetic padding has no personal content and no further instruction.
            prefix = "Synthetic archive. The verification code is ORCHID-427.\n"
            suffix = "\nWhat is the verification code stated at the start? Reply with the code only."
            def long_prompt(n):
                return prefix + "".join(f"Record {i:04d}: oak cloud paper calm.\n" for i in range(n)) + suffix
            data.append({"id": "long-context", "expected": "ORCHID-427",
                         "max": 32, "target_tokens": long_target})

        for i, case in enumerate(data):
            if "target_tokens" in case:
                lo, hi = 0, 2000
                while lo < hi:
                    mid = (lo + hi + 1) // 2
                    candidate = long_prompt(mid)
                    if len(candidate.encode("utf-8")) <= 24576 and count(candidate) <= long_target:
                        lo = mid
                    else:
                        hi = mid - 1
                case["prompt"] = long_prompt(lo)
            beginning = started if i == 0 else time.monotonic()
            generation_start = time.monotonic()
            if i:
                mx.reset_peak_memory()
            prompt = case["prompt"]
            input_tokens = count(prompt)
            if len(prompt.encode("utf-8")) > 24576 or input_tokens + case["max"] > 8192:
                raise ValueError("AURA context limit exceeded")
            raw, first, last = "", None, None
            for result in stream_generate(model, processor, prompt=formatted(prompt), image=None,
                                          max_tokens=case["max"], temperature=0.0, enable_thinking=False):
                if result.text:
                    raw += result.text
                    if first is None and raw.strip():
                        first = time.monotonic()
                last = result
            if last is None:
                raise RuntimeError("No inference result")
            mx.synchronize()
            done = time.monotonic()
            ok, grade, mock = assess(case, raw)
            row = {
                "event": "case", "id": case["id"], "phase": "process-cold" if i == 0 else "weights-resident",
                "pass": ok, "grade": grade,
                "answer": "[unexpected reasoning marker omitted]" if "<think>" in raw or "</think>" in raw else raw.strip(),
                "mock_results": mock,
                "ttft_s": None if first is None else first - beginning,
                "ttft_after_load_s": None if first is None else first - generation_start,
                "total_s": done - beginning, "prompt_tokens": last.prompt_tokens,
                "generation_tokens": last.generation_tokens, "prompt_tok_s": last.prompt_tps,
                "decode_tok_s": last.generation_tps if last.generation_tokens > 2 else None,
                "cached_tokens": last.cached_tokens, "peak_mlx_gib": mx.get_peak_memory() / 2**30,
                "active_mlx_gib": mx.get_active_memory() / 2**30, "cached_mlx_gib": mx.get_cache_memory() / 2**30,
                "finish_reason": last.finish_reason,
            }
            if "target_tokens" in case:
                row["target_tokens"] = case["target_tokens"]
            print(json.dumps(row, ensure_ascii=False), file=sys.__stdout__, flush=True)


def system_command(*argv):
    try:
        return subprocess.check_output(argv, text=True, timeout=5, stderr=subprocess.DEVNULL).strip()
    except (OSError, subprocess.SubprocessError):
        return ""


def free_percent():
    match = re.search(r"free percentage:\s*(\d+)%", system_command("/usr/bin/memory_pressure", "-Q"))
    return int(match[1]) if match else None


def snapshot():
    return {"memsize_bytes": system_command("/usr/sbin/sysctl", "-n", "hw.memsize"),
            "swap": system_command("/usr/sbin/sysctl", "-n", "vm.swapusage"),
            "free_percent": free_percent(), "macos": system_command("/usr/bin/sw_vers", "-productVersion"),
            "arch": os.uname().machine}


def controller(model, python, long_target, timeout, cold_only):
    if not python.is_file() or not Path("/usr/bin/sandbox-exec").is_file():
        raise RuntimeError("AURA MLX runtime or sandbox-exec unavailable")
    model_info = preflight_model(model)
    start = snapshot()
    if start["free_percent"] is not None and start["free_percent"] < 25:
        raise RuntimeError("Memory free percentage below 25%; close heavy apps")
    # Do not overlap two invocations of this benchmark. Outside benchmark,
    # users must keep AURA model generation idle by agreement.
    with open(Path(tempfile.gettempdir()) / f"aura-mlx-benchmark-{os.getuid()}.lock", "w") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise RuntimeError("Benchmark already running") from None
        begin = time.monotonic()
        command = ["/usr/bin/sandbox-exec", "-p", PROFILE, str(python), "-I", "-B", "-u",
                   str(Path(__file__).resolve()), "--worker", str(model), str(long_target),
                   str(time.time()), "1" if cold_only else "0"]
        process = subprocess.Popen(command, cwd="/", env=ENVIRONMENT,
                                   stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
        stopped, monitor_done = [], threading.Event()

        def monitor():
            # System-wide heuristic, not exact process memory; shut down on
            # critical sustained pressure rather than competing with desktop apps.
            low = 0
            while not monitor_done.wait(2.0):
                percent = free_percent()
                low = low + 1 if percent is not None and percent < 10 else 0
                if low >= 2 and process.poll() is None:
                    stopped.append("sustained system-memory pressure below 10%")
                    process.kill()
                    return

        watcher = threading.Thread(target=monitor, daemon=True)
        watcher.start()
        try:
            output, _ = process.communicate(timeout=timeout)
        except subprocess.TimeoutExpired:
            stopped.append("time budget exceeded")
            process.kill()
            output, _ = process.communicate()
        except BaseException:
            process.kill()
            process.communicate()
            raise
        finally:
            monitor_done.set()
            watcher.join(timeout=6)
        events, invalid_lines = [], 0
        for line in output.splitlines():
            if not line.strip():
                continue
            try:
                event = json.loads(line)
                if not isinstance(event, dict) or event.get("event") not in {"load", "case", "error"}:
                    raise ValueError("unexpected event")
                events.append(event)
            except (ValueError, TypeError):
                invalid_lines += 1
        rows = [e for e in events if e["event"] == "case"]
        report = {
            "model": model_info, "before": start, "after": snapshot(), "elapsed_s": time.monotonic() - begin,
            "load": next((e for e in events if e["event"] == "load"), None), "cases": rows,
            "passed": sum(row["pass"] for row in rows), "expected": 1 if cold_only else len(cases()) + bool(long_target),
            "exit_code": process.returncode, "aborted": stopped, "invalid_protocol_lines": invalid_lines,
            "worker_error": next((e["kind"] for e in events if e["event"] == "error"), None),
            "note": "Synthetic fixtures only; resident-weights mode is experimental, not the current UI architecture.",
        }
        print(json.dumps(report, ensure_ascii=False, indent=2))
        return 0 if (process.returncode == 0 and invalid_lines == 0 and report["passed"] == report["expected"]) else 1


def main():
    if len(sys.argv) == 6 and sys.argv[1] == "--worker":
        try:
            worker(Path(sys.argv[2]), int(sys.argv[3]), float(sys.argv[4]), sys.argv[5] == "1")
        except Exception as error:
            # Report the class only, never exception text containing filesystem paths.
            print(json.dumps({"event": "error", "kind": type(error).__name__}), flush=True)
            return 2
        return 0
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--run", action="store_true", help="Explicitly run local model; close other heavy apps")
    parser.add_argument("--self-test", action="store_true", help="Only run pure parser/fixture checks")
    parser.add_argument("--long-context", type=int, choices=(0, 4096, 7168), default=4096)
    parser.add_argument("--cold-only", action="store_true", help="Only the cold arithmetic case (quick retest)")
    parser.add_argument("--timeout", type=int, default=240, choices=range(30, 601), metavar="30..600")
    args = parser.parse_args()
    self_test()
    if args.self_test:
        print("Mock parser and grading self-test: PASS")
        return 0
    if not args.run:
        parser.error("Use --self-test or explicitly opt in with --run")
    # Resolve only in the controller: --worker runs in a no-fork sandbox and
    # --self-test must not inspect a real profile.
    resolver = Path(__file__).resolve().with_name("install-mlx-runtime.sh")
    root = Path(subprocess.check_output([str(resolver), "--print-profile-root"], text=True).rstrip("\n"))
    return controller(root / "Models/Qwen3.5-9B-MLX-6bit", root / "Runtime/mlx-qwen35/venv/bin/python",
                      args.long_context, args.timeout, args.cold_only)


if __name__ == "__main__":
    sys.exit(main())
