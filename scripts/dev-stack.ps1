param(
    [Parameter(Mandatory=$false)]
    [switch]$Stop,

    [Parameter(Mandatory=$false)]
    [switch]$Restart,

    [Parameter(Mandatory=$false)]
    [switch]$RestartMail,

    [Parameter(Mandatory=$false)]
    [switch]$RestartGame,

    [Parameter(Mandatory=$false)]
    [switch]$RestartGameAndMail,

    [Parameter(Mandatory=$false)]
    [switch]$StopExistingProjectProcesses,

    [Parameter(Mandatory=$false)]
    [switch]$Status,

    [Parameter(Mandatory=$false)]
    [switch]$NoRedis,

    [Parameter(Mandatory=$false)]
    [switch]$NoNats,

    [Parameter(Mandatory=$false)]
    [switch]$NoAuth,

    [Parameter(Mandatory=$false)]
    [switch]$NoGame,

    [Parameter(Mandatory=$false)]
    [switch]$NoProxy,

    [Parameter(Mandatory=$false)]
    [switch]$NoAdminApi,

    [Parameter(Mandatory=$false)]
    [switch]$NoAdminWeb,

    [Parameter(Mandatory=$false)]
    [switch]$WithChat,

    [Parameter(Mandatory=$false)]
    [switch]$WithMatch,

    [Parameter(Mandatory=$false)]
    [switch]$WithoutMatch,

    [Parameter(Mandatory=$false)]
    [switch]$WithAnnounce,

    [Parameter(Mandatory=$false)]
    [switch]$WithMail,

    [Parameter(Mandatory=$false)]
    [switch]$WithMyforgeAgent,

    [Parameter(Mandatory=$false)]
    [switch]$NoMetricsCollector,

    [Parameter(Mandatory=$false)]
    [switch]$WithMetricsCollector,

    [Parameter(Mandatory=$false)]
    # Local dev stack bind port only. Test/production endpoint discovery must use registry data.
    [int]$GamePort = 7000,

    [Parameter(Mandatory=$false)]
    # Local dev stack admin bind port only. Do not use this as a service discovery fallback.
    [int]$GameAdminPort = 7500,

    [Parameter(Mandatory=$false)]
    [string]$GameInstanceId = "game-server-001",

    [Parameter(Mandatory=$false)]
    [int]$WaitTimeoutSeconds = 180
)

$ErrorActionPreference = "Stop"

$ProjectRoot = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
$ProjectBin = Join-Path $ProjectRoot "bin"
$ServiceScriptDir = Join-Path $PSScriptRoot "dev\services"
$LogDir = Join-Path $ProjectRoot "logs\dev-stack"
$PidFile = Join-Path $LogDir "dev-stack.pids.json"
$DefaultRedisPort = 6379
$DefaultNatsPort = 4222
$PowerShellHost = (Get-Process -Id $PID).Path
if (-not $PowerShellHost) {
    $PowerShellHost = "powershell.exe"
}

function Get-NowIso {
    return (Get-Date).ToString("o")
}

function Get-EnvValue {
    param(
        [Parameter(Mandatory=$true)]
        [string]$Path,

        [Parameter(Mandatory=$true)]
        [string]$Name,

        [Parameter(Mandatory=$false)]
        [string]$Default = ""
    )

    if (-not (Test-Path $Path)) {
        return $Default
    }

    foreach ($line in Get-Content $Path) {
        $trimmed = $line.Trim()
        if ($trimmed.Length -eq 0 -or $trimmed.StartsWith("#")) {
            continue
        }

        $separator = $trimmed.IndexOf("=")
        if ($separator -lt 1) {
            continue
        }

        $key = $trimmed.Substring(0, $separator).Trim()
        if ($key -ne $Name) {
            continue
        }

        return $trimmed.Substring($separator + 1).Trim().Trim('"').Trim("'")
    }

    return $Default
}

function Find-Executable {
    param(
        [Parameter(Mandatory=$true)]
        [string]$Name,

        [Parameter(Mandatory=$false)]
        [string[]]$CandidatePaths = @()
    )

    foreach ($candidate in $CandidatePaths) {
        if ($candidate -and (Test-Path $candidate)) {
            return (Resolve-Path $candidate).Path
        }
    }

    $command = Get-Command $Name -ErrorAction SilentlyContinue
    if ($command) {
        return $command.Source
    }

    return $null
}

function Test-TcpPort {
    param(
        [Parameter(Mandatory=$true)]
        [string]$HostName,

        [Parameter(Mandatory=$true)]
        [int]$Port,

        [Parameter(Mandatory=$false)]
        [int]$TimeoutMs = 500
    )

    $client = [System.Net.Sockets.TcpClient]::new()
    try {
        $connect = $client.BeginConnect($HostName, $Port, $null, $null)
        if (-not $connect.AsyncWaitHandle.WaitOne($TimeoutMs, $false)) {
            return $false
        }

        $client.EndConnect($connect)
        return $true
    } catch {
        return $false
    } finally {
        $client.Close()
    }
}

function Test-PortInUse {
    param(
        [Parameter(Mandatory=$true)]
        [int]$Port
    )

    $tcpConnections = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue
    if ($tcpConnections) {
        return $true
    }

    $udpEndpoints = Get-NetUDPEndpoint -LocalPort $Port -ErrorAction SilentlyContinue
    return [bool]$udpEndpoints
}

function Wait-TcpPort {
    param(
        [Parameter(Mandatory=$true)]
        [string]$Name,

        [Parameter(Mandatory=$true)]
        [string]$HostName,

        [Parameter(Mandatory=$true)]
        [int]$Port,

        [Parameter(Mandatory=$false)]
        [int]$ProcessId = 0,

        [Parameter(Mandatory=$true)]
        [int]$TimeoutSeconds
    )

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        if (Test-TcpPort -HostName $HostName -Port $Port -TimeoutMs 500) {
            Write-Host "$Name is listening on $HostName`:$Port" -ForegroundColor Green
            return $true
        }

        if ($ProcessId -gt 0 -and -not (Get-Process -Id $ProcessId -ErrorAction SilentlyContinue)) {
            throw "$Name exited before opening $HostName`:$Port. Check logs under $LogDir."
        }

        Start-Sleep -Milliseconds 500
    }

    Write-Warning "$Name did not open $HostName`:$Port within $TimeoutSeconds seconds. Check logs under $LogDir."
    return $false
}

function Assert-TcpPort {
    param(
        [Parameter(Mandatory=$true)]
        [string]$Name,

        [Parameter(Mandatory=$true)]
        [string]$HostName,

        [Parameter(Mandatory=$true)]
        [int]$Port,

        [Parameter(Mandatory=$false)]
        [int]$ProcessId = 0,

        [Parameter(Mandatory=$true)]
        [int]$TimeoutSeconds
    )

    $ready = Wait-TcpPort `
        -Name $Name `
        -HostName $HostName `
        -Port $Port `
        -ProcessId $ProcessId `
        -TimeoutSeconds $TimeoutSeconds

    if (-not $ready) {
        throw "$Name did not open $HostName`:$Port within $TimeoutSeconds seconds. Check logs under $LogDir."
    }
}

function Assert-LogMessage {
    param(
        [Parameter(Mandatory=$true)]
        [string]$Name,

        [Parameter(Mandatory=$true)]
        [string]$Path,

        [Parameter(Mandatory=$true)]
        [string]$Message,

        [Parameter(Mandatory=$true)]
        [int]$ProcessId,

        [Parameter(Mandatory=$true)]
        [int]$TimeoutSeconds
    )

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        if ((Test-Path -LiteralPath $Path) -and
            (Select-String -LiteralPath $Path -SimpleMatch $Message -Quiet)) {
            Write-Host "$Name reported ready" -ForegroundColor Green
            return
        }

        if (-not (Get-Process -Id $ProcessId -ErrorAction SilentlyContinue)) {
            throw "$Name exited before reporting ready. Check logs under $LogDir."
        }

        Start-Sleep -Milliseconds 500
    }

    throw "$Name did not report ready within $TimeoutSeconds seconds. Check logs under $LogDir."
}

function Read-DevStackPids {
    if (-not (Test-Path $PidFile)) {
        return @()
    }

    $content = Get-Content $PidFile -Raw
    if (-not $content.Trim()) {
        return @()
    }

    $items = $content | ConvertFrom-Json
    if ($null -eq $items) {
        return @()
    }

    if ($items -is [array]) {
        return $items
    }

    return @($items)
}

function Get-ProcessChildren {
    param(
        [Parameter(Mandatory=$true)]
        [int]$ParentProcessId
    )

    $children = Get-CimInstance Win32_Process -Filter "ParentProcessId=$ParentProcessId" -ErrorAction SilentlyContinue
    foreach ($child in $children) {
        Get-ProcessChildren -ParentProcessId $child.ProcessId
        $child
    }
}

function Stop-ProcessTree {
    param(
        [Parameter(Mandatory=$true)]
        [int]$ProcessId
    )

    foreach ($child in Get-ProcessChildren -ParentProcessId $ProcessId) {
        Stop-Process -Id $child.ProcessId -Force -ErrorAction SilentlyContinue
    }

    Stop-Process -Id $ProcessId -Force -ErrorAction SilentlyContinue
}

function Get-ListeningProcessIdsOnPort {
    param(
        [Parameter(Mandatory=$true)]
        [int]$Port
    )

    $ids = @()

    $tcpConnections = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue
    foreach ($connection in $tcpConnections) {
        if ($connection.OwningProcess) {
            $ids += [int]$connection.OwningProcess
        }
    }

    $udpEndpoints = Get-NetUDPEndpoint -LocalPort $Port -ErrorAction SilentlyContinue
    foreach ($endpoint in $udpEndpoints) {
        if ($endpoint.OwningProcess) {
            $ids += [int]$endpoint.OwningProcess
        }
    }

    return @($ids | Sort-Object -Unique)
}

function Get-ProjectProcessIds {
    $processes = Get-CimInstance Win32_Process -ErrorAction SilentlyContinue |
        Where-Object {
            $_.CommandLine -and
            (
                $_.CommandLine -match [regex]::Escape((Join-Path $ProjectRoot "scripts\dev-")) -or
                $_.CommandLine -match [regex]::Escape("dev:admin-api") -or
                $_.CommandLine -match [regex]::Escape("dev:admin-web") -or
                $_.CommandLine -match [regex]::Escape("dev:mail") -or
                $_.CommandLine -match [regex]::Escape((Join-Path $ServiceScriptDir "dev-myforge-agent.ps1")) -or
                $_.CommandLine -match [regex]::Escape((Join-Path $ProjectRoot "apps\admin-api")) -or
                $_.CommandLine -match [regex]::Escape((Join-Path $ProjectRoot "apps\admin-web")) -or
                $_.CommandLine -match [regex]::Escape((Join-Path $ProjectRoot "apps\game-server")) -or
                $_.CommandLine -match [regex]::Escape((Join-Path $ProjectRoot "apps\game-proxy")) -or
                $_.CommandLine -match [regex]::Escape((Join-Path $ProjectRoot "apps\chat-server")) -or
                $_.CommandLine -match [regex]::Escape((Join-Path $ProjectRoot "apps\match-service")) -or
                $_.CommandLine -match [regex]::Escape((Join-Path $ProjectRoot "apps\announce-service")) -or
                $_.CommandLine -match [regex]::Escape((Join-Path $ProjectRoot "apps\mail-service")) -or
                $_.CommandLine -match [regex]::Escape((Join-Path $ProjectRoot "apps\myforge-agent")) -or
                $_.CommandLine -match [regex]::Escape((Join-Path $ProjectRoot "apps\metrics-collector")) -or
                $_.CommandLine -match [regex]::Escape((Join-Path $ProjectRoot "bin\nats-server.exe"))
            )
        }

    return @($processes | ForEach-Object { [int]$_.ProcessId } | Sort-Object -Unique)
}

function Stop-ListeningProcessesOnPorts {
    param(
        [Parameter(Mandatory=$true)]
        [int[]]$Ports
    )

    $processIds = @()
    foreach ($port in $Ports) {
        $processIds += Get-ListeningProcessIdsOnPort -Port $port
    }

    foreach ($processId in ($processIds | Sort-Object -Unique)) {
        $process = Get-Process -Id $processId -ErrorAction SilentlyContinue
        if ($process) {
            Write-Host "Stopping process on target port $($process.ProcessName) (PID $processId)" -ForegroundColor Cyan
            Stop-ProcessTree -ProcessId $processId
        }
    }
}

function Stop-ExistingProjectProcesses {
    $processIds = Get-ProjectProcessIds
    foreach ($processId in $processIds) {
        $process = Get-Process -Id $processId -ErrorAction SilentlyContinue
        if ($process) {
            Write-Host "Stopping existing project process $($process.ProcessName) (PID $processId)" -ForegroundColor Cyan
            Stop-ProcessTree -ProcessId $processId
        }
    }
}

function Stop-DevStack {
    $items = Read-DevStackPids
    if ($items.Count -eq 0) {
        Write-Host "No dev stack PID file found." -ForegroundColor Yellow
        return
    }

    foreach ($item in $items) {
        $process = Get-Process -Id $item.pid -ErrorAction SilentlyContinue
        if ($process) {
            Write-Host "Stopping $($item.name) (PID $($item.pid))" -ForegroundColor Cyan
            Stop-ProcessTree -ProcessId ([int]$item.pid)
        } else {
            Write-Host "$($item.name) (PID $($item.pid)) is not running" -ForegroundColor Gray
        }
    }

    Remove-Item $PidFile -Force -ErrorAction SilentlyContinue
}

function Show-DevStackStatus {
    $items = Read-DevStackPids
    if ($items.Count -eq 0) {
        Write-Host "No dev stack PID file found." -ForegroundColor Yellow
        return
    }

    foreach ($item in $items) {
        $process = Get-Process -Id $item.pid -ErrorAction SilentlyContinue
        $state = if ($process) { "running" } else { "stopped" }
        Write-Host ("{0,-20} PID={1,-8} {2}" -f $item.name, $item.pid, $state)
        if ($item.stdout) {
            Write-Host "  stdout: $($item.stdout)" -ForegroundColor Gray
        }
        if ($item.stderr) {
            Write-Host "  stderr: $($item.stderr)" -ForegroundColor Gray
        }
    }
}

function Start-ManagedProcess {
    param(
        [Parameter(Mandatory=$true)]
        [string]$Name,

        [Parameter(Mandatory=$true)]
        [string]$FilePath,

        [Parameter(Mandatory=$false)]
        [string[]]$Arguments = @(),

        [Parameter(Mandatory=$false)]
        [string]$WorkingDirectory = $ProjectRoot,

        [Parameter(Mandatory=$false)]
        [hashtable]$EnvironmentOverrides = @{}
    )

    New-Item -ItemType Directory -Force -Path $LogDir | Out-Null
    $stdout = Join-Path $LogDir "$Name.out.log"
    $stderr = Join-Path $LogDir "$Name.err.log"

    $previousEnvironment = @{}
    foreach ($entry in $EnvironmentOverrides.GetEnumerator()) {
        $previousEnvironment[$entry.Key] = [Environment]::GetEnvironmentVariable($entry.Key, "Process")
        [Environment]::SetEnvironmentVariable($entry.Key, [string]$entry.Value, "Process")
    }

    try {
        $process = Start-Process `
            -FilePath $FilePath `
            -ArgumentList $Arguments `
            -WorkingDirectory $WorkingDirectory `
            -WindowStyle Hidden `
            -RedirectStandardOutput $stdout `
            -RedirectStandardError $stderr `
            -PassThru
    } finally {
        foreach ($entry in $previousEnvironment.GetEnumerator()) {
            [Environment]::SetEnvironmentVariable($entry.Key, $entry.Value, "Process")
        }
    }

    Write-Host ("Started {0,-20} PID={1}" -f $Name, $process.Id) -ForegroundColor Cyan

    return [pscustomobject]@{
        name = $Name
        pid = $process.Id
        filePath = $FilePath
        arguments = $Arguments
        workingDirectory = $WorkingDirectory
        stdout = $stdout
        stderr = $stderr
        startedAt = Get-NowIso
    }
}

function Start-PowerShellScript {
    param(
        [Parameter(Mandatory=$true)]
        [string]$Name,

        [Parameter(Mandatory=$true)]
        [string]$ScriptPath,

        [Parameter(Mandatory=$false)]
        [string[]]$ScriptArguments = @(),

        [Parameter(Mandatory=$false)]
        [hashtable]$EnvironmentOverrides = @{}
    )

    $arguments = @(
        "-NoProfile",
        "-ExecutionPolicy",
        "Bypass",
        "-File",
        $ScriptPath
    ) + $ScriptArguments

    return Start-ManagedProcess `
        -Name $Name `
        -FilePath $PowerShellHost `
        -Arguments $arguments `
        -WorkingDirectory $ProjectRoot `
        -EnvironmentOverrides $EnvironmentOverrides
}

function Start-NpmScriptIfNeeded {
    param(
        [Parameter(Mandatory=$true)]
        [string]$Name,

        [Parameter(Mandatory=$true)]
        [string]$ScriptName,

        [Parameter(Mandatory=$false)]
        [string]$HostName = "127.0.0.1",

        [Parameter(Mandatory=$true)]
        [int[]]$RequiredTcpPorts,

        [Parameter(Mandatory=$false)]
        [hashtable]$EnvironmentOverrides = @{}
    )

    $readyPorts = @()
    foreach ($port in $RequiredTcpPorts) {
        if (Test-TcpPort -HostName $HostName -Port $port -TimeoutMs 300) {
            $readyPorts += $port
        }
    }

    if ($readyPorts.Count -eq $RequiredTcpPorts.Count) {
        Write-Host "$Name already has required port(s): $($readyPorts -join ', '); reusing it." -ForegroundColor Green
        return $null
    }

    $blockingPorts = @()
    foreach ($port in ($RequiredTcpPorts | Sort-Object -Unique)) {
        if (Test-PortInUse -Port $port) {
            $blockingPorts += $port
        }
    }

    if ($blockingPorts.Count -gt 0) {
        throw "$Name has partial or conflicting listening port(s): $($blockingPorts -join ', '). Stop stale processes or rerun with -Restart."
    }

    return Start-ManagedProcess `
        -Name $Name `
        -FilePath "cmd.exe" `
        -Arguments @("/d", "/s", "/c", "npm", "run", $ScriptName) `
        -WorkingDirectory $ProjectRoot `
        -EnvironmentOverrides $EnvironmentOverrides
}

function Start-ServiceScriptIfNeeded {
    param(
        [Parameter(Mandatory=$true)]
        [string]$Name,

        [Parameter(Mandatory=$true)]
        [string]$ScriptPath,

        [Parameter(Mandatory=$true)]
        [int[]]$RequiredTcpPorts,

        [Parameter(Mandatory=$false)]
        [int[]]$ConflictPorts = @(),

        [Parameter(Mandatory=$false)]
        [string[]]$ScriptArguments = @(),

        [Parameter(Mandatory=$false)]
        [hashtable]$EnvironmentOverrides = @{}
    )

    $readyPorts = @()
    foreach ($port in $RequiredTcpPorts) {
        if (Test-TcpPort -HostName "127.0.0.1" -Port $port -TimeoutMs 300) {
            $readyPorts += $port
        }
    }

    if ($readyPorts.Count -eq $RequiredTcpPorts.Count) {
        Write-Host "$Name already has required port(s): $($readyPorts -join ', '); reusing it." -ForegroundColor Green
        return $null
    }

    $blockingPorts = @()
    foreach ($port in ($RequiredTcpPorts + $ConflictPorts | Sort-Object -Unique)) {
        if (Test-PortInUse -Port $port) {
            $blockingPorts += $port
        }
    }

    if ($blockingPorts.Count -gt 0) {
        throw "$Name has partial or conflicting listening port(s): $($blockingPorts -join ', '). Stop stale processes or rerun with -Restart."
    }

    return Start-PowerShellScript `
        -Name $Name `
        -ScriptPath $ScriptPath `
        -ScriptArguments $ScriptArguments `
        -EnvironmentOverrides $EnvironmentOverrides
}

function Start-InfraIfNeeded {
    param(
        [Parameter(Mandatory=$true)]
        [string]$Name,

        [Parameter(Mandatory=$true)]
        [int]$Port,

        [Parameter(Mandatory=$true)]
        [string]$ExecutableName,

        [Parameter(Mandatory=$true)]
        [string[]]$CandidatePaths,

        [Parameter(Mandatory=$false)]
        [string[]]$Arguments = @()
    )

    if (Test-TcpPort -HostName "127.0.0.1" -Port $Port -TimeoutMs 300) {
        Write-Host "$Name already listens on 127.0.0.1:$Port; reusing it." -ForegroundColor Green
        return $null
    }

    $executable = Find-Executable -Name $ExecutableName -CandidatePaths $CandidatePaths
    if (-not $executable) {
        throw "$ExecutableName not found. Install it or start $Name manually, then rerun with the matching -No* switch."
    }

    return Start-ManagedProcess -Name $Name -FilePath $executable -Arguments $Arguments -WorkingDirectory $ProjectRoot
}

function Warn-IfDatabaseLooksUnavailable {
    param(
        [Parameter(Mandatory=$true)]
        [string]$ServiceName,

        [Parameter(Mandatory=$true)]
        [string]$EnvPath,

        [Parameter(Mandatory=$false)]
        [switch]$Required
    )

    $dbEnabled = Get-EnvValue -Path $EnvPath -Name "DB_ENABLED" -Default "false"
    if (-not $Required -and $dbEnabled -notin @("true", "TRUE", "True", "1")) {
        return
    }

    $databaseUrl = Get-EnvValue -Path $EnvPath -Name "DATABASE_URL" -Default ""
    $databaseReason = if ($Required) { "requires PostgreSQL" } else { "has DB_ENABLED=true" }

    if ($Required -and $dbEnabled -notin @("true", "TRUE", "True", "1")) {
        Write-Warning "$ServiceName requires PostgreSQL but DB_ENABLED is not true."
    }

    if (-not $databaseUrl) {
        Write-Warning "$ServiceName $databaseReason but DATABASE_URL is empty."
        return
    }

    try {
        $uri = [Uri]$databaseUrl
        $hostName = if ($uri.Host) { $uri.Host } else { "127.0.0.1" }
        $port = if ($uri.Port -gt 0) { $uri.Port } else { 5432 }
        if (-not (Test-TcpPort -HostName $hostName -Port $port -TimeoutMs 500)) {
            Write-Warning "$ServiceName $databaseReason but PostgreSQL is not reachable at $hostName`:$port. Start PostgreSQL separately if this service exits."
        }
    } catch {
        Write-Warning "$ServiceName DATABASE_URL could not be parsed."
    }
}

New-Item -ItemType Directory -Force -Path $LogDir | Out-Null

if ($Stop) {
    Stop-DevStack
    exit 0
}

if ($Status) {
    Show-DevStackStatus
    exit 0
}

if ($Restart) {
    Stop-DevStack
    $StopExistingProjectProcesses = $true
}

if (($RestartGame -and $RestartMail) `
    -or ($RestartGame -and $RestartGameAndMail) `
    -or ($RestartMail -and $RestartGameAndMail)) {
    throw "RestartGame, RestartMail, and RestartGameAndMail cannot be used together."
}

if ($WithMatch -and $WithoutMatch) {
    throw "WithMatch and WithoutMatch cannot be used together."
}

# game-server publishes healthy proxy-local routes only after its match-service
# dependency is ready. Keep match-service in the normal local stack; the
# explicit opt-out is reserved for isolated game-server development.
$startMatch = -not $WithoutMatch

$existingItems = Read-DevStackPids | Where-Object {
    Get-Process -Id $_.pid -ErrorAction SilentlyContinue
}

if (-not $RestartGame -and -not $RestartMail -and -not $RestartGameAndMail -and $existingItems.Count -gt 0) {
    Write-Error "Dev stack processes are already running. Use -Status, -Stop, or -Restart."
}

$authEnv = Join-Path $ProjectRoot "apps\auth-http\.env"
$adminApiEnv = Join-Path $ProjectRoot "apps\admin-api\.env"
$gameEnv = Join-Path $ProjectRoot "apps\game-server\.env"
$proxyEnv = Join-Path $ProjectRoot "apps\game-proxy\.env"
$chatEnv = Join-Path $ProjectRoot "apps\chat-server\.env"
$mailEnv = Join-Path $ProjectRoot "apps\mail-service\.env"
$authTicketSecret = if ($env:TICKET_SECRET) {
    $env:TICKET_SECRET
} else {
    Get-EnvValue -Path $authEnv -Name "TICKET_SECRET" -Default ""
}
$mailGrantEnvironment = @{}
$gameMailGrantEnvironment = @{}
$mailGrantPrivateConfigured = -not [string]::IsNullOrWhiteSpace($env:MAIL_GRANT_ASSERTION_PRIVATE_KEY) `
    -or -not [string]::IsNullOrWhiteSpace($env:MAIL_GRANT_ASSERTION_PRIVATE_KEY_BASE64) `
    -or -not [string]::IsNullOrWhiteSpace((Get-EnvValue -Path $mailEnv -Name "MAIL_GRANT_ASSERTION_PRIVATE_KEY" -Default "")) `
    -or -not [string]::IsNullOrWhiteSpace((Get-EnvValue -Path $mailEnv -Name "MAIL_GRANT_ASSERTION_PRIVATE_KEY_BASE64" -Default ""))

function New-LocalMailGrantEnvironments {
    $node = Get-Command node.exe -ErrorAction SilentlyContinue
    if (-not $node) {
        $node = Get-Command node -ErrorAction Stop
    }

    # The private key is emitted only to this launcher process, then inherited by mail-service.
    # It is never persisted to .env, a log, process arguments, or dev-stack PID metadata.
    $generator = @'
const crypto = require('crypto');
const pair = crypto.generateKeyPairSync('ed25519');
const publicKey = pair.publicKey.export({ format: 'jwk' });
process.stdout.write(JSON.stringify({
  privateKey: pair.privateKey.export({ format: 'pem', type: 'pkcs8' }),
  publicKey: publicKey.x
}));
'@
    $pair = (& $node.Source -e $generator | ConvertFrom-Json)
    if ($LASTEXITCODE -ne 0 -or -not $pair.privateKey -or -not $pair.publicKey) {
        throw "Failed to generate an ephemeral local mail grant key pair."
    }

    $keyId = "mail-service-local-ephemeral-v1"
    $issuer = "mail-service"
    $publicKeysJson = @{ $keyId = [string]$pair.publicKey } | ConvertTo-Json -Compress
    return [pscustomobject]@{
        Mail = @{
            "MAIL_GRANT_ASSERTION_PRIVATE_KEY" = [string]$pair.privateKey
            "MAIL_GRANT_ASSERTION_KEY_ID" = $keyId
            "MAIL_GRANT_ASSERTION_ISSUER" = $issuer
        }
        Game = @{
            "MAIL_GRANT_ASSERTION_PUBLIC_KEYS_JSON" = $publicKeysJson
            "MAIL_GRANT_ASSERTION_ISSUER" = $issuer
        }
    }
}

if ($WithMail -or $RestartGameAndMail) {
    $mailGrantPair = New-LocalMailGrantEnvironments
    $mailGrantEnvironment = $mailGrantPair.Mail
    $gameMailGrantEnvironment = $mailGrantPair.Game
}

function Get-MailStartEnvironment {
    $environment = @{
        "APP_ENV" = "local"
        "NODE_ENV" = "development"
        "REGISTRY_ENABLED" = "true"
    }
    if ($authTicketSecret) {
        # Player mail validates auth-issued game tickets, so local mail must use the same signing key.
        $environment["TICKET_SECRET"] = $authTicketSecret
    }
    foreach ($entry in $mailGrantEnvironment.GetEnumerator()) {
        $environment[$entry.Key] = $entry.Value
    }
    return $environment
}

function Get-GameStartEnvironment {
    return $gameMailGrantEnvironment
}

# dev-stack is a manual local launcher. These ports are startup/probe defaults for local processes,
# not test/production service discovery inputs.
$authPort = [int](Get-EnvValue -Path $authEnv -Name "PORT" -Default "3000")
$adminApiPort = [int](Get-EnvValue -Path $adminApiEnv -Name "PORT" -Default "3001")
$adminWebHost = "127.0.0.1"
$adminWebPort = 3002
$proxyPort = [int](Get-EnvValue -Path $proxyEnv -Name "PROXY_PORT" -Default "4000")
$proxyAdminPort = [int](Get-EnvValue -Path $proxyEnv -Name "PROXY_ADMIN_PORT" -Default "7101")
$proxyFallbackPort = [int](Get-EnvValue -Path $proxyEnv -Name "PROXY_TCP_FALLBACK_PORT" -Default ([string]($proxyPort + 10000)))
$authGameProxyPort = [int](Get-EnvValue -Path $authEnv -Name "GAME_PROXY_PORT" -Default "4000")
$chatBindAddr = Get-EnvValue -Path $chatEnv -Name "CHAT_BIND_ADDR" -Default "0.0.0.0:9001"
if ($chatBindAddr -notmatch ':(\d+)$') {
    throw "Invalid chat-server CHAT_BIND_ADDR: $chatBindAddr"
}
$chatPort = [int]$Matches[1]
$mailPort = [int](Get-EnvValue -Path $mailEnv -Name "MAIL_PORT" -Default "9003")
$announcePort = 9004

if ($RestartGame) {
    $items = Read-DevStackPids
    $gameItems = @($items | Where-Object { $_.name -eq "game-server" })
    if ($gameItems.Count -ne 1) {
        throw "RestartGame requires exactly one managed game-server entry in $PidFile."
    }

    $gameItem = $gameItems[0]
    if (Get-Process -Id ([int]$gameItem.pid) -ErrorAction SilentlyContinue) {
        Write-Host "Stopping game-server (PID $($gameItem.pid))" -ForegroundColor Cyan
        Stop-ProcessTree -ProcessId ([int]$gameItem.pid)
    }

    $replacement = Start-ServiceScriptIfNeeded `
        -Name "game-server" `
        -ScriptPath (Join-Path $ServiceScriptDir "dev-game.ps1") `
        -RequiredTcpPorts @($GamePort, $GameAdminPort) `
        -ScriptArguments @(
            "-InstanceId", $GameInstanceId,
            "-Port", [string]$GamePort,
            "-AdminPort", [string]$GameAdminPort
        ) `
        -EnvironmentOverrides (Get-GameStartEnvironment)
    Assert-TcpPort -Name "game-server" -HostName "127.0.0.1" -Port $GamePort -ProcessId ([int]$replacement.pid) -TimeoutSeconds $WaitTimeoutSeconds
    Assert-TcpPort -Name "game-server admin" -HostName "127.0.0.1" -Port $GameAdminPort -ProcessId ([int]$replacement.pid) -TimeoutSeconds 30

    @($items | Where-Object { $_.name -ne "game-server" }) + @($replacement) |
        ConvertTo-Json -Depth 5 |
        Set-Content -Path $PidFile -Encoding UTF8
    exit 0
}

if ($RestartMail) {
    if (-not $mailGrantPrivateConfigured) {
        throw "RestartMail cannot restore an ephemeral mail grant signing key. Use RestartGameAndMail to rotate the local key pair safely."
    }

    $items = Read-DevStackPids
    $mailItems = @($items | Where-Object { $_.name -eq "mail-service" })
    if ($mailItems.Count -ne 1) {
        throw "RestartMail requires exactly one managed mail-service entry in $PidFile."
    }

    $mailItem = $mailItems[0]
    $mailProcess = Get-Process -Id ([int]$mailItem.pid) -ErrorAction SilentlyContinue
    if ($mailProcess) {
        Write-Host "Stopping mail-service (PID $($mailItem.pid))" -ForegroundColor Cyan
        Stop-ProcessTree -ProcessId ([int]$mailItem.pid)
    }

    $replacement = Start-NpmScriptIfNeeded `
        -Name "mail-service" `
        -ScriptName "dev:mail" `
        -RequiredTcpPorts @($mailPort) `
        -EnvironmentOverrides (Get-MailStartEnvironment)
    Assert-TcpPort -Name "mail-service" -HostName "127.0.0.1" -Port $mailPort -ProcessId ([int]$replacement.pid) -TimeoutSeconds $WaitTimeoutSeconds

    @($items | Where-Object { $_.name -ne "mail-service" }) + @($replacement) |
        ConvertTo-Json -Depth 5 |
        Set-Content -Path $PidFile -Encoding UTF8
    exit 0
}

if ($RestartGameAndMail) {
    $items = Read-DevStackPids
    $gameItems = @($items | Where-Object { $_.name -eq "game-server" })
    $mailItems = @($items | Where-Object { $_.name -eq "mail-service" })
    if ($gameItems.Count -ne 1 -or $mailItems.Count -ne 1) {
        throw "RestartGameAndMail requires exactly one managed game-server and mail-service entry in $PidFile."
    }

    foreach ($item in @($mailItems[0], $gameItems[0])) {
        if (Get-Process -Id ([int]$item.pid) -ErrorAction SilentlyContinue) {
            Write-Host "Stopping $($item.name) (PID $($item.pid))" -ForegroundColor Cyan
            Stop-ProcessTree -ProcessId ([int]$item.pid)
        }
    }

    $gameReplacement = Start-ServiceScriptIfNeeded `
        -Name "game-server" `
        -ScriptPath (Join-Path $ServiceScriptDir "dev-game.ps1") `
        -RequiredTcpPorts @($GamePort, $GameAdminPort) `
        -ScriptArguments @(
            "-InstanceId", $GameInstanceId,
            "-Port", [string]$GamePort,
            "-AdminPort", [string]$GameAdminPort
        ) `
        -EnvironmentOverrides (Get-GameStartEnvironment)
    Assert-TcpPort -Name "game-server" -HostName "127.0.0.1" -Port $GamePort -ProcessId ([int]$gameReplacement.pid) -TimeoutSeconds $WaitTimeoutSeconds
    Assert-TcpPort -Name "game-server admin" -HostName "127.0.0.1" -Port $GameAdminPort -ProcessId ([int]$gameReplacement.pid) -TimeoutSeconds 30

    $mailReplacement = Start-NpmScriptIfNeeded `
        -Name "mail-service" `
        -ScriptName "dev:mail" `
        -RequiredTcpPorts @($mailPort) `
        -EnvironmentOverrides (Get-MailStartEnvironment)
    Assert-TcpPort -Name "mail-service" -HostName "127.0.0.1" -Port $mailPort -ProcessId ([int]$mailReplacement.pid) -TimeoutSeconds $WaitTimeoutSeconds

    @($items | Where-Object { $_.name -notin @("game-server", "mail-service") }) + @($gameReplacement, $mailReplacement) |
        ConvertTo-Json -Depth 5 |
        Set-Content -Path $PidFile -Encoding UTF8
    exit 0
}

if ($StopExistingProjectProcesses) {
    Stop-ExistingProjectProcesses
    Stop-ListeningProcessesOnPorts -Ports @(
        $authPort,
        $adminApiPort,
        $adminWebPort,
        $GamePort,
        $GameAdminPort,
        $proxyPort,
        $proxyFallbackPort,
        $proxyAdminPort,
        $(if ($WithChat) { $chatPort }),
        $(if ($WithAnnounce) { $announcePort }),
        $(if ($WithMail) { $mailPort })
    )
    Start-Sleep -Milliseconds 500
}

if ($authGameProxyPort -ne $proxyPort) {
    Write-Warning "auth-http GAME_PROXY_PORT=$authGameProxyPort but game-proxy PROXY_PORT=$proxyPort. Client login may receive the wrong game port."
}

Warn-IfDatabaseLooksUnavailable -ServiceName "auth-http" -EnvPath $authEnv
if (-not $NoAdminApi) {
    Push-Location (Join-Path $ProjectRoot "apps\admin-api")
    try {
        @'
import { getConfig } from "./src/config.js";
import pg from "pg";
const { databaseUrl, gameDatabaseUrl } = getConfig();
for (const [name, url] of [["auth", databaseUrl], ["game", gameDatabaseUrl]]) {
  const client = new pg.Client({ connectionString: url, connectionTimeoutMillis: 3000 });
  try {
    await client.connect();
    const { rows } = await client.query("SELECT to_regclass('public._sqlx_migrations') IS NOT NULL AS migrated");
    if (!rows[0].migrated) throw Object.assign(new Error(), { code: "MIGRATION_HISTORY_MISSING" });
  } catch (error) {
    console.error(`admin-api ${name} database preflight: ${error.code || error.name}`);
    process.exitCode = 1;
  } finally {
    await client.end();
  }
}
'@ | node --input-type=module
        if ($LASTEXITCODE -ne 0) {
            throw "admin-api database preflight failed. Follow the database setup in README.md, or use -NoAdminApi for a stack without the admin API."
        }
    } finally {
        Pop-Location
    }
}
Warn-IfDatabaseLooksUnavailable -ServiceName "game-server" -EnvPath $gameEnv
if ($WithMail) {
    Warn-IfDatabaseLooksUnavailable -ServiceName "mail-service" -EnvPath $mailEnv -Required
}

$started = @()
$selectedServices = @()
$serviceProcesses = @{}

try {
    if (-not $NoRedis) {
        $selectedServices += "redis"
        $redisCandidates = @(
            (Join-Path $ProjectBin "redis-server.exe"),
            "C:\Program Files\Redis\redis-server.exe"
        )
        $redisProcess = Start-InfraIfNeeded `
            -Name "redis" `
            -Port $DefaultRedisPort `
            -ExecutableName "redis-server" `
            -CandidatePaths $redisCandidates `
            -Arguments @("--port", [string]$DefaultRedisPort)
        if ($redisProcess) {
            $started += $redisProcess
            $serviceProcesses["redis"] = $redisProcess
        }
    }

    if (-not $NoNats) {
        $selectedServices += "nats"
        $natsCandidates = @((Join-Path $ProjectBin "nats-server.exe"))
        $natsProcess = Start-InfraIfNeeded `
            -Name "nats" `
            -Port $DefaultNatsPort `
            -ExecutableName "nats-server" `
            -CandidatePaths $natsCandidates `
            -Arguments @("-p", [string]$DefaultNatsPort)
        if ($natsProcess) {
            $started += $natsProcess
            $serviceProcesses["nats"] = $natsProcess
        }
    }

    if (-not $NoAuth) {
        $selectedServices += "auth-http"
        $authProcess = Start-ServiceScriptIfNeeded `
            -Name "auth-http" `
            -ScriptPath (Join-Path $ServiceScriptDir "dev-auth.ps1") `
            -RequiredTcpPorts @($authPort)
        if ($authProcess) {
            $started += $authProcess
            $serviceProcesses["auth-http"] = $authProcess
        }
    }

    if ($startMatch) {
        $selectedServices += "match-service"
        $matchProcess = Start-PowerShellScript `
            -Name "match-service" `
            -ScriptPath (Join-Path $ServiceScriptDir "dev-match.ps1")
        $started += $matchProcess
        $serviceProcesses["match-service"] = $matchProcess

        $matchPid = if ($serviceProcesses.ContainsKey("match-service")) { [int]$serviceProcesses["match-service"].pid } else { 0 }
        Assert-TcpPort -Name "match-service" -HostName "127.0.0.1" -Port 9002 -ProcessId $matchPid -TimeoutSeconds $WaitTimeoutSeconds
    }

    if (-not $NoGame) {
        $selectedServices += "game-server"
        $gameProcess = Start-ServiceScriptIfNeeded `
            -Name "game-server" `
            -ScriptPath (Join-Path $ServiceScriptDir "dev-game.ps1") `
            -RequiredTcpPorts @($GamePort, $GameAdminPort) `
            -ScriptArguments @(
                "-InstanceId", $GameInstanceId,
                "-Port", [string]$GamePort,
                "-AdminPort", [string]$GameAdminPort
            ) `
            -EnvironmentOverrides (Get-GameStartEnvironment)
        if ($gameProcess) {
            $started += $gameProcess
            $serviceProcesses["game-server"] = $gameProcess
        }
    }

    if (-not $NoProxy) {
        $selectedServices += "game-proxy"
        $proxyProcess = Start-ServiceScriptIfNeeded `
            -Name "game-proxy" `
            -ScriptPath (Join-Path $ServiceScriptDir "dev-proxy.ps1") `
            -RequiredTcpPorts @($proxyFallbackPort, $proxyAdminPort) `
            -ConflictPorts @($proxyPort)
        if ($proxyProcess) {
            $started += $proxyProcess
            $serviceProcesses["game-proxy"] = $proxyProcess
        }
    }

    if (-not $NoAdminApi) {
        $selectedServices += "admin-api"
        $adminApiProcess = Start-NpmScriptIfNeeded `
            -Name "admin-api" `
            -ScriptName "start:admin-api" `
            -RequiredTcpPorts @($adminApiPort)
        if ($adminApiProcess) {
            $started += $adminApiProcess
            $serviceProcesses["admin-api"] = $adminApiProcess
        }
    }

    if (-not $NoAdminWeb) {
        $selectedServices += "admin-web"
        $adminWebProcess = Start-NpmScriptIfNeeded `
            -Name "admin-web" `
            -ScriptName "dev:admin-web" `
            -HostName $adminWebHost `
            -RequiredTcpPorts @($adminWebPort)
        if ($adminWebProcess) {
            $started += $adminWebProcess
            $serviceProcesses["admin-web"] = $adminWebProcess
        }
    }

    if ($WithChat) {
        $selectedServices += "chat-server"
        $chatProcess = Start-PowerShellScript `
            -Name "chat-server" `
            -ScriptPath (Join-Path $ServiceScriptDir "dev-chat.ps1")
        $started += $chatProcess
        $serviceProcesses["chat-server"] = $chatProcess
    }

    if ($WithAnnounce) {
        $selectedServices += "announce-service"
        $announceProcess = Start-PowerShellScript `
            -Name "announce-service" `
            -ScriptPath (Join-Path $ServiceScriptDir "dev-announce.ps1") `
            -ScriptArguments @("-NoWatch")
        $started += $announceProcess
        $serviceProcesses["announce-service"] = $announceProcess
    }

    if ($WithMail) {
        $selectedServices += "mail-service"
        $mailProcess = Start-NpmScriptIfNeeded `
            -Name "mail-service" `
            -ScriptName "dev:mail" `
            -RequiredTcpPorts @($mailPort) `
            -EnvironmentOverrides (Get-MailStartEnvironment)
        if ($mailProcess) {
            $started += $mailProcess
            $serviceProcesses["mail-service"] = $mailProcess
        }
    }

    if ($WithMyforgeAgent) {
        $selectedServices += "myforge-agent"
        $myforgeAgentProcess = Start-PowerShellScript `
            -Name "myforge-agent" `
            -ScriptPath (Join-Path $ServiceScriptDir "dev-myforge-agent.ps1")
        $started += $myforgeAgentProcess
        $serviceProcesses["myforge-agent"] = $myforgeAgentProcess
    }

    if (-not $NoMetricsCollector) {
        $selectedServices += "metrics-collector"
        $metricsCollectorProcess = Start-PowerShellScript `
            -Name "metrics-collector" `
            -ScriptPath (Join-Path $ServiceScriptDir "dev-metrics-collector.ps1")
        $started += $metricsCollectorProcess
        $serviceProcesses["metrics-collector"] = $metricsCollectorProcess
    }

    if ($selectedServices.Count -eq 0) {
        Write-Host "No services selected." -ForegroundColor Yellow
        Remove-Item $PidFile -Force -ErrorAction SilentlyContinue
        exit 0
    }

    if ($started.Count -gt 0) {
        $started | ConvertTo-Json -Depth 5 | Set-Content -Path $PidFile -Encoding UTF8
    } else {
        Remove-Item $PidFile -Force -ErrorAction SilentlyContinue
    }

    if (-not $NoRedis) {
        Assert-TcpPort -Name "redis" -HostName "127.0.0.1" -Port $DefaultRedisPort -TimeoutSeconds 10
    }
    if (-not $NoNats) {
        $natsPid = if ($serviceProcesses.ContainsKey("nats")) { [int]$serviceProcesses["nats"].pid } else { 0 }
        Assert-TcpPort -Name "nats" -HostName "127.0.0.1" -Port $DefaultNatsPort -ProcessId $natsPid -TimeoutSeconds 10
    }
    if (-not $NoAuth) {
        $authPid = if ($serviceProcesses.ContainsKey("auth-http")) { [int]$serviceProcesses["auth-http"].pid } else { 0 }
        Assert-TcpPort -Name "auth-http" -HostName "127.0.0.1" -Port $authPort -ProcessId $authPid -TimeoutSeconds $WaitTimeoutSeconds
    }
    if (-not $NoGame) {
        $gamePid = if ($serviceProcesses.ContainsKey("game-server")) { [int]$serviceProcesses["game-server"].pid } else { 0 }
        Assert-TcpPort -Name "game-server" -HostName "127.0.0.1" -Port $GamePort -ProcessId $gamePid -TimeoutSeconds $WaitTimeoutSeconds
        Assert-TcpPort -Name "game-server admin" -HostName "127.0.0.1" -Port $GameAdminPort -ProcessId $gamePid -TimeoutSeconds 30
    }
    if (-not $NoProxy) {
        $proxyPid = if ($serviceProcesses.ContainsKey("game-proxy")) { [int]$serviceProcesses["game-proxy"].pid } else { 0 }
        Assert-TcpPort -Name "game-proxy kcp/tcp bind probe" -HostName "127.0.0.1" -Port $proxyFallbackPort -ProcessId $proxyPid -TimeoutSeconds $WaitTimeoutSeconds
    }
    if (-not $NoAdminApi) {
        $adminApiPid = if ($serviceProcesses.ContainsKey("admin-api")) { [int]$serviceProcesses["admin-api"].pid } else { 0 }
        Assert-TcpPort -Name "admin-api" -HostName "127.0.0.1" -Port $adminApiPort -ProcessId $adminApiPid -TimeoutSeconds $WaitTimeoutSeconds
    }
    if (-not $NoAdminWeb) {
        $adminWebPid = if ($serviceProcesses.ContainsKey("admin-web")) { [int]$serviceProcesses["admin-web"].pid } else { 0 }
        Assert-TcpPort -Name "admin-web" -HostName $adminWebHost -Port $adminWebPort -ProcessId $adminWebPid -TimeoutSeconds $WaitTimeoutSeconds
    }
    if ($WithMail) {
        $mailPid = if ($serviceProcesses.ContainsKey("mail-service")) { [int]$serviceProcesses["mail-service"].pid } else { 0 }
        Assert-TcpPort -Name "mail-service" -HostName "127.0.0.1" -Port $mailPort -ProcessId $mailPid -TimeoutSeconds $WaitTimeoutSeconds
    }
    if ($WithChat) {
        $chatPid = [int]$serviceProcesses["chat-server"].pid
        Assert-TcpPort -Name "chat-server" -HostName "127.0.0.1" -Port $chatPort -ProcessId $chatPid -TimeoutSeconds $WaitTimeoutSeconds
    }
    if ($WithAnnounce) {
        $announcePid = [int]$serviceProcesses["announce-service"].pid
        Assert-TcpPort -Name "announce-service" -HostName "127.0.0.1" -Port $announcePort -ProcessId $announcePid -TimeoutSeconds $WaitTimeoutSeconds
    }
    if ($WithMyforgeAgent) {
        $myforgeAgentProcess = $serviceProcesses["myforge-agent"]
        Assert-LogMessage `
            -Name "myforge-agent" `
            -Path $myforgeAgentProcess.stdout `
            -Message "myforge-agent preflight completed" `
            -ProcessId ([int]$myforgeAgentProcess.pid) `
            -TimeoutSeconds $WaitTimeoutSeconds
    }
    if (-not $NoMetricsCollector) {
        $metricsCollectorProcess = $serviceProcesses["metrics-collector"]
        Assert-LogMessage `
            -Name "metrics-collector" `
            -Path $metricsCollectorProcess.stdout `
            -Message "metrics-collector subscribed to" `
            -ProcessId ([int]$metricsCollectorProcess.pid) `
            -TimeoutSeconds $WaitTimeoutSeconds
    }

    Write-Host ""
    Write-Host "Local dev stack started. Endpoints below are local bind/probe defaults, not registry discovery output." -ForegroundColor Green
    if (-not $NoAuth) {
        Write-Host "  auth-http: http://127.0.0.1:$authPort" -ForegroundColor Gray
    }
    if (-not $NoGame) {
        Write-Host "  game-server: 127.0.0.1:$GamePort" -ForegroundColor Gray
    }
    if (-not $NoProxy) {
        Write-Host "  game-proxy: 127.0.0.1:$proxyPort (KCP), 127.0.0.1:$proxyFallbackPort (TCP fallback), 127.0.0.1:$proxyAdminPort (admin)" -ForegroundColor Gray
    }
    if (-not $NoAdminApi) {
        Write-Host "  admin-api: http://127.0.0.1:$adminApiPort" -ForegroundColor Gray
    }
    if (-not $NoAdminWeb) {
        Write-Host "  admin-web: http://$adminWebHost`:$adminWebPort" -ForegroundColor Gray
    }
    if ($WithChat) {
        Write-Host "  chat-server: enabled" -ForegroundColor Gray
    }
    if ($startMatch) {
        Write-Host "  match-service: enabled" -ForegroundColor Gray
    } else {
        Write-Host "  match-service: disabled (-WithoutMatch)" -ForegroundColor Yellow
    }
    if ($WithAnnounce) {
        Write-Host "  announce-service: enabled" -ForegroundColor Gray
    }
    if ($WithMail) {
        Write-Host "  mail-service: http://127.0.0.1:$mailPort" -ForegroundColor Gray
    }
    if ($WithMyforgeAgent) {
        Write-Host "  myforge-agent: enabled" -ForegroundColor Gray
    }
    if (-not $NoMetricsCollector) {
        Write-Host "  metrics-collector: enabled" -ForegroundColor Gray
    }
    Write-Host "  logs: $LogDir" -ForegroundColor Gray
    Write-Host "  status: powershell -ExecutionPolicy Bypass -File scripts/dev-stack.ps1 -Status" -ForegroundColor Gray
    Write-Host "  stop: powershell -ExecutionPolicy Bypass -File scripts/dev-stack.ps1 -Stop" -ForegroundColor Gray
} catch {
    Write-Host "Startup failed: $_" -ForegroundColor Red
    if ($started.Count -gt 0) {
        Write-Warning "Startup failed; stopping processes started by this run."
        foreach ($item in $started) {
            Stop-ProcessTree -ProcessId ([int]$item.pid)
        }
    }
    throw
}
