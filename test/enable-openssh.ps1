# Run the real script in a clean pwsh, replacing only its Windows management commands.
$ErrorActionPreference = 'Stop'
$setup = Join-Path $PSScriptRoot '../scripts/enable-openssh.ps1'
function Assert-True($Condition, $Message) { if (-not $Condition) { throw $Message } }
function Assert-Fails([scriptblock]$Action, $Pattern) {
    try { & $Action } catch {
        if ($_.Exception.Message -match $Pattern) { return }
        throw
    }
    throw "Expected an error matching $Pattern"
}
Assert-True (Test-Path -LiteralPath $setup) 'OpenSSH setup script is missing'
$state = @{
    Capability = 'NotPresent'; Reboot = $false; Changes = [Collections.Generic.List[string]]::new()
    Service = [pscustomobject]@{ Status = 'Stopped'; StartType = 'Disabled' }
    Rules = @(); Denied = $false
}
function Get-WindowsCapability([switch]$Online, $Name) {
    if ($state.Denied) { throw 'Access denied' }
    Assert-True ($Online -and $Name -eq 'OpenSSH.Server~~~~0.0.1.0') 'Wrong Windows capability'
    [pscustomobject]@{ State = $state.Capability; Name = $Name }
}
function Add-WindowsCapability([switch]$Online, $Name) {
    Assert-True ($Online -and $Name -eq 'OpenSSH.Server~~~~0.0.1.0') 'Wrong installation target'
    $state.Changes.Add('install'); $state.Capability = 'Installed'
    [pscustomobject]@{ RestartNeeded = $state.Reboot }
}
function Get-Service($Name) { Assert-True ($Name -eq 'sshd') 'Wrong service'; $state.Service }
function Set-Service($Name, $StartupType) {
    Assert-True ($Name -eq 'sshd') 'Wrong startup target'
    $state.Changes.Add('auto'); $state.Service.StartType = $StartupType
}
function Start-Service($Name) {
    Assert-True ($Name -eq 'sshd') 'Wrong start target'
    $state.Changes.Add('start'); $state.Service.Status = 'Running'
}
function Get-NetFirewallRule($PolicyStore) { $state.Rules }
function New-NetFirewallRule($Name, $DisplayName, $Direction, $Action, $Enabled, $Profile, $Protocol, $LocalPort, $Service, $RemoteAddress) {
    $state.Changes.Add('rule')
    $state.Rules += [pscustomobject](@{ LocalAddress = 'Any'; RemotePort = 'Any'; Program = 'Any'; Package = 'Any' } + $PSBoundParameters)
}
function Get-NetFirewallApplicationFilter($AssociatedNetFirewallRule) { $AssociatedNetFirewallRule }
function Get-NetFirewallAddressFilter($AssociatedNetFirewallRule) { $AssociatedNetFirewallRule }
function Get-NetFirewallPortFilter($AssociatedNetFirewallRule) { $AssociatedNetFirewallRule }
function Get-NetFirewallServiceFilter($AssociatedNetFirewallRule) { $AssociatedNetFirewallRule }

$source = '192.168.1.42'
& $setup -WhatIf -AllowFrom $source
foreach ($bad in 'Any', '0.0.0.0/0', '8.8.8.8', '10.0.0.1/8', '172.32.0.1', '192.168.999.1', '10.1', '') {
    Assert-Fails { & $setup -AllowFrom $bad } 'AllowFrom'
}
$state.Denied = $true
Assert-Fails { & $setup } '管理员'
$state.Denied = $false
Assert-True ($state.Changes.Count -eq 0) 'Preview or failed validation modified the host'

$state.Reboot = $true
Assert-Fails { & $setup -AllowFrom $source } '重启'
Assert-True (($state.Changes -join ',') -eq 'install') 'Did not stop for reboot'
$state.Reboot = $false; $state.Capability = 'NotPresent'; $state.Changes.Clear()
& $setup
& $setup
Assert-True (($state.Changes -join ',') -eq 'install,auto,start') 'Default setup is not idempotent or changed firewall'
Assert-True ($state.Service.StartType -eq 'Automatic') 'sshd not enabled on startup'

$state.Service = [pscustomobject]@{ Status = 'Stopped'; StartType = 'Disabled' }
$state.Changes.Clear()
$systemRule = [pscustomobject]@{
    Name = 'OpenSSH-Server-In-TCP'; Enabled = 'True'; Direction = 'Inbound'; Action = 'Allow'
    Profile = 'Any'; RemoteAddress = 'Any'; Service = 'Any'; Program = 'Any'; Package = 'Any'
    Protocol = 'TCP'; LocalPort = 22
}
$state.Rules = @($systemRule)
Assert-Fails { & $setup -AllowFrom $source } 'OpenSSH-Server-In-TCP.*Any'
$systemRule.RemoteAddress = $source
Assert-Fails { & $setup -AllowFrom $source } 'OpenSSH-Server-In-TCP.*Any'
$other = $systemRule.PSObject.Copy()
$other.Name = 'Office-Access'; $other.Profile = 'Private'; $other.RemoteAddress = 'Any'; $other.LocalPort = @('20-25', '80')
$systemRule.Enabled = 'False'
$state.Rules += $other
Assert-Fails { & $setup -AllowFrom $source } 'Office-Access.*Any'
Assert-True ($state.Changes.Count -eq 0) 'Started sshd or wrote rules despite a broader rule'
$other.Program = 'C:\other.exe'
& $setup -AllowFrom $source
& $setup -AllowFrom $source
Assert-True (($state.Changes -join ',') -eq 'rule,auto,start') 'Expected one scoped rule before starting the service'
$rule = $state.Rules | Where-Object Name -eq 'DSH-OpenSSH-Private'
Assert-True ($rule.RemoteAddress -eq $source -and $rule.Profile -eq 'Private' -and $rule.Service -eq 'sshd') 'Rule not scoped to SSH on private networks'
Assert-True ($rule.Direction -eq 'Inbound' -and $rule.Action -eq 'Allow' -and $rule.Protocol -eq 'TCP' -and $rule.LocalPort -eq 22 -and $rule.Enabled -eq 'True') 'Wrong firewall action or port'
Assert-Fails { & $setup -AllowFrom '10.10.10.1' } 'DSH-OpenSSH'
$rule.LocalAddress = '192.168.1.90'
Assert-Fails { & $setup -AllowFrom $source } 'DSH-OpenSSH'
$rule.LocalAddress = 'Any'; $rule.RemotePort = '22'
Assert-Fails { & $setup -AllowFrom $source } 'DSH-OpenSSH'
$rule.RemotePort = 'Any'; $rule.Enabled = 'False'
Assert-Fails { & $setup -AllowFrom $source } 'DSH-OpenSSH'
Assert-True ($state.Changes.Count -eq 3) 'Changed an existing conflicting rule'
$systemRule.Enabled = 'True'; $systemRule.RemoteAddress = 'Any'
$warnings = & $setup 3>&1
Assert-True (($warnings -join ' ') -match 'OpenSSH-Server-In-TCP.*Any') 'Default mode did not warn about the broader rule'
Assert-True ($state.Changes.Count -eq 3) 'Default mode changed firewall rules'
Write-Output 'OpenSSH setup checks passed without changing Windows.'
