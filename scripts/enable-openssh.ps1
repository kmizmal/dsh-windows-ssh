#Requires -Version 7.0
<#
.SYNOPSIS
在目标 Windows 上安装并启动 OpenSSH Server；不会修改登录密钥、sshd_config 或 frp。
.PARAMETER AllowFrom
可选。为一个可信的内网 IPv4 地址添加专用网络入站规则，不会收窄其他规则。
.EXAMPLE
.\scripts\enable-openssh.ps1 -WhatIf
.EXAMPLE
.\scripts\enable-openssh.ps1 -AllowFrom 192.168.1.42
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [ValidateNotNullOrEmpty()]
    [string] $AllowFrom
)
Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'
if (-not $IsWindows) { throw '请在目标 Windows 电脑上运行此脚本。' }

$ruleName = 'DSH-OpenSSH-Private'
$systemRule = 'OpenSSH-Server-In-TCP'
$action = '按需安装 OpenSSH Server，设置 sshd 自动启动并启动服务，检查防火墙'
if ($PSBoundParameters.ContainsKey('AllowFrom')) {
    # NetSecurity 也接受 Any、地址范围和子网。这里只允许规范形式的单个私网 IPv4。
    $ip = $null
    if (-not [ipaddress]::TryParse($AllowFrom, [ref]$ip) -or $ip.ToString() -ne $AllowFrom -or
        $AllowFrom -notmatch '^(10\.\d+|172\.(1[6-9]|2\d|3[01])|192\.168)\.\d+\.\d+$') {
        throw '-AllowFrom 只接受一个可信的内网 IPv4 地址，例如 192.168.1.42。'
    }
    $action += "；按需添加 $ruleName（仅专用网络，来源 $AllowFrom，sshd TCP 22）"
}
$pwsh = Get-Command -Name pwsh.exe -CommandType Application -ErrorAction Stop | Select-Object -First 1
Write-Output "PowerShell：$($pwsh.Source)；请确认 SSH 登录用户也能在 PATH 中找到 pwsh。"
if (-not $PSCmdlet.ShouldProcess('本机 Windows', $action)) { return }

try {
    $capability = Get-WindowsCapability -Online -Name 'OpenSSH.Server~~~~0.0.1.0'
} catch {
    throw "无法查询系统组件，请以管理员身份运行 PowerShell 7 并检查 DISM：$($_.Exception.Message)"
}
if (-not $capability) { throw '系统没有提供 OpenSSH Server 可选功能。' }
if ($capability.State -eq 'NotPresent') {
    Write-Warning "Windows 安装组件时可能自动启用 $systemRule，允许来自其他地址的连接。"
    $result = Add-WindowsCapability -Online -Name $capability.Name
    if ($result.RestartNeeded) { throw 'Windows 要求重启。请重启后重新运行脚本，继续配置 sshd。' }
} elseif ($capability.State -ne 'Installed') {
    throw "OpenSSH Server 当前状态为 $($capability.State)，请检查系统更新或重启后重试。"
}

# 只检查可能匹配 sshd 的入站允许规则，避免把其他程序的放行误当成 SSH 放行。
function Test-SshRule($Rule) {
    $ports = Get-NetFirewallPortFilter -AssociatedNetFirewallRule $Rule
    if ($ports.Protocol -notin 'TCP', '6', 'Any') { return $false }
    $matchesPort = foreach ($port in $ports.LocalPort) {
        if ($port -in 'Any', '22' -or
            ($port -match '^(\d+)-(\d+)$' -and [int]$Matches[1] -le 22 -and [int]$Matches[2] -ge 22)) {
            $true; break
        }
    }
    if (-not $matchesPort) { return $false }
    $service = Get-NetFirewallServiceFilter -AssociatedNetFirewallRule $Rule
    if ($service.Service -notin 'Any', 'sshd') { return $false }
    $app = Get-NetFirewallApplicationFilter -AssociatedNetFirewallRule $Rule
    return $app.Package -in $null, '', 'Any' -and $app.Program -match '^(Any|(.+\\)?sshd\.exe)$'
}

$rules = @(Get-NetFirewallRule -PolicyStore ActiveStore)
foreach ($item in $rules) {
    if ($item.Enabled -ne 'True' -or $item.Direction -ne 'Inbound' -or $item.Action -ne 'Allow') { continue }
    if ($item.Name -notin $systemRule, $ruleName -and (-not $AllowFrom -or -not (Test-SshRule $item))) { continue }
    $sources = (Get-NetFirewallAddressFilter -AssociatedNetFirewallRule $item).RemoteAddress -join ', '
    $scope = "$($item.Name) 已启用，来源：$sources，网络：$($item.Profile)"
    if ($AllowFrom -and ($sources -ne $AllowFrom -or $item.Profile -ne 'Private')) {
        throw "$scope。与指定范围不符，请在本机核对后重试。脚本不会关闭服务或改写已有规则。"
    }
    if (-not $AllowFrom) { Write-Warning "$scope。请核对实际暴露范围。" }
}
$existing = $rules | Where-Object Name -eq $ruleName
if ($AllowFrom -and $existing) {
    $addresses = Get-NetFirewallAddressFilter -AssociatedNetFirewallRule $existing
    $ports = Get-NetFirewallPortFilter -AssociatedNetFirewallRule $existing
    $service = Get-NetFirewallServiceFilter -AssociatedNetFirewallRule $existing
    $app = Get-NetFirewallApplicationFilter -AssociatedNetFirewallRule $existing
    if ($existing.Enabled -ne 'True' -or $existing.Profile -ne 'Private' -or
        $existing.Direction -ne 'Inbound' -or $existing.Action -ne 'Allow' -or
        ($addresses.RemoteAddress -join ',') -ne $AllowFrom -or ($addresses.LocalAddress -join ',') -ne 'Any' -or
        $ports.Protocol -ne 'TCP' -or ($ports.LocalPort -join ',') -ne '22' -or ($ports.RemotePort -join ',') -ne 'Any' -or
        $service.Service -ne 'sshd' -or $app.Program -ne 'Any' -or $app.Package -notin $null, '', 'Any') {
        throw "已有 $ruleName 规则与请求不符，请手动核对。脚本不会改写或重新启用它。"
    }
}

$sshd = Get-Service -Name sshd
if ($AllowFrom -and -not $existing) {
    $rule = @{
        Name = $ruleName; DisplayName = 'DSH OpenSSH (Private)'; Enabled = 'True'
        Direction = 'Inbound'; Action = 'Allow'; Profile = 'Private'; Service = 'sshd'
        Protocol = 'TCP'; LocalPort = 22; RemoteAddress = $AllowFrom
    }
    New-NetFirewallRule @rule | Out-Null
    Write-Output "已添加 $ruleName，来源 $AllowFrom。"
} elseif ($existing) {
    Write-Output "$ruleName 已存在，未改动。"
}
if ($sshd.StartType -ne 'Automatic') { Set-Service -Name sshd -StartupType Automatic }
if ($sshd.Status -ne 'Running') { Start-Service -Name sshd }
$sshd = Get-Service -Name sshd
if ($sshd.Status -ne 'Running' -or $sshd.StartType -ne 'Automatic') {
    throw "sshd 未就绪：状态 $($sshd.Status)，启动类型 $($sshd.StartType)。"
}
Write-Output 'sshd 正在运行且已设为自动启动。请从 DSH 主机验证主机指纹、公钥登录和 pwsh。'
