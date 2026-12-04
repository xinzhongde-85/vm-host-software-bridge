---
name: host-software
description: Run registered host software profiles (Abaqus, COMSOL, Python, PowerShell, Node, FFmpeg) from the VM through the claude_hostexec MCP, using files on mapped shares.
---

# Host software

1. Call `host_capabilities` first. Only use profiles it lists.
2. Create a new task directory on a writable share (Q, L, M, Z). Never overwrite earlier results.
3. Call `host_software_submit` with `profile`, `share`, `cwd` and the profile's inputs. Paths are relative to the share root.
4. Keep the `job_id`. Poll `host_job_status`; read `host_job_tail`. Never resubmit a job whose outcome is unknown.
5. Check the exit code, the logs and the output files. A successful submit is not a successful run.

| profile | inputs |
|---|---|
| `host_python312`, `host_python313`, `node24`, `abaqus_python`, `powershell51` | `script`, optional `args` |
| `abaqus_standard`, `abaqus_explicit` | `input_file` (.inp), optional `odb_reader_script`, `cpus` |
| `comsol64_batch` | `input_file`, new `output_file` (both .mph) |
| `ffmpeg_legacy` | `input_file`, new `output_file` |

- `host_abaqus_odb_read`: read-only ODB summary (`cwd`, `odb_file`, optional `input_file`) on share Z.
- Abaqus output is named `claude_<first 12 chars of job_id>.odb`.
- COMSOL can exit 0 after an error: also check `<output>.mph.status`, the batch log, and that the output exists.
