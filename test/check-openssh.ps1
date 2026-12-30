# Run the real script. Replace only host queries and trap changes to Windows.
$ErrorActionPreference = 'Stop'
$check = Join-Path $PSScriptRoot '../scripts/check-openssh.ps1'
function Assert-True($Condition, $Message) { if (-not $Condition) { throw $Message } }
Assert-True (Test-Path -LiteralPath $check) 'OpenSSH diagnostic script is missing'
$changes = [Collections.Generic.List[string]]::new()
function Add-WindowsCapability { $changes.Add('install') }
function Start-Service { $changes.Add('start') }
function Set-Service { $changes.Add('configure') }
function New-NetFirewallRule { $changes.Add('add rule') }
function Set-NetFirewallRule { $changes.Add('edit rule') }
function Remove-NetFirewallRule { $changes.Add('remove rule') }

$service = [pscustomobject]@{ State = 'Running'; StartMode = 'Auto'; ProcessId = 450 }
$listener = [pscustomobject]@{ LocalAddress = '0.0.0.0'; LocalPort = 22; OwningProcess = 450 }
$rule = [pscustomobject]@{
    Name = 'Office'; Enabled = 'True'; Direction = 'Inbound'; Action = 'Allow'; Profile = 'Private'
    RemoteAddress = @('10.2.0.5'); Protocol = 'TCP'; LocalPort = @('20-25', '80')
    Service = 'sshd'; Program = 'Any'; Package = 'Any'
}
$rule | Add-Member -NotePropertyName InstanceID -NotePropertyValue 'a'
$rules = @($rule)
$deny = ''
function Get-Command($Name, $CommandType) {
    if ($deny -eq 'pwsh') { throw [System.Management.Automation.CommandNotFoundException]::new() }
    if ($Name -eq 'pwsh.exe' -and $CommandType -eq 'Application') { [pscustomobject]@{ Source = 'C:\PowerShell 7\pwsh.exe' } }
}
function Get-CimInstance($ClassName, $Filter) {
    if ($deny -eq 'service') { throw 'Access denied' }
    if ($ClassName -eq 'Win32_Service' -and $Filter -eq "Name='sshd'") { $service }
}
function Get-NetTCPConnection($State) {
    if ($deny -eq 'listener') { throw 'Access denied' }
    if ($State -eq 'Listen') { $listener }
}
function Get-NetFirewallRule($PolicyStore) {
    if ($deny -eq 'firewall') { throw 'Access denied' }
    if ($PolicyStore -eq 'ActiveStore') { $rules }
}
function Get-NetFirewallPortFilter {
    param([Parameter(ValueFromPipeline)] $AssociatedNetFirewallRule)
    begin { $ports = @() }
    process { $ports += $AssociatedNetFirewallRule }
    end { [array]::Reverse($ports); $ports }
}
function Get-NetFirewallServiceFilter {
    param([Parameter(ValueFromPipeline)] $AssociatedNetFirewallRule)
    process { $AssociatedNetFirewallRule }
}
function Get-NetFirewallApplicationFilter {
    param([Parameter(ValueFromPipeline)] $AssociatedNetFirewallRule)
    process { $AssociatedNetFirewallRule }
}
function Get-NetFirewallAddressFilter {
    param([Parameter(ValueFromPipeline)] $AssociatedNetFirewallRule)
    process {
        if ($deny -ne 'incomplete' -or $AssociatedNetFirewallRule.Name -ne 'Other') { $AssociatedNetFirewallRule }
    }
}

function Report($ExpectedExit, $Options = @{}) {
    $output = & $check @Options -Json
    Assert-True ($LASTEXITCODE -eq $ExpectedExit) "Expected exit $ExpectedExit, got ${LASTEXITCODE}: $output"
    $data = $output | ConvertFrom-Json
    Assert-True (($data.checks.id -join ',') -eq 'pwsh,service,listener,firewall') "Incomplete report: $output"
    foreach ($row in $data.checks) {
        Assert-True ($row.message -and ($row.status -eq 'ok' -or $row.hint)) "Missing diagnosis: $output"
    }
    $data
}
$good = Report 0
Assert-True ($good.port -eq 22 -and -not ($good.checks.status -ne 'ok')) 'Expected a clean local report'
Assert-True ($good.checks[3].message -match 'Office.*10\.2\.0\.5.*Private') 'Rule scope missing'
$deny = 'pwsh'
Assert-True ((Report 1).checks[0].status -eq 'fail') 'pwsh missing from PATH'
foreach ($deny in 'service','listener','firewall') {
    $data = Report 2
    Assert-True (($data.checks | Where-Object id -eq $deny).status -eq 'unknown') "Misreported access denial: $deny"
}
$deny = 'firewall'; $service.State = 'Stopped'; $service.ProcessId = 0
Assert-True ((Report 1).checks[1].status -eq 'fail') 'Stopped service must outrank permission issues'
$deny = ''; $running = $service; $service = $null
Assert-True ((Report 1).checks[1].message -match '未找到.*sshd') 'Service not registered'
$service = $running; $service.State = 'Running'; $service.ProcessId = 450
$service.StartMode = 'Manual'
Assert-True ((Report 2).checks[1].status -eq 'warn') 'Manual startup missed'
$service.StartMode = 'Auto'; $listener.OwningProcess = 999
Assert-True ((Report 1).checks[2].status -eq 'fail') 'Wrong program listening'
$listener.OwningProcess = 450; $listener.LocalAddress = '::1'
Assert-True ((Report 2).checks[2].message -match '回环') 'Loopback-only listener'
$listener.LocalAddress = '::'; $listener.LocalPort = 2222
Assert-True ((Report 1).checks[2].message -match '22.*未.*监听') 'No listener on expected port'
$rule.LocalPort = '2222'; $rule.Protocol = '6'; $rule.Program = 'C:\Windows\System32\OpenSSH\sshd.exe'
Assert-True ((Report 0 @{ Port = 2222 }).port -eq 2222) 'Custom port ignored'
$listener.LocalPort = 22
Assert-True ((Report 2).checks[3].status -eq 'warn') 'Wrong firewall port'
$rule.LocalPort = 'Any'; $rule.RemoteAddress = 'Any'
Assert-True ((Report 2).checks[3].message -match 'Office.*Any') 'Unrestricted source not reported'
$rule.RemoteAddress = '10.2.0.5'; $extra = $rule.PSObject.Copy(); $extra.Name = 'Other'; $extra.Action = 'Block'; $extra.InstanceID = 'b'
$rules = @($rule, $extra)
Assert-True ((Report 2).checks[3].message -match '阻止.*Other') 'Possible deny rule hidden by an allow rule'
$deny = 'incomplete'
Assert-True ((Report 2).checks[3].status -eq 'unknown') 'Incomplete filter query should not be treated as a match'
$deny = ''; $extra.Action = 'Allow'
$null = Report 0  # Two rules for the same host do not widen access.
$extra.RemoteAddress = '10.2.0.6'
Assert-True ((Report 2).checks[3].status -eq 'warn') 'Two separate hosts were treated as one allowed source'
$extra.InstanceID = 'a'
Assert-True ((Report 2).checks[3].status -eq 'unknown') 'Ambiguous rule identity must not be used for matching'
foreach ($pair in @(@('Enabled','False'), @('Direction','Outbound'), @('Protocol','UDP'), @('Service','other'), @('Program','C:\other.exe'), @('Package','App'))) {
    $extra = $rule.PSObject.Copy(); $extra.InstanceID = 'b'; $extra.Action = 'Block'; $extra.($pair[0]) = $pair[1]
    $rules = @($rule, $extra)
    $null = Report 0
}
$rules = @()
$text = (& $check) -join "`n"
Assert-True ($LASTEXITCODE -eq 2 -and $text -match '防火墙' -and $text -match '建议' -and $text -match '22') 'Missing text advice'
foreach ($badPort in 0,65536) {
    $rejected = $false
    try { & $check -Port $badPort | Out-Null } catch [System.Management.Automation.ParameterBindingException] { $rejected = $true }
    Assert-True $rejected "Invalid port accepted: $badPort"
}
Assert-True ($changes.Count -eq 0) "Unexpected changes: $changes"
'OpenSSH diagnostics passed'
