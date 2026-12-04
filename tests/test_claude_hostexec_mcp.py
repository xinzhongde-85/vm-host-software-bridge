"""Offline contract tests for claude_hostexec_mcp.py (no SSH or host task)."""
from __future__ import annotations

import importlib.util
import json
import pathlib
import subprocess
import sys

server_path = pathlib.Path(sys.argv[1]).resolve()
source = server_path.read_text(encoding="utf-8")
compile(source, str(server_path), "exec")
spec = importlib.util.spec_from_file_location("claude_hostexec_mcp", server_path)
module = importlib.util.module_from_spec(spec)
assert spec.loader is not None
spec.loader.exec_module(module)

lines = [
    {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": {"name": "test", "version": "1"}}},
    {"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}},
    {"jsonrpc": "2.0", "method": "notifications/initialized", "params": {}},
    {"jsonrpc": "2.0", "id": 3, "method": "ping", "params": {}},
]
proc = subprocess.run(
    [sys.executable, str(server_path)],
    input="\n".join(json.dumps(item) for item in lines) + "\n",
    text=True, encoding="utf-8", stdout=subprocess.PIPE, stderr=subprocess.PIPE,
    timeout=5, check=False,
)
assert proc.returncode == 0, proc.stderr
responses = [json.loads(line) for line in proc.stdout.splitlines()]
assert len(responses) == 3, responses
assert responses[0]["result"]["serverInfo"]["name"] == "claude-hostexec"
assert len(responses[1]["result"]["tools"]) == 12
tool_names = {tool["name"] for tool in responses[1]["result"]["tools"]}
assert "host_software_submit" in tool_names
assert "host_abaqus_odb_read" in tool_names
assert responses[2]["id"] == 3 and responses[2]["result"] == {}

requests: list[dict] = []

def fake_ssh(request: dict) -> dict:
    requests.append(request)
    op = request["op"]
    if op == "capabilities":
        return {"ok": True, "protocol": "claude-hostexec-v1", "tools": ["python312", "python313", "git_status", "gpu_query", "app_versions", "matlab_smoke", "abaqus_odb_smoke"]}
    if op == "submit":
        return {"ok": True, "job_id": "a" * 32, "state": "completed", "exit_code": 0}
    if op == "status":
        return {"ok": True, "job_id": request["job_id"], "state": "completed", "exit_code": 0}
    if op == "tail":
        return {"ok": True, "job_id": request["job_id"], "stream": request["stream"], "tail": "safe-output", "truncated": False}
    return {"ok": True, "job_id": request.get("job_id"), "state": "stopped"}

module._ssh_request = fake_ssh
assert module._call_tool("host_capabilities", {})["protocol"] == "claude-hostexec-v1"
job = module._call_tool("host_python_submit", {"runtime": "python312", "share": "Q", "cwd": ".", "script": "scripts/probe.py", "args": ["--safe"], "wait_ms": 1000})
assert job["job_id"] == "a" * 32
assert requests[-1] == {"op": "submit", "tool": "python312", "share": "Q", "cwd": ".", "script": "scripts/probe.py", "args": ["--safe"], "wait_ms": 1000}
software_job = module._call_tool("host_software_submit", {
    "profile": "abaqus_standard", "share": "L", "cwd": "hostexec-e2e",
    "input_file": "smoke.inp", "odb_reader_script": "read_odb.py", "cpus": 2, "wait_ms": 1000,
})
assert software_job["job_id"] == "a" * 32
assert requests[-1] == {
    "op": "submit", "tool": "host_software", "profile": "abaqus_standard",
    "share": "L", "cwd": "hostexec-e2e", "wait_ms": 1000,
    "input_file": "smoke.inp", "odb_reader_script": "read_odb.py", "cpus": 2,
}
try:
    module._call_tool("host_software_submit", {"profile": "abaqus_standard", "share": "P", "cwd": ".", "input_file": "smoke.inp"})
except ValueError:
    pass
else:
    raise AssertionError("Read-only share accepted for a host software output job")
try:
    module._call_tool("host_software_submit", {"profile": "host_python312", "share": "Z", "cwd": ".", "script": "..\\outside.py", "exe": "C:\\Windows\\System32\\cmd.exe"})
except ValueError:
    pass
else:
    raise AssertionError("Arbitrary executable or unexpected fields were accepted")
comsol_job = module._call_tool("host_software_submit", {
    "profile": "comsol64_batch", "share": "Z", "cwd": "hostexec/comsol-smoke",
    "input_file": "hostexec/comsol-smoke/input.mph", "output_file": "hostexec/comsol-smoke/output.mph", "wait_ms": 1000,
})
assert comsol_job["job_id"] == "a" * 32
assert requests[-1] == {
    "op": "submit", "tool": "host_software", "profile": "comsol64_batch",
    "share": "Z", "cwd": "hostexec/comsol-smoke", "wait_ms": 1000,
    "input_file": "hostexec/comsol-smoke/input.mph", "output_file": "hostexec/comsol-smoke/output.mph",
}
try:
    module._call_tool("host_software_submit", {"profile": "comsol64_batch", "share": "Z", "cwd": "hostexec/comsol-smoke", "input_file": "input.mph", "output_file": "output.mph", "args": ["-run"]})
except ValueError:
    pass
else:
    raise AssertionError("Arbitrary COMSOL arguments were accepted")
odb_job = module._call_tool("host_abaqus_odb_read", {
    "cwd": "hostexec/e2e", "odb_file": "model.odb", "input_file": "model.inp", "wait_ms": 1000,
})
assert odb_job["job_id"] == "a" * 32
assert requests[-1] == {
    "op": "submit", "tool": "host_software", "profile": "abaqus_python",
    "share": "Z", "cwd": "hostexec/e2e", "wait_ms": 1000,
    "script": "scripts/host_odb_read.py", "args": ["model.odb", "model.inp"],
}
for bad_odb in ("../model.odb", "folder/model.odb", "C:\\model.odb"):
    try:
        module._call_tool("host_abaqus_odb_read", {"cwd": "hostexec/e2e", "odb_file": bad_odb})
    except ValueError:
        pass
    else:
        raise AssertionError("Non-basename ODB path was accepted")
try:
    module._call_tool("host_abaqus_odb_read", {"cwd": "../outside", "odb_file": "model.odb"})
except ValueError:
    pass
else:
    raise AssertionError("ODB working directory traversal was accepted")
gpu = module._call_tool("host_gpu_query", {})
assert gpu["stdout"] == "safe-output" and requests[-4] == {"op": "submit", "tool": "gpu_query", "share": "Z", "cwd": ".", "args": [], "wait_ms": 0}
git = module._call_tool("host_git_status", {})
assert git["stdout"] == "safe-output" and requests[-4]["tool"] == "git_status"
module._call_tool("host_job_stop", {"job_id": "b" * 32})
assert requests[-1] == {"op": "stop", "job_id": "b" * 32}
try:
    module._call_tool("host_git_status", {"args": ["push"]})
except ValueError:
    pass
else:
    raise AssertionError("Arbitrary Git args were accepted")
try:
    module._call_tool("host_python_submit", {"runtime": "powershell", "share": "Q", "cwd": ".", "script": "x.ps1"})
except ValueError:
    pass
else:
    raise AssertionError("Unapproved runtime was accepted")

app_reply = {"ok": True, "query": "fixed_local_file_metadata", "retained_job_record": False, "applications": [{"name": "matlab", "file_version": "25.2.0.2978516", "launched": False, "license_checked": False}]}
def fake_app_ssh(request: dict) -> dict:
    requests.append(request)
    if request.get("op") == "submit":
        return {"ok": True, "job_id": "a" * 32, "state": "running"}
    return app_reply

module._ssh_request = fake_app_ssh
app_versions = module._call_tool("host_app_versions", {})
assert app_versions["applications"][0]["file_version"] == "25.2.0.2978516"
assert app_versions["retained_job_record"] is False
assert requests[-1] == {"op": "application_versions"}
try:
    module._call_tool("host_app_versions", {"path": "C:/Windows/System32/calc.exe"})
except ValueError:
    pass
else:
    raise AssertionError("Arbitrary application path was accepted")

matlab_job = module._call_tool("host_matlab_smoke", {})
assert matlab_job["job_id"] == "a" * 32
assert requests[-1] == {"op": "submit", "tool": "matlab_smoke", "share": "Z", "cwd": "hostexec", "args": [], "wait_ms": 1000}
abaqus_job = module._call_tool("host_abaqus_odb_smoke", {})
assert abaqus_job["job_id"] == "a" * 32
assert requests[-1] == {"op": "submit", "tool": "abaqus_odb_smoke", "share": "Z", "cwd": "hostexec", "args": [], "wait_ms": 1000}
for name in ("host_matlab_smoke", "host_abaqus_odb_smoke"):
    try:
        module._call_tool(name, {"path": "C:/temp/user.inp"})
    except ValueError:
        pass
    else:
        raise AssertionError(f"Caller-controlled path accepted by {name}")

print("MCP_STDIO_HANDSHAKE=PASS")
print("MCP_TOOL_COUNT=12")
print("MCP_BACKEND_MAPPING=PASS")
print("MCP_FIXED_GIT_GPU=PASS")
print("MCP_ARGUMENT_GUARDS=PASS")
print("SSH_CALLS=MOCKED; NO HOST TASK SUBMITTED")
