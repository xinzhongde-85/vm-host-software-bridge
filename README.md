# claude-hostexec（草稿）

让运行在 VMware 虚拟机里的 Claude，调用 Windows 宿主机上已安装的软件（Abaqus、COMSOL、Python 等）。

> **使用前先读 [SECURITY.md](SECURITY.md)。** 脚本类 profile 允许虚拟机在宿主机上执行任意代码（非管理员权限）。

## 结构

```text
虚拟机：Claude
  └─ guest/claude_hostexec_mcp.py（stdio MCP）
       └─ SSH（专用 Ed25519 密钥，固定宿主指纹）
宿主机：非管理员账户 ClaudeHostExec
  └─ ForceCommand → host/HostExec.ps1（只接受一行 JSON）
       └─ host/HostExecNative.cs 启动后台进程
文件交换：SMB 共享盘
```

| 路径 | 内容 |
|---|---|
| `guest/` | MCP 适配器、命令行调用脚本 |
| `host/` | 分发器、进程启动器、ODB 读取脚本、配置模板 |
| `skill/` | 给 Claude 的使用说明 |
| `docs/SETUP.md` | 手动部署步骤 |
| `docs/AGENT_GUIDE.md` | Agent 调用约定、实现链路和验收方法 |
| `tests/` | 离线 MCP 协议与参数约束检查 |

## 一次任务

1. Claude 把输入文件写到可写共享盘。
2. `host_software_submit` 提交 profile 名和相对路径，返回 `job_id`。
3. `host_job_status` / `host_job_tail` 查询状态和日志。
4. Claude 从共享盘读取结果。

## 验证情况

下列结果来自原始环境（改成配置文件**之前**的代码）：

- Abaqus 2024 Standard：求解、ODB 读取、悬臂梁算例与梁理论吻合。
- COMSOL 6.4 批处理：pointsource 模型求解成功。

**本仓库里参数化后的版本尚未部署和运行过。**

离线检查可用 `python tests/test_claude_hostexec_mcp.py guest/claude_hostexec_mcp.py` 运行；目前只随仓库提供，发布前应在目标 Python 版本执行并记录结果。

部署和验收状态详见 [docs/VERIFICATION.md](docs/VERIFICATION.md)。

## 已知问题

- COMSOL 求解出错时退出码仍可能是 0。要同时检查 `<输出名>.mph.status`、日志和输出文件。
- COMSOL 中文日志经 `host_job_tail` 返回时会显示为 `?`，请直接读共享盘上的日志文件。
- 最多 2 个并发任务、64 条保留记录；记录满后需宿主管理员清理。
- `host_odb_read.py` 需放在工作区共享的 `scripts/` 目录下。
- 共享盘符有约定：`Z` 是工作区，`Q` 是 Git 工作树，可写盘固定为 `Q L M Z`。

## 许可证

当前版本采用 MIT License，详见 [LICENSE](LICENSE)。此前公开的 Apache 2.0 版本仍按该版本附带的许可证提供。本项目不包含任何商业软件文件，Abaqus、COMSOL、MATLAB 需自行取得授权。
