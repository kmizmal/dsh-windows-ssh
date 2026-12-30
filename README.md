# dsh-windows-ssh

`dsh-windows-ssh` 让 DeepSeek Harness（DSH）通过 OpenSSH 在 Windows 上运行 PowerShell 7 和 Python、读写文件并管理后台任务。所有工具都需要 DSH 智能体会话，Windows 端不用安装额外的代理程序。

| 在哪里操作 | 需要准备什么 |
| --- | --- |
| 目标 Windows 电脑 | PowerShell 7（`pwsh`）、OpenSSH Server（`sshd`）和允许登录的 Windows 账号。只有 `windows_py` 需要 Python。 |
| 运行 DSH 的主机 | Node.js 24 或更高版本、DSH、OpenSSH 客户端（`ssh`）以及可用于非交互登录的密钥。 |

> 这里要启用的是 **OpenSSH Server**，不是 OpenSSL。插件安装时不会运行启用脚本，也不会修改 SSH 或 frp 配置。

## 1. 在 Windows 上启用 OpenSSH Server

### 方式一：运行脚本

将 [启用脚本](scripts/enable-openssh.ps1) 随仓库复制到目标 Windows。在仓库根目录打开**管理员 PowerShell 7**。还没有 `pwsh` 时，先按[微软的安装说明](https://learn.microsoft.com/zh-cn/powershell/scripting/install/installing-powershell-on-windows)安装，并确保登录账号能从 `PATH` 找到它。

**下面两组命令二选一。** 脚本会按需安装 OpenSSH Server，检查防火墙，设置 `sshd` 开机自启并启动服务。Windows 安装组件时可能自动启用允许所有来源的 `OpenSSH-Server-In-TCP`。如果要限定来源，**直接选 A，不要先运行 B**。

**A. 允许指定的局域网主机直连。** 将 `192.168.1.42` 换成发起连接的 DSH 主机地址，不是目标 Windows 的地址。第一行只预览计划，第二行才执行。

```powershell
.\scripts\enable-openssh.ps1 -AllowFrom 192.168.1.42 -WhatIf
.\scripts\enable-openssh.ps1 -AllowFrom 192.168.1.42
```

- `-AllowFrom` 只接受一个内网 IPv4 地址（`10.0.0.0/8`、`172.16.0.0/12` 或 `192.168.0.0/16` 内的单个地址），不接受网段或 `Any`。新规则 `DSH-OpenSSH-Private` 只在**专用网络**上允许该地址访问 `sshd` 的 TCP 22。
- **新增规则不能抵消已有放行。** 如果发现可能允许其他来源或网络访问 SSH 的规则，或者同名规则不匹配，脚本会在添加规则和启动服务前报错。组件可能已经安装；已运行的服务不会被停止。请在 Windows 本机打开 `wf.msc`，按报错中的规则名检查入站规则的作用域和配置文件，确认不会中断现有访问后再手动调整，随后重跑 A。
- 检查只针对本机 Windows 防火墙的常见 SSH 规则，不保证实际网络隔离。请同时核实网络类型、组策略和中转配置。要撤销脚本新增的规则，先确认它确实由本次运行创建，再执行 `Remove-NetFirewallRule -Name 'DSH-OpenSSH-Private'`。

**B. 不主动添加防火墙规则。** 适用于已有合适规则或只使用本机转发的场景。脚本会提示检测到的系统和插件规则，但不会阻止已有规则生效。使用中转并不意味着局域网不能直连，请先确认放行范围。

```powershell
.\scripts\enable-openssh.ps1 -WhatIf
.\scripts\enable-openssh.ps1
```

两种方式都可重复运行。`-WhatIf` 只预览计划，不检查实际防火墙冲突。若 Windows 要求重启，重启后再次执行原命令。脚本不会添加登录密钥、改写 `sshd_config`、改变默认 Shell 或配置端口转发。

### 方式二：手动启用

在 Windows **设置 → 可选功能** 中添加 **OpenSSH 服务器**，或在管理员 PowerShell 中执行：

```powershell
Get-WindowsCapability -Online -Name 'OpenSSH.Server~~~~0.0.1.0'
# 仅当 State 为 NotPresent 时执行下一行；RestartNeeded 为 True 时先重启
Add-WindowsCapability -Online -Name 'OpenSSH.Server~~~~0.0.1.0'

Set-Service -Name sshd -StartupType Automatic
Start-Service -Name sshd
```

### 只读自检（启用前后均可运行）

在**目标 Windows** 的 PowerShell 7 中运行[自检脚本](scripts/check-openssh.ps1)。不安装组件、不修改服务或防火墙、不读取密钥，也不发起 SSH 连接。

```powershell
.\scripts\check-openssh.ps1               # 默认检查本机 TCP 22
.\scripts\check-openssh.ps1 -Port 2222    # 如果 sshd 改为监听 2222
.\scripts\check-openssh.ps1 -Json         # 输出 JSON，便于自动化处理
$LASTEXITCODE
```

`-Port` 指 **Windows 上 sshd 的实际监听端口**（1–65535），不是 DSH 主机的中转端口。脚本检查当前用户能否找到 `pwsh.exe`、`sshd` 服务和启动类型、监听进程是否属于该服务，以及可能匹配的防火墙入站规则。仅回环监听适合本机转发，但不能用于局域网直连。

| 退出码 | 含义 | 下一步 |
| --- | --- | --- |
| `0` | 本机检查通过 | 继续第 2 步验证登录和远端 `PATH`，本机结果不代表网络可达。 |
| `1` | 有明确故障，如服务未运行、端口未监听或由其他进程占用 | 先按对应项的建议排查，再复查。故障优先于下面两类提示。 |
| `2` | 需核对，或因权限、模块等原因无法判断 | 结合转发方式检查规则和网络类型；查询失败不等于组件缺失。 |

`-Json` 返回 `port` 和 `checks` 数组，每项含 `id`、`status`（`ok`、`fail`、`warn` 或 `unknown`）、`message` 和 `hint`。防火墙结果仅列候选规则，不计算最终生效策略；遇到阻止规则、未找到匹配规则或放行范围超出专用网络单个私网 IPv4 时会提示核对。分享报告前请隐去路径、地址和规则名。

如需手动核对默认端口和常见规则：

```powershell
Get-Command pwsh.exe
Get-Service sshd | Select-Object Status, StartType
Get-NetTCPConnection -State Listen -LocalPort 22
Get-NetFirewallRule -Name 'OpenSSH-Server-In-TCP', 'DSH-OpenSSH-Private' -ErrorAction SilentlyContinue |
    Get-NetFirewallAddressFilter | Select-Object RemoteAddress
```

预期服务为 `Running`、启动类型为 `Automatic`。如果自定义了监听端口，请按实际端口检查并单独配置防火墙，不要用上面固定放行 22 的参数。详见[微软 OpenSSH 安装指南](https://learn.microsoft.com/zh-cn/windows-server/administration/openssh/openssh_install_firstuse)。

## 2. 配置密钥并从 DSH 主机验证

1. 在 **DSH 主机**上为运行 DSH 的账号准备 SSH 密钥对。可以用已有密钥，或运行 `ssh-keygen -t ed25519` 新建，注意不要覆盖已有文件。**私钥留在 DSH 主机上，只把公钥发送到 Windows。**
2. 在 **Windows** 上把公钥作为独立一行追加到目标账号的授权文件。默认配置下，普通用户用 `%USERPROFILE%\.ssh\authorized_keys`；管理员组成员用 `%ProgramData%\ssh\administrators_authorized_keys`，后者只应允许 `SYSTEM` 和管理员组访问。参见[Windows 公钥与文件权限说明](https://learn.microsoft.com/zh-cn/windows-server/administration/openssh/openssh_keymanagement)。
3. 在 **Windows** 本机核对主机公钥指纹，例如 `ssh-keygen -lf "$env:ProgramData\ssh\ssh_host_ed25519_key.pub"`。若客户端显示其他类型，核对相应类型的主机公钥。
4. 用**运行 DSH 的同一系统账号**从客户端连接。下面以目标 Windows 为 `192.168.1.50`、用户为 `winuser` 为例，请替换地址、账号、端口和私钥路径。首次交互连接时，指纹一致才确认。

```sh
ssh -p 22 -i ~/.ssh/id_ed25519 winuser@192.168.1.50 pwsh -NoProfile -Version
ssh -T -o BatchMode=yes -o StrictHostKeyChecking=yes -p 22 -i ~/.ssh/id_ed25519 winuser@192.168.1.50 pwsh -NoProfile -Version
```

第二条命令应在**不提示输入密码**的情况下输出 PowerShell 7 版本。插件同样启用 `BatchMode=yes` 和 `StrictHostKeyChecking=yes`。带口令的私钥须先在 DSH 可访问的 SSH 代理中解锁。若使用中转，两条命令都要改用同一个中转地址和端口，以便将正确的端点写入 `known_hosts`。

## 3. 安装并配置插件

可在 DSH 的「插件 → 添加插件」中选择本地仓库目录。使用 CLI 时，以下命令以 `web` 配置为例：

```sh
dsh plugin --profile web add github:kmizmal/dsh-windows-ssh
```

安装后按 DSH 的提示应用变更；若提示需要重启，重启对应的配置环境。在插件设置中找到 `windows-ssh`（由 [组合包入口](cordis.patch.yml) 注册）。

**局域网直连**时，`host` 填目标 Windows 的地址，`user` 填实际登录账号，`port` 通常为 `22`。**使用 frp 中转**时，默认连接 DSH 主机的 `127.0.0.1:20022`，它必须已转发至 Windows 的 SSH 服务；`20022` 不是 Windows 的默认监听端口。默认用户名为 `zmal`，请按实际情况更改。

以下是**插件配置字段**示例，不是完整的 DSH 配置文件。`identityFile` 是 **DSH 主机上的私钥路径**，不是 Windows 的公钥路径。

```yaml
host: 192.168.1.50
user: winuser
port: 22
identityFile: /home/dsh/.ssh/id_ed25519
approvalMode: session
```

| 配置项 | 默认值 | 作用 |
| --- | --- | --- |
| `enabled` / `sshBinary` | `true` / `ssh` | 插件开关和客户端可执行程序 |
| `connectTimeoutSeconds` | `10` | SSH 连接超时，单位为秒 |
| `timeoutMs` / `maxTimeoutMs` | `30000` / `600000` | 默认执行超时和可指定的超时上限，单位为毫秒 |
| `maxReadBytes` / `maxOutputBytes` | `262144` / `1048576` | 单次文本读取上限、标准输出与错误输出共享的字节上限 |
| `maxTransferBytes` | `16777216` | 单个文件传输上限，默认 16 MiB |
| `maxJobsPerSession` / `maxSessions` | `16` / `128` | 每个会话的任务上限和会话数上限 |
| `approvalMode` | `session` | 按会话分类授权；改为 `call` 可逐次确认 |
| `pythonCandidates` | `["py -3.14", "py -3", "python", "python3"]` | 依次尝试解释器，使用首个能输出 `Python <版本>` 的命令，跳过不可用的商店别名 |

配置完成后，在 DSH 新会话中请求 **“调用 `windows_status`，返回主机名和 PowerShell 版本”**，确认连到了预期主机。

## 工具与审批

| 工具 | 用途 |
| --- | --- |
| `windows_status` | 检查连接、主机名和 PowerShell 版本。 |
| `windows_exec` | 运行 PowerShell 脚本，可指定工作目录和后台执行。 |
| `windows_py` | 运行 Python，可后台执行。源码通过标准输入传输，避开命令行长度限制，原样返回标准输出和错误输出。 |
| `windows_read` | 在字节上限内读取文本文件。 |
| `windows_readlines` | 分页读取大文件。`offset` 从第 1 行开始，`column` 从第 0 个 Unicode 标量开始；用 `nextOffset`、`nextColumn` 续读，可带 `expectedVersion` 检测变更。 |
| `windows_write` | 创建文本文件，自动创建缺少的父目录；覆盖已有文件须明确设置 `overwrite: true`。 |
| `windows_replace` | 按字面量替换，须提供读取时的 `expectedVersion`；多处匹配时需明确提供 `all` 和 `expectedCount`。 |
| `windows_upload` | 读取会话文件系统允许访问的本地文件，在 Windows 暂存并校验 SHA-256 后发布。 |
| `windows_download` | 通过独立的二进制通道传输，校验长度和 SHA-256 后在远端写入，返回结果路径而非文件内容。4 字节长度头标识元数据大小，文件本身不进入 JSON，受 `maxTransferBytes` 限制。 |
| `windows_job` | 用 `list`、`get`、`cancel` 管理本会话的后台任务。取消本地 SSH **不保证**远端进程已经停止。 |

默认按会话分两类授权：`windows_exec` 和 `windows_py` 共用执行授权（`exec`）；写入、替换、上传、下载和取消任务共用变更授权（`mutate`）。两类互不替代。状态查询、读取和查看任务不要求插件额外确认。缺少智能体会话时拒绝调用。

只有通过宿主审批并实际进入工具执行阶段才会记录授权。授权只保留在当前插件实例的内存中，不跨会话，重启即失效。若宿主策略为 `approval: "never"`，插件不弹出确认，也不会新增授权记录。

## 中文编码与常见问题

PowerShell 与 Python 通道共用 `pwsh -NoLogo -NoProfile -NonInteractive -EncodedCommand`，命令按 UTF-16LE 编码，输出按 UTF-8 解码。调用者无需再包装命令。文件操作通过编码后的数据传递路径，不直接把路径拼进脚本。

- **中文乱码**：插件将 `[Console]::OutputEncoding` 和 `$OutputEncoding` 设为 UTF-8。系统 OEM 代码页另存于 `$env:DSH_OEMCP`，仅供处理旧工具输出时使用，不要把整个通道改成 GBK。Python 还会设置 `PYTHONUTF8=1` 和 `PYTHONIOENCODING=utf-8`。
- **错误流出现 CLIXML**：脚本会关闭进度输出，将成功流设为纯文本，并保留 `$ErrorActionPreference`。需要纯文本错误时可在命令后加 `2>&1 | Out-String`。详见 [Windows 命令执行指南](docs/windows-exec-guide.md)。
- **`Host key verification failed`**：核实实际连接地址、端口和运行 DSH 的账号。若指纹变化，先向管理员确认，不要关闭主机密钥检查。
- **`Permission denied (publickey)`**：按第 2 步检查公钥位置、文件权限和客户端私钥，尤其注意管理员组账号。
- **找不到 `pwsh` 或 `PYTHON_NOT_FOUND`**：从 SSH 会话检查登录账号的 `PATH`。后者表示没有找到可用的 Python 解释器，可调整 `pythonCandidates`。

## 开发与验证

在仓库根目录运行 `npm test`。测试使用本地进程和模拟数据，不连接目标 Windows。部分用例需要 `pwsh`；OpenSSH 启用和自检测试只在 Windows 上运行，用模拟命令替代系统管理操作。请检查测试结果中的 `skipped`，不要只看退出码。

`@deepseek-ai/dsh-tools` 和 `@deepseek-ai/schemastery` 由宿主提供，在[包清单](package.json)中声明为可选同级依赖。直接用普通 Node.js 导入插件时可能找不到这两个包。运行真实宿主集成测试时，将 `DSH_HOST_MODULE_ROOT` 指向一套版本匹配的 DSH 依赖目录，其中需包含 Cordis、工具运行时、应用加载器和原生工具注册表。以 PowerShell 为例：

```powershell
$env:DSH_HOST_MODULE_ROOT = 'C:\path\to\dsh\node_modules'
npm run test:host
```

该测试通过模拟 SSH 传输检查工具注册、参数结构、会话隔离、审批和卸载，不会安装插件或改动 DSH 配置。
