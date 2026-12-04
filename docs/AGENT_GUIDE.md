# Agent 使用与验收指南

本文给 Claude Code 等 Agent 说明 HostExec 的工作链路、调用边界和验收方式。部署前也要读 [SECURITY.md](../SECURITY.md) 与 [SETUP.md](SETUP.md)。

## 目标和工作链路

让虚拟机里的 Agent 准备输入文件，通过已配置的 MCP 工具提交一个已登记的宿主软件任务；宿主机使用该软件和许可证运行，输出直接写回共享盘，Agent 再从共享盘读取结果。

```text
Agent（来宾）
  ├─ 在 Q/L/M/Z 可写共享盘准备输入和脚本
  └─ 调用 guest/claude_hostexec_mcp.py 暴露的 MCP 工具
       └─ 固定 OpenSSH：专用密钥 + 固定 known_hosts 指纹
            └─ 宿主 sshd：公钥账户 + ForceCommand
                 └─ host/HostExec.ps1：验证请求、profile 与共享盘相对路径
                      └─ 已登记的软件 profile / 固定工具
                           └─ 结果和日志写回同一个共享盘
Agent（来宾）从共享盘读取结果并核验
```

大文件通过共享盘传输，不放进 MCP 消息。SSH 只传有限的任务请求、状态和有上限的日志。

## 文件地图

| 位置 | 用途 |
|---|---|
| `guest/claude_hostexec_mcp.py` | 来宾 MCP stdio 服务；检查参数并经固定 SSH 请求宿主 |
| `guest/Invoke-ClaudeHostExec.ps1` | 供来宾命令行使用的调用入口 |
| `host/HostExec.ps1` | 宿主受限请求分发器和任务生命周期管理 |
| `host/HostExecNative.cs` | 宿主原生进程启动与任务控制实现 |
| `host/host_odb_read.py` | Abaqus Python 的固定只读 ODB 摘要读取器 |
| `host/*.example.json` | 需要按本机情况复制并填写的配置模板；真实配置不要提交 |
| `skill/SKILL.md` | Agent 可直接读取的宿主软件调用约定 |
| `docs/SETUP.md` | 宿主、来宾安装和配置步骤 |
| `docs/VERIFICATION.md` | 已有证据、未完成验证和发布验收清单 |
| `tests/test_claude_hostexec_mcp.py` | 离线 MCP 协议和参数检查 |

## Agent 调用规则

1. 先调用 `host_capabilities`，以当前宿主返回为准，确认 profile、可写共享盘、并发数和日志限制。
2. 先在 Q/L/M/Z 中建立独立任务目录，输入文件、脚本、结果与日志都使用该目录。不要覆盖已有验收结果。
3. 只提交已登记的 profile。配置模板示例包括 Python 3.12/3.13、PowerShell 5.1、Node、FFmpeg、Abaqus Standard/Explicit/Python 和 COMSOL batch。
4. 参数中的工作目录、脚本和输入路径按 MCP 工具说明使用共享盘相对路径。Abaqus ODB 专用读取工具只收任务目录、ODB 文件名和可选 INP 文件名；不要把共享根相对路径重复拼到任务目录里。
5. 提交后保存返回的 `job_id`。用同一个 ID 调用 `host_job_status` 轮询；需要日志时分别用 `host_job_tail` 读取 stdout 和 stderr；只有确实要中止自己提交的任务时才调用 `host_job_stop`。
6. 完成状态只是进程结束。还要核对退出码、日志和共享盘产物；读取摘要、文件大小或哈希来确认结果真实写出。
7. 不要把大型输入或输出编码塞进 MCP 请求。让任务在共享盘读写，MCP 只传路径、参数、job ID 和小型状态。
8. 一次验收只提交一次。失败时保留 job ID、两路日志和任务目录，先定位原因再决定是否重跑。

## 已知实现边界

- profile 的可执行程序由宿主受保护配置选择，MCP 不提供任意 exe 路径、通用 shell 或管理员命令接口。
- 脚本 profile 会运行 Agent 放在共享盘中的脚本，身份是宿主的非管理员 `ClaudeHostExec` 用户。它能访问这个账户自身可访问的文件和服务，因此脚本任务属于对该账户的代码执行授权。
- 这些通用宿主软件 profile 不运行在 AppContainer 中。AppContainer 的网络隔离只适用于对应的旧固定工具/任务；不能把该限制套用到软件 profile。
- 宿主任务通常允许本地子网访问，Internet 出站策略由宿主侧规则控制。不要绕开或改写既有网络策略。
- 软件路径、许可证环境、共享根目录和允许 profile 必须由宿主管理员在真实配置中明确登记。示例配置仅供改写，不是可直接部署配置。
- Abaqus 求解与 ODB 摘要读取是两个步骤：先用 `abaqus_standard` 求解，再调用固定的 `host_abaqus_odb_read`。ODB 和摘要保留在共享盘。
- COMSOL 有些失败可能仍返回退出码 0。验收还要查看 COMSOL 日志、状态文件和非空输出 MPH。

## 端到端验收

每种应用都用新建目录和小型、可复现的输入开始；确认目标目录为空，再放入输入文件。不要以版本查询代替真实运行。

### 通用任务

- `host_capabilities` 返回的 profile 与配置一致。
- 提交返回有效 `job_id`；状态最终结束，记录退出码。
- 分别读取 stdout/stderr，确认无日志截断，错误信息有记录。
- 在共享盘检查预期产物存在、非空，并执行需要的摘要或哈希核对。
- 如需验停止功能，单独提交一个可控长任务，在状态为 running 时停止，并确认终态 stopped。

### Abaqus Standard + ODB

1. 在共享盘新目录写入一个小型 INP，并在提交前记录 SHA-256。
2. 用 `host_software_submit` 选择 `abaqus_standard`，指定共享盘、任务目录、INP 文件和 CPU 数。
3. 查询同一 `job_id`，检查终态、退出码及 Abaqus 日志；确认许可证检出记录和 ODB 文件生成。
4. 调用固定工具 `host_abaqus_odb_read` 读取该 ODB。检查其摘要 JSON 的 INP 哈希、step、frame 数和末帧字段。
5. 从来宾直接读取共享盘上的摘要文件，并将哈希与提交前的输入哈希比较。

通过标准：求解与 ODB 读取都退出成功；ODB 和摘要非空；输入哈希一致；日志没有未处理错误。若需验证物理正确性，还要与解析解、基准算例或网格收敛结果另行比较。

### COMSOL batch

用 `comsol64_batch` 提交小型完整模型。通过标准同时要求退出码成功、COMSOL 日志无求解错误、状态文件不是 Error、生成的 MPH 存在且非空。只看到 exit code 0 不算通过。

### Python、MATLAB、Node、FFmpeg、CUDA/PyTorch

选择已经登记且适合该运行环境的 profile。用最小任务验证运行时启动、实际运算和结果写盘；GPU 任务额外记录设备名称、计算结果和日志。不能只以版本信息或启动进程成功作为运行验收。

## 当前发布状态

历史原机曾完成 Abaqus 求解加 ODB 摘要回传、COMSOL pointsource 求解，以及 Python 任务状态/日志/停止和 AppContainer 断网冒烟。这些是原机器配置下的证据。

本候选仓库的配置已参数化；它尚未在干净宿主/来宾上依照 SETUP 从头安装，也没有用仓库内这份参数化代码重新完成应用端到端验收。发布时按实际复测更新 [VERIFICATION.md](VERIFICATION.md)，把每项标成 PASS、FAIL 或 NOT RUN，附上日期、配置版本、输入哈希、job ID 和结果文件路径。
