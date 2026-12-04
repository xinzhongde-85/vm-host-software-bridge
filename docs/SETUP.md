# 部署步骤（草稿，未按此文档从零验证过）

地址示例使用文档保留网段：宿主 `192.0.2.1`，虚拟机 `192.0.2.2`。请换成你的 VMnet 地址。

需要：宿主和虚拟机都是 Windows；宿主装 PowerShell 7、Python 3.12、OpenSSH Server。

## 宿主（管理员）

1. 创建本地非管理员账户 `ClaudeHostExec`，使用随机强密码。
2. 创建 `C:\ProgramData\ClaudeHostExec\{bin,config,jobs}`，关闭继承。SYSTEM 和管理员完全控制；该账户对 `bin` 读取执行、`config` 读取、`jobs` 修改。
3. 把 `host/HostExec.ps1`、`host/HostExecNative.cs` 复制到 `bin`。把两个 `*.example.json` 改名为 `hostexec.config.json`、`host_software_profiles.json`，按本机修改后也放到 `bin`。
4. 新建 `bin\ssh-entry.cmd`：

   ```bat
   @echo off
   "C:\Program Files\PowerShell\7\pwsh.exe" -NoLogo -NoProfile -NonInteractive -File "C:\ProgramData\ClaudeHostExec\bin\HostExec.ps1"
   ```

5. 给该账户授予各共享目录权限（可写盘给修改，其余只读执行）和软件运行时的读取执行权限。
6. 为这些目录建立 SMB 共享，虚拟机按盘符映射。
7. 配置 `C:\ProgramData\ssh\sshd_config`：

   ```text
   Port 2222
   ListenAddress 192.0.2.1
   PubkeyAuthentication yes
   PasswordAuthentication no
   KbdInteractiveAuthentication no
   AuthenticationMethods publickey
   AllowUsers ClaudeHostExec@192.0.2.2
   AuthorizedKeysFile C:/ProgramData/ssh/claude_host_exec_authorized_keys
   AllowAgentForwarding no
   AllowTcpForwarding no
   X11Forwarding no
   PermitTunnel no
   PermitTTY no
   PermitUserRC no
   MaxSessions 1
   ForceCommand C:/ProgramData/ClaudeHostExec/bin/ssh-entry.cmd
   ```

   `ForceCommand` 写在全局位置。用 `sshd -t` 检查配置。
8. 防火墙：禁用默认的 22 端口入站规则；只允许虚拟机地址访问宿主 2222。
9. 阻止该账户访问 Internet：

   ```powershell
   $sid = (Get-LocalUser ClaudeHostExec).SID.Value
   New-NetFirewallRule -Name ClaudeHostExec-Software-No-Internet -DisplayName 'ClaudeHostExec: block Internet' -Direction Outbound -Action Block -RemoteAddress Internet -LocalUser "D:(A;;CC;;;$sid)" -Profile Any
   ```

10. 把 `host/host_odb_read.py` 放到工作区共享的 `scripts\` 下。

## 虚拟机

1. 生成专用密钥：`ssh-keygen -t ed25519 -f $env:USERPROFILE\.ssh\claude-hostexec-ed25519`。公钥写入宿主的 `claude_host_exec_authorized_keys`，私钥不离开虚拟机。
2. 从宿主直接取得主机公钥，写入来宾用户本地 `%USERPROFILE%\.ssh\claude-hostexec_known_hosts`。也可用 `HOSTEXEC_KNOWN_HOSTS` 指定其他来宾本地路径，避免宿主任务改写它。
3. 在 Claude 配置里注册 MCP：

   ```json
   {
     "mcpServers": {
       "claude_hostexec": {
         "command": "C:\\Python312\\python.exe",
         "args": ["C:\\claude-hostexec\\guest\\claude_hostexec_mcp.py"],
         "env": {
           "HOSTEXEC_HOST": "192.0.2.1",
           "HOSTEXEC_PORT": "2222",
           "HOSTEXEC_USER": "ClaudeHostExec",
           "HOSTEXEC_KEY": "C:\\Users\\<guest-user>\\.ssh\\claude-hostexec-ed25519",
           "HOSTEXEC_KNOWN_HOSTS": "C:\\Users\\<guest-user>\\.ssh\\claude-hostexec_known_hosts"
         }
       }
     }
   }
   ```

4. 把 `skill/SKILL.md` 放到 `%USERPROFILE%\.claude\skills\host-software\`。
5. 重启 Claude，调用 `host_capabilities` 验证。
