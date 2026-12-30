#Requires -Version 7.0
<#
.SYNOPSIS
只读检查本机 Windows 的 OpenSSH 和 PowerShell 环境，不发起连接。
.PARAMETER Port
sshd 在本机监听的 TCP 端口，不是中转端口。
.PARAMETER Json
输出单个 JSON 对象。退出码：0 本机检查通过，1 发现故障，2 需核对或无法判断。
#>
[CmdletBinding()]
param(
    [ValidateRange(1, 65535)] [int] $Port = 22,
    [switch] $Json
)
Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'
if (-not $IsWindows) { throw '请在目标 Windows 电脑上运行此脚本。' }

function New-Check($Id, $Status, $Message, $Hint = '') {
    [pscustomobject]@{ id = $Id; status = $Status; message = $Message; hint = $Hint }
}

function Get-ListenerCheck($SshdPid) {
    # 先查询监听列表，再筛选端口，避免把“无匹配项”的报错当成查询失败。
    $rows = @(Get-NetTCPConnection -State Listen | Where-Object LocalPort -eq $Port)
    if (-not $rows.Count) {
        return New-Check listener fail "TCP $Port 未发现监听。" '核对 sshd 状态、sshd_config 的 Port 与自检的 -Port。'
    }
    if (-not $SshdPid) {
        return New-Check listener unknown "TCP $Port 有监听，但无法确认是否属于 sshd。" '先检查 sshd 服务及其进程号。'
    }
    $owned = @($rows | Where-Object OwningProcess -eq $SshdPid)
    if (-not $owned.Count) {
        return New-Check listener fail "TCP $Port 由其他进程监听。" '核对端口占用和 sshd 的监听配置。'
    }
    $external = $owned | Where-Object { -not [ipaddress]::IsLoopback([ipaddress]$_.LocalAddress) }
    if (-not $external) {
        return New-Check listener warn "sshd 仅在回环地址监听 TCP $Port。" '仅本机转发时可保留；需要直连时核对 ListenAddress。'
    }
    if ($owned.Count -ne $rows.Count) {
        return New-Check listener warn "TCP $Port 同时由 sshd 和其他进程监听。" '核对客户端将要访问的地址和对应进程。'
    }
    New-Check listener ok "sshd 正在监听 TCP $Port（$($owned.LocalAddress -join ', ')）。"
}

function Get-FilterMap($Rules, $Command) {
    # 同一管道复用查询上下文。返回顺序不可靠，关联不唯一时不作放行判断。
    $map = @{}
    $Rules | & $Command | ForEach-Object {
        if (-not $_.InstanceID -or $map.ContainsKey($_.InstanceID)) { throw "$Command 返回的规则标识为空或重复。" }
        $map[$_.InstanceID] = $_
    }
    foreach ($entry in $Rules) {
        if (-not $map.ContainsKey($entry.InstanceID)) { throw "$Command 缺少对应规则的过滤条件。" }
    }
    return $map
}

function Get-FirewallCheck {
    $inbound = @(Get-NetFirewallRule -PolicyStore ActiveStore | Where-Object {
        $_.Enabled -eq 'True' -and $_.Direction -eq 'Inbound' -and $_.Action -in 'Allow','Block'
    })
    if ($inbound.Count) {
        $ports = Get-FilterMap $inbound Get-NetFirewallPortFilter
        $services = Get-FilterMap $inbound Get-NetFirewallServiceFilter
        $apps = Get-FilterMap $inbound Get-NetFirewallApplicationFilter
        $addresses = Get-FilterMap $inbound Get-NetFirewallAddressFilter
    }
    $scopes = foreach ($item in $inbound) {
        $filter = $ports[$item.InstanceID]
        if ($filter.Protocol -notin 'TCP','6','Any') { continue }
        $coversPort = foreach ($value in $filter.LocalPort) {
            if ($value -in 'Any', "$Port" -or
                ($value -match '^(\d+)-(\d+)$' -and [int]$Matches[1] -le $Port -and [int]$Matches[2] -ge $Port)) {
                $true; break
            }
        }
        if (-not $coversPort) { continue }
        if ($services[$item.InstanceID].Service -notin 'Any','sshd') { continue }
        $app = $apps[$item.InstanceID]
        if ($app.Package -notin $null,'','Any' -or $app.Program -notmatch '^(Any|(.+\\)?sshd\.exe)$') { continue }
        $sources = $addresses[$item.InstanceID].RemoteAddress -join ', '
        $label = if ($item.Action -eq 'Block') { '阻止' } else { '允许' }
        [pscustomobject]@{
            source = $sources
            text = "$label $($item.Name)（来源：$sources，网络：$($item.Profile)）"
            review = $item.Action -eq 'Block' -or $item.Profile -ne 'Private' -or
                $sources -notmatch '^(10\.\d+|172\.(1[6-9]|2\d|3[01])|192\.168)\.\d+\.\d+$'
        }
    }
    if (-not $scopes) {
        return New-Check firewall warn "防火墙：未发现可能匹配 sshd TCP $Port 的入站规则。" '如需直连，请核对网络类型和可信来源；仅本机转发时不必额外放行。'
    }
    $summary = "防火墙候选规则：`n  $($scopes.text -join "；`n  ")。"
    if ($scopes.review -contains $true -or @($scopes.source | Sort-Object -Unique).Count -gt 1) {
        return New-Check firewall warn $summary '请在 wf.msc 核对阻止规则、网络类型和来源是否符合预期。'
    }
    New-Check firewall ok $summary
}

$pwshCheck = try {
    $exe = Get-Command -Name pwsh.exe -CommandType Application -ErrorAction Stop | Select-Object -First 1
    New-Check pwsh ok "当前用户可找到 PowerShell：$($exe.Source)。"
} catch [System.Management.Automation.CommandNotFoundException] {
    New-Check pwsh fail '当前 PATH 未找到 pwsh.exe。' '检查 PowerShell 7 安装位置和登录用户的 PATH。'
} catch {
    New-Check pwsh unknown "无法查询 PowerShell：$($_.Exception.Message)" '核对当前用户的 PATH 和访问权限。'
}

$sshdPid = $null
$serviceCheck = try {
    $sshd = Get-CimInstance -ClassName Win32_Service -Filter "Name='sshd'"
    if (-not $sshd) {
        New-Check service fail '未找到 sshd 服务。' '确认已安装 OpenSSH Server，而不只是客户端。'
    } elseif ($sshd.State -ne 'Running') {
        New-Check service fail "sshd 未运行（$($sshd.State)）。" '核对服务启动类型、OpenSSH 日志和配置。'
    } else {
        $sshdPid = $sshd.ProcessId
        if ($sshd.StartMode -ne 'Auto') {
            New-Check service warn 'sshd 正在运行，但未设为自动启动。' '如果需要重启后仍可连接，请核对服务启动类型。'
        } else {
            New-Check service ok 'sshd 正在运行，已设为自动启动。'
        }
    }
} catch {
    New-Check service unknown "无法查询 sshd 服务：$($_.Exception.Message)" '检查 CIM 服务和查询权限。'
}
$listenerCheck = try { Get-ListenerCheck $sshdPid } catch {
    New-Check listener unknown "无法核对 TCP $Port 监听：$($_.Exception.Message)" '检查 NetTCPIP 模块和查询权限。'
}
$firewallCheck = try { Get-FirewallCheck } catch {
    New-Check firewall unknown "无法核对防火墙：$($_.Exception.Message)" '检查 NetSecurity 模块和查询权限，必要时用管理员 PowerShell 复查。'
}

$checks = @($pwshCheck, $serviceCheck, $listenerCheck, $firewallCheck)
if ($Json) {
    [pscustomobject]@{ port = $Port; checks = $checks } | ConvertTo-Json -Depth 4
} else {
    $labels = @{ ok = '通过'; warn = '需核对'; fail = '故障'; unknown = '无法判断' }
    foreach ($row in $checks) {
        "[$($labels[$row.status])] $($row.message)"
        if ($row.hint) { "  建议：$($row.hint)" }
    }
    '仅检查本机，未验证网络连通性、密钥登录或 SSH 登录用户的 PATH。'
}
if ($checks.status -contains 'fail') { exit 1 }
if ($checks.status -ne 'ok') { exit 2 }
exit 0
