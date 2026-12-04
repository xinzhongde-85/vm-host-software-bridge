#!/usr/bin/env python3
"""Claude Desktop stdio MCP adapter for the existing restricted HostExec API.

This adapter deliberately offers no shell, executable selection, SSH option,
network forwarding, or arbitrary host path operation. All host work goes via
the pinned SSH key and the server's existing forced JSON dispatcher.
"""

from __future__ import annotations

import json
import os
import re
import subprocess
import sys
from typing import Any

PROTOCOL_VERSION = "2025-11-25"
SERVER_INFO = {"name": "claude-hostexec", "version": "1.4.0"}
MAX_MESSAGE_BYTES = 1_048_576
MAX_TOOL_WAIT_MS = 10_000
SSH_TIMEOUT_SECONDS = 20
HOST = os.environ.get("HOSTEXEC_HOST", "").strip()
PORT = os.environ.get("HOSTEXEC_PORT", "2222")
USER = os.environ.get("HOSTEXEC_USER", "ClaudeHostExec").strip()
KNOWN_HOSTS = os.environ.get("HOSTEXEC_KNOWN_HOSTS", "")

SHARES = ["P", "Q", "R", "S", "T", "L", "M", "N", "O", "U", "V", "W", "X", "Y", "Z"]


def _write(message: dict[str, Any]) -> None:
    # Keep JSON framing compatible with Windows pipes using a legacy code page.
    sys.stdout.write(json.dumps(message, ensure_ascii=True, separators=(",", ":")) + "\n")
    sys.stdout.flush()


def _log(message: str) -> None:
    print(f"claude-hostexec-mcp: {message}", file=sys.stderr, flush=True)


def _ssh_request(request: dict[str, Any]) -> dict[str, Any]:
    profile = os.environ.get("USERPROFILE")
    windir = os.environ.get("WINDIR", r"C:\Windows")
    if not profile:
        raise RuntimeError("USERPROFILE is unavailable.")
    key = os.environ.get("HOSTEXEC_KEY") or os.path.join(profile, ".ssh", "claude-hostexec-ed25519")
    known_hosts = KNOWN_HOSTS or os.path.join(profile, ".ssh", "claude-hostexec_known_hosts")
    if not HOST or not re.fullmatch(r"[A-Za-z0-9.-]{1,253}", HOST):
        raise RuntimeError("Set HOSTEXEC_HOST to the host address on the isolated VM network.")
    try:
        port = int(PORT)
    except ValueError as exc:
        raise RuntimeError("HOSTEXEC_PORT must be an integer between 1 and 65535.") from exc
    if not 1 <= port <= 65535:
        raise RuntimeError("HOSTEXEC_PORT must be between 1 and 65535.")
    if not re.fullmatch(r"[A-Za-z0-9._-]{1,64}", USER):
        raise RuntimeError("HOSTEXEC_USER contains unsupported characters.")
    ssh = os.path.join(windir, "System32", "OpenSSH", "ssh.exe")
    for label, path in (("private key", key), ("pinned host key", known_hosts), ("OpenSSH client", ssh)):
        if not os.path.isfile(path):
            raise RuntimeError(f"{label} is unavailable: {path}")

    args = [
        ssh, "-T", "-i", key, "-p", str(port),
        "-o", "BatchMode=yes", "-o", "IdentitiesOnly=yes",
        "-o", "StrictHostKeyChecking=yes", "-o", f"UserKnownHostsFile={known_hosts}",
        "-o", "ConnectTimeout=5", f"{USER}@{HOST}",
    ]
    wire = json.dumps(request, ensure_ascii=False, separators=(",", ":")) + "\n"
    try:
        result = subprocess.run(
            args, input=wire, text=True, encoding="utf-8", errors="replace",
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=SSH_TIMEOUT_SECONDS,
            check=False, shell=False, creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
        )
    except subprocess.TimeoutExpired as exc:
        raise RuntimeError(f"HostExec SSH request exceeded {SSH_TIMEOUT_SECONDS} seconds.") from exc
    if result.returncode != 0:
        detail = result.stderr.strip()[-4000:]
        raise RuntimeError(f"HostExec SSH failed (exit {result.returncode}): {detail}")
    lines = [line for line in result.stdout.split("\n") if line.strip()]
    if len(lines) != 1:
        raise RuntimeError(f"HostExec returned {len(lines)} non-empty response lines; expected one JSON object.")
    try:
        payload = json.loads(lines[0])
    except json.JSONDecodeError as exc:
        raise RuntimeError("HostExec returned invalid JSON.") from exc
    if not isinstance(payload, dict):
        raise RuntimeError("HostExec response was not a JSON object.")
    return payload


def _backend(request: dict[str, Any]) -> dict[str, Any]:
    response = _ssh_request(request)
    if response.get("ok") is not True:
        raise RuntimeError(str(response.get("error") or response))
    return response


def _submit_python(args: dict[str, Any]) -> dict[str, Any]:
    tool = args["runtime"]
    request = {
        "op": "submit", "tool": tool, "share": args["share"],
        "cwd": args["cwd"], "script": args["script"],
        "args": args.get("args", []), "wait_ms": args.get("wait_ms", 0),
    }
    return _backend(request)


SOFTWARE_PROFILES = (
    "host_python312", "host_python313", "powershell51", "node24",
    "ffmpeg_legacy", "abaqus_standard", "abaqus_explicit", "abaqus_python", "comsol64_batch",
)
WRITABLE_SHARES = ("Q", "L", "M", "Z")


def _submit_software(args: dict[str, Any]) -> dict[str, Any]:
    allowed = {"profile", "share", "cwd", "script", "input_file", "output_file", "odb_reader_script", "args", "cpus", "wait_ms"}
    if set(args) - allowed:
        raise ValueError("Unexpected host software task field.")
    profile, share = args.get("profile"), args.get("share")
    if profile not in SOFTWARE_PROFILES or share not in WRITABLE_SHARES:
        raise ValueError("Choose a registered software profile and writable share Q/L/M/Z.")
    for field in ("cwd",):
        value = args.get(field)
        if not isinstance(value, str) or not value or len(value) > 4096 or value.startswith(("\\", "/")) or ":" in value or ".." in value.replace("\\", "/").split("/"):
            raise ValueError(f"{field} must be a relative path under the selected share.")
    script_profiles = {"host_python312", "host_python313", "powershell51", "node24", "abaqus_python"}
    common = {"profile", "share", "cwd", "wait_ms"}
    if profile in script_profiles:
        if set(args) - (common | {"script", "args"}):
            raise ValueError("This profile accepts only script, args, and wait_ms in addition to profile/share/cwd.")
        value = args.get("script")
        if not isinstance(value, str) or not value or len(value) > 4096:
            raise ValueError("This profile requires a relative script path under the selected share.")
    elif profile == "ffmpeg_legacy":
        if set(args) - (common | {"input_file", "output_file"}):
            raise ValueError("FFmpeg accepts only input_file and output_file in addition to profile/share/cwd.")
        for field in ("input_file", "output_file"):
            value = args.get(field)
            if not isinstance(value, str) or not value or len(value) > 4096:
                raise ValueError("FFmpeg requires relative input_file and output_file paths.")
        if "script" in args:
            raise ValueError("FFmpeg does not accept a script path.")
    elif profile == "comsol64_batch":
        if set(args) - (common | {"input_file", "output_file"}):
            raise ValueError("COMSOL accepts only input_file and output_file in addition to profile/share/cwd.")
        for field in ("input_file", "output_file"):
            value = args.get(field)
            if not isinstance(value, str) or not value or len(value) > 4096 or not value.lower().endswith(".mph"):
                raise ValueError("COMSOL requires relative .mph input_file and output_file paths.")
    elif profile in {"abaqus_standard", "abaqus_explicit"}:
        if set(args) - (common | {"input_file", "odb_reader_script", "cpus"}):
            raise ValueError("Abaqus solver profiles accept only input_file, odb_reader_script, cpus, and wait_ms in addition to profile/share/cwd.")
        value = args.get("input_file")
        if not isinstance(value, str) or not value or len(value) > 4096:
            raise ValueError("Abaqus solver profiles require an existing relative .inp input_file.")
        if "script" in args or "output_file" in args:
            raise ValueError("Abaqus solver profiles use the generated job output name; script/output_file are not accepted.")
        reader = args.get("odb_reader_script")
        if reader is not None and (not isinstance(reader, str) or not reader or len(reader) > 4096):
            raise ValueError("odb_reader_script must be a relative .py path.")
        cpus = args.get("cpus", 1)
        if isinstance(cpus, bool) or not isinstance(cpus, int) or not 1 <= cpus <= 32:
            raise ValueError("cpus must be an integer from 1 through 32.")
    argv = args.get("args", [])
    if not isinstance(argv, list) or len(argv) > 64 or not all(isinstance(item, str) and len(item) <= 4096 for item in argv):
        raise ValueError("args must be an array of at most 64 strings, each at most 4096 characters.")
    if profile in {"abaqus_standard", "abaqus_explicit", "ffmpeg_legacy", "comsol64_batch"} and argv:
        raise ValueError("This profile accepts only its typed parameters, not free-form command arguments.")
    wait_ms = args.get("wait_ms", 0)
    if isinstance(wait_ms, bool) or not isinstance(wait_ms, int) or not 0 <= wait_ms <= MAX_TOOL_WAIT_MS:
        raise ValueError(f"wait_ms must be an integer from 0 through {MAX_TOOL_WAIT_MS}.")
    request = {"op": "submit", "tool": "host_software", "profile": profile,
               "share": share, "cwd": args["cwd"], "wait_ms": wait_ms}
    for key in ("script", "input_file", "output_file", "odb_reader_script", "cpus", "args"):
        if key in args:
            request[key] = args[key]
    return _backend(request)


def _read_odb(args: dict[str, Any]) -> dict[str, Any]:
    allowed = {"cwd", "odb_file", "input_file", "wait_ms"}
    if set(args) - allowed or not {"cwd", "odb_file"}.issubset(args):
        raise ValueError("Provide cwd and odb_file, plus optional input_file and wait_ms.")
    cwd = args["cwd"]
    if not isinstance(cwd, str) or not cwd or len(cwd) > 4096 or cwd.startswith(("\\\\", "/")) or ":" in cwd or ".." in cwd.replace("\\", "/").split("/"):
        raise ValueError("cwd must be a relative path under writable share Z.")
    odb_file = args["odb_file"]
    if not isinstance(odb_file, str) or not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,180}\.odb", odb_file, re.IGNORECASE):
        raise ValueError("odb_file must be a simple .odb filename in cwd, without directories.")
    input_file = args.get("input_file", "model.inp")
    if not isinstance(input_file, str) or not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,180}\.inp", input_file, re.IGNORECASE):
        raise ValueError("input_file must be a simple .inp filename in cwd, without directories.")
    wait_ms = args.get("wait_ms", 0)
    if isinstance(wait_ms, bool) or not isinstance(wait_ms, int) or not 0 <= wait_ms <= MAX_TOOL_WAIT_MS:
        raise ValueError(f"wait_ms must be an integer from 0 through {MAX_TOOL_WAIT_MS}.")
    return _submit_software({
        "profile": "abaqus_python", "share": "Z", "cwd": cwd,
        "script": "scripts/host_odb_read.py", "args": [odb_file, input_file],
        "wait_ms": wait_ms,
    })

def _fixed_query(tool: str, share: str, cwd: str) -> dict[str, Any]:
    submitted = _backend({
        "op": "submit", "tool": tool, "share": share,
        "cwd": cwd, "args": [], "wait_ms": 0,
    })
    job_id = submitted.get("job_id")
    if not job_id:
        return submitted
    status = _backend({"op": "status", "job_id": job_id})
    out = _backend({"op": "tail", "job_id": job_id, "stream": "stdout"})
    err = _backend({"op": "tail", "job_id": job_id, "stream": "stderr"})
    return {
        "job_id": job_id,
        "state": status.get("state"),
        "exit_code": status.get("exit_code"),
        "stdout": out.get("tail", ""),
        "stderr": err.get("tail", ""),
        "stdout_truncated": out.get("truncated", False),
        "stderr_truncated": err.get("truncated", False),
    }


def _fixed_app_smoke(tool: str) -> dict[str, Any]:
    if tool not in ("matlab_smoke", "abaqus_odb_smoke"):
        raise ValueError("This fixed application task is not enabled.")
    return _backend({
        "op": "submit", "tool": tool, "share": "Z", "cwd": "hostexec",
        "args": [], "wait_ms": 1000,
    })


TOOL_DEFS = [
    {
        "name": "host_capabilities",
        "description": "Show the fixed host tools, project shares, and execution limits currently allowed by HostExec.",
        "inputSchema": {"type": "object", "properties": {}, "additionalProperties": False},
    },
    {
        "name": "host_python_submit",
        "description": "Run an existing Python script from a named shared project directory in the host's network-disabled AppContainer. Returns a job ID for status/log/stop. It cannot run inline code or choose an executable path.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "runtime": {"type": "string", "enum": ["python312", "python313"]},
                "share": {"type": "string", "enum": SHARES},
                "cwd": {"type": "string", "minLength": 1, "maxLength": 4096},
                "script": {"type": "string", "minLength": 1, "maxLength": 4096},
                "args": {"type": "array", "items": {"type": "string", "maxLength": 4096}, "maxItems": 64},
                "wait_ms": {"type": "integer", "minimum": 0, "maximum": MAX_TOOL_WAIT_MS},
            },
            "required": ["runtime", "share", "cwd", "script"],
            "additionalProperties": False,
        },
    },
    {
        "name": "host_software_submit",
        "description": "Submit a registered host software profile (Python 3.12/3.13, PowerShell 5.1, Node 24, legacy FFmpeg, Abaqus Standard/Explicit/Python, or COMSOL 6.4 batch). The host selects the executable from protected configuration and runs it as the non-administrator ClaudeHostExec standard user so installed applications can use that account's normal environment and license configuration. Provide only paths relative to writable share Q/L/M/Z; results are written there and stay off MCP responses. No arbitrary executable path, shell command, or administrator execution is exposed.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "profile": {"type": "string", "enum": list(SOFTWARE_PROFILES)},
                "share": {"type": "string", "enum": list(WRITABLE_SHARES)},
                "cwd": {"type": "string", "minLength": 1, "maxLength": 4096},
                "script": {"type": "string", "minLength": 1, "maxLength": 4096},
                "input_file": {"type": "string", "minLength": 1, "maxLength": 4096},
                "output_file": {"type": "string", "minLength": 1, "maxLength": 4096},
                "odb_reader_script": {"type": "string", "minLength": 1, "maxLength": 4096},
                "cpus": {"type": "integer", "minimum": 1, "maximum": 32},
                "args": {"type": "array", "items": {"type": "string", "maxLength": 4096}, "maxItems": 64},
                "wait_ms": {"type": "integer", "minimum": 0, "maximum": MAX_TOOL_WAIT_MS}
            },
            "required": ["profile", "share", "cwd"],
            "additionalProperties": False
        },
    },
    {
        "name": "host_abaqus_odb_read",
        "description": "Read an existing ODB in the host's Abaqus Python, read-only. The fixed reader writes odb_summary_<odb-stem>.json beside the ODB on Z and reports step/frame/field metadata plus the input SHA-256. Provide only cwd and an ODB filename in that directory; no arbitrary script, executable, or output path is accepted.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "cwd": {"type": "string", "minLength": 1, "maxLength": 4096},
                "odb_file": {"type": "string", "pattern": "^[A-Za-z0-9][A-Za-z0-9_.-]{0,180}\\.odb$"},
                "input_file": {"type": "string", "pattern": "^[A-Za-z0-9][A-Za-z0-9_.-]{0,180}\\.inp$"},
                "wait_ms": {"type": "integer", "minimum": 0, "maximum": MAX_TOOL_WAIT_MS}
            },
            "required": ["cwd", "odb_file"],
            "additionalProperties": False
        },
    },
    {
        "name": "host_gpu_query",
        "description": "Read fixed NVIDIA GPU utilization, memory, and temperature fields; no arbitrary command arguments are accepted.",
        "inputSchema": {"type": "object", "properties": {}, "additionalProperties": False},
    },
    {
        "name": "host_git_status",
        "description": "Read-only status of the configured Git worktree on the host; no Git arguments, hooks, or network operations are accepted.",
        "inputSchema": {"type": "object", "properties": {}, "additionalProperties": False},
    },
    {
        "name": "host_app_versions",
        "description": "Read fixed local version metadata for installed Abaqus, MATLAB, and COMSOL executables. This does not launch the applications or contact license servers; no paths or arguments are accepted.",
        "inputSchema": {"type": "object", "properties": {}, "additionalProperties": False},
    },
    {
        "name": "host_matlab_smoke",
        "description": "Run one fixed MATLAB R2025b version/arithmetic check in a temporary network-disabled AppContainer. No code, paths, or arguments are accepted. Returns a job ID for status/log/stop; requires the already-installed local MATLAB license to work without network access.",
        "inputSchema": {"type": "object", "properties": {}, "additionalProperties": False},
    },
    {
        "name": "host_abaqus_odb_smoke",
        "description": "Run a fixed one-element Abaqus Standard smoke model in a temporary network-disabled AppContainer, then open only its generated ODB read-only and report steps/frames/fields. One CPU; no caller files or arguments are accepted. Returns a job ID for status/log/stop.",
        "inputSchema": {"type": "object", "properties": {}, "additionalProperties": False},
    },
    {
        "name": "host_job_status",
        "description": "Get status and bounded log counters for a HostExec Python job.",
        "inputSchema": {"type": "object", "properties": {"job_id": {"type": "string", "pattern": "^[0-9a-fA-F]{32}$"}}, "required": ["job_id"], "additionalProperties": False},
    },
    {
        "name": "host_job_tail",
        "description": "Read the most recent bounded stdout or stderr text for a HostExec job.",
        "inputSchema": {"type": "object", "properties": {"job_id": {"type": "string", "pattern": "^[0-9a-fA-F]{32}$"}, "stream": {"type": "string", "enum": ["stdout", "stderr"]}}, "required": ["job_id", "stream"], "additionalProperties": False},
    },
    {
        "name": "host_job_stop",
        "description": "Request cancellation of a running HostExec Python job and its child process tree.",
        "inputSchema": {"type": "object", "properties": {"job_id": {"type": "string", "pattern": "^[0-9a-fA-F]{32}$"}}, "required": ["job_id"], "additionalProperties": False},
    },
]


def _call_tool(name: str, args: Any) -> dict[str, Any]:
    if not isinstance(args, dict):
        raise ValueError("Tool arguments must be an object.")
    allowed = {tool["name"] for tool in TOOL_DEFS}
    if name not in allowed:
        raise ValueError(f"Unknown tool: {name}")
    if name == "host_capabilities":
        return _backend({"op": "capabilities"})
    if name == "host_python_submit":
        required = {"runtime", "share", "cwd", "script"}
        if not required.issubset(args) or set(args) - (required | {"args", "wait_ms"}):
            raise ValueError("Provide runtime, share, cwd, script, and only optional args/wait_ms.")
        if args["runtime"] not in ("python312", "python313") or args["share"] not in SHARES:
            raise ValueError("Runtime or share is outside the exposed allowlist.")
        argv = args.get("args", [])
        if not isinstance(argv, list) or len(argv) > 64 or not all(isinstance(item, str) and len(item) <= 4096 for item in argv):
            raise ValueError("args must be an array of at most 64 strings, each at most 4096 characters.")
        wait_ms = args.get("wait_ms", 0)
        if isinstance(wait_ms, bool) or not isinstance(wait_ms, int) or not 0 <= wait_ms <= MAX_TOOL_WAIT_MS:
            raise ValueError(f"wait_ms must be an integer from 0 through {MAX_TOOL_WAIT_MS}.")
        for field in ("cwd", "script"):
            if not isinstance(args[field], str) or not args[field] or len(args[field]) > 4096:
                raise ValueError(f"{field} must be a non-empty relative share path of at most 4096 characters.")
        return _submit_python(args)
    if name == "host_software_submit":
        required = {"profile", "share", "cwd"}
        if not required.issubset(args):
            raise ValueError("Provide profile, share, and cwd, plus only profile-specific inputs.")
        return _submit_software(args)
    if name == "host_abaqus_odb_read":
        return _read_odb(args)
    if name == "host_gpu_query":
        if args:
            raise ValueError("This fixed query takes no arguments.")
        return _fixed_query("gpu_query", "Z", ".")
    if name == "host_git_status":
        if args:
            raise ValueError("This fixed query takes no arguments.")
        return _fixed_query("git_status", "Q", ".")
    if name == "host_app_versions":
        if args:
            raise ValueError("This fixed query takes no arguments.")
        return _backend({"op": "application_versions"})
    if name == "host_matlab_smoke":
        if args:
            raise ValueError("This fixed application smoke test takes no arguments.")
        return _fixed_app_smoke("matlab_smoke")
    if name == "host_abaqus_odb_smoke":
        if args:
            raise ValueError("This fixed application smoke test takes no arguments.")
        return _fixed_app_smoke("abaqus_odb_smoke")
    if name == "host_job_status":
        job_id = args.get("job_id")
        if set(args) != {"job_id"} or not isinstance(job_id, str) or len(job_id) != 32 or any(c not in "0123456789abcdefABCDEF" for c in job_id):
            raise ValueError("job_id must be a 32-character hexadecimal job ID.")
        return _backend({"op": "status", "job_id": job_id})
    if name == "host_job_tail":
        job_id, stream = args.get("job_id"), args.get("stream")
        if set(args) != {"job_id", "stream"} or not isinstance(job_id, str) or len(job_id) != 32 or any(c not in "0123456789abcdefABCDEF" for c in job_id) or stream not in ("stdout", "stderr"):
            raise ValueError("Provide a 32-character hexadecimal job_id and stdout/stderr stream.")
        return _backend({"op": "tail", "job_id": job_id, "stream": stream})
    job_id = args.get("job_id")
    if set(args) != {"job_id"} or not isinstance(job_id, str) or len(job_id) != 32 or any(c not in "0123456789abcdefABCDEF" for c in job_id):
        raise ValueError("job_id must be a 32-character hexadecimal job ID.")
    return _backend({"op": "stop", "job_id": job_id})


def _tool_result(value: Any, is_error: bool = False) -> dict[str, Any]:
    text = json.dumps(value, ensure_ascii=False, indent=2)
    return {"content": [{"type": "text", "text": text}], "structuredContent": value if isinstance(value, dict) else {"value": value}, "isError": is_error}


def _dispatch(message: dict[str, Any]) -> dict[str, Any] | None:
    method = message.get("method")
    msg_id = message.get("id")
    params = message.get("params") or {}
    if method == "notifications/initialized" or method == "notifications/cancelled":
        return None
    if method == "initialize":
        requested = params.get("protocolVersion", PROTOCOL_VERSION)
        supported = ("2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05")
        version = requested if requested in supported else PROTOCOL_VERSION
        return {"jsonrpc": "2.0", "id": msg_id, "result": {
            "protocolVersion": version,
            "capabilities": {"tools": {"listChanged": False}},
            "serverInfo": SERVER_INFO,
            "instructions": "Restricted host tools only. No general shell, network forwarding, or arbitrary executable selection is exposed.",
        }}
    if method == "ping":
        return {"jsonrpc": "2.0", "id": msg_id, "result": {}}
    if method in ("tools/list", "tools/listChanged"):
        return {"jsonrpc": "2.0", "id": msg_id, "result": {"tools": TOOL_DEFS}}
    if method == "tools/call":
        try:
            result = _call_tool(str(params.get("name", "")), params.get("arguments", {}))
            return {"jsonrpc": "2.0", "id": msg_id, "result": _tool_result(result)}
        except Exception as exc:
            _log(f"tool call failed: {type(exc).__name__}: {exc}")
            return {"jsonrpc": "2.0", "id": msg_id, "result": _tool_result({"error": str(exc)}, True)}
    if method == "server/discover":
        return {"jsonrpc": "2.0", "id": msg_id, "result": {"protocolVersion": "2026-07-28", "serverInfo": SERVER_INFO, "capabilities": {"tools": {}}, "instructions": "Restricted host tools only."}}
    if msg_id is None:
        return None
    return {"jsonrpc": "2.0", "id": msg_id, "error": {"code": -32601, "message": f"Method not found: {method}"}}


def main() -> int:
    for raw in sys.stdin.buffer:
        if len(raw) > MAX_MESSAGE_BYTES:
            _write({"jsonrpc": "2.0", "id": None, "error": {"code": -32700, "message": "Message exceeds 1 MiB."}})
            continue
        try:
            message = json.loads(raw.decode("utf-8"))
            if not isinstance(message, dict) or message.get("jsonrpc") != "2.0":
                raise ValueError("Expected a JSON-RPC 2.0 object.")
            response = _dispatch(message)
            if response is not None:
                _write(response)
        except Exception as exc:
            _log(f"invalid MCP message: {type(exc).__name__}: {exc}")
            _write({"jsonrpc": "2.0", "id": None, "error": {"code": -32700, "message": "Invalid JSON-RPC message."}})
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
