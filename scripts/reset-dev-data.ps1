param(
  [string]$Psql,
  [string]$User,
  [ValidateSet("development")]
  [string]$Environment = "development",
  [switch]$Confirm,
  [switch]$InitializeOnly
)

$ErrorActionPreference = "Stop"
$ProjectRoot = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path

if ($Confirm -and $InitializeOnly) {
  throw "Use either -InitializeOnly or -Confirm, not both."
}
if (-not $Confirm -and -not $InitializeOnly) {
  throw "Use -InitializeOnly to preserve local data, or -Confirm to clear and rebuild it."
}

if ($Environment -ne "development") {
  throw "reset-dev-data only supports the development environment."
}

$databaseConnections = @(
  @{ Database = "myserver_auth"; UrlName = "MYSERVER_DB_MIGRATION_AUTH_URL" },
  @{ Database = "myserver_game"; UrlName = "MYSERVER_DB_MIGRATION_GAME_URL" },
  @{ Database = "myserver_chat"; UrlName = "MYSERVER_DB_MIGRATION_CHAT_URL" },
  @{ Database = "myserver_announce"; UrlName = "MYSERVER_DB_MIGRATION_ANNOUNCE_URL" },
  @{ Database = "myserver_mail"; UrlName = "MYSERVER_DB_MIGRATION_MAIL_URL" }
)
$localEnvPath = Join-Path $ProjectRoot ".env.local"
if (Test-Path -LiteralPath $localEnvPath -PathType Leaf) {
  $localKeys = @("MYSERVER_DEV_PSQL") + @($databaseConnections | ForEach-Object { $_.UrlName })
  foreach ($line in Get-Content -LiteralPath $localEnvPath -Encoding UTF8) {
    if ($line -match '^\s*([A-Z_][A-Z0-9_]*)\s*=\s*(.*)$' -and $Matches[1] -in $localKeys) {
      $name = $Matches[1]
      $value = $Matches[2].Trim().Trim('"').Trim("'")
      if (-not [Environment]::GetEnvironmentVariable($name)) {
        [Environment]::SetEnvironmentVariable($name, $value, "Process")
      }
    }
  }
}

if (-not $Psql) {
  $Psql = if ($env:MYSERVER_DEV_PSQL) { $env:MYSERVER_DEV_PSQL } else { "psql" }
}

$bootstrapHost = $null
$bootstrapPort = $null
$authUri = $null
foreach ($connection in $databaseConnections) {
  $value = [Environment]::GetEnvironmentVariable($connection.UrlName)
  if (-not $value) { throw "$($connection.UrlName) is required. Set it in .env.local or the process environment." }
  try { $uri = [Uri]$value } catch { throw "$($connection.UrlName) must be a PostgreSQL URL." }
  if ($uri.Scheme -notin @("postgres", "postgresql")) {
    throw "$($connection.UrlName) must use postgres:// or postgresql://."
  }
  if ($uri.Host -notin @("localhost", "127.0.0.1", "[::1]", "::1")) {
    throw "$($connection.UrlName) must target localhost; this reset cannot run against a shared environment."
  }
  if ($uri.AbsolutePath.Trim("/") -ne $connection.Database) {
    throw "$($connection.UrlName) must target $($connection.Database)."
  }
  if ($connection.Database -eq "myserver_auth") { $authUri = $uri }
  $port = if ($uri.Port -gt 0) { $uri.Port } else { 5432 }
  if ($null -eq $bootstrapHost) {
    $bootstrapHost = $uri.Host
    $bootstrapPort = $port
  } elseif ($uri.Host -ne $bootstrapHost -or $port -ne $bootstrapPort) {
    throw "All migration URLs must target the same local PostgreSQL endpoint."
  }
}

$authUserInfo = $authUri.UserInfo -split ':', 2
$authUser = [Uri]::UnescapeDataString($authUserInfo[0])
if (-not $User) { $User = if ($authUser) { $authUser } else { "postgres" } }
if (-not $env:PGPASSWORD -and -not $env:PGPASSFILE -and $User -ceq $authUser -and $authUserInfo.Count -eq 2) {
  $env:PGPASSWORD = [Uri]::UnescapeDataString($authUserInfo[1])
}
$bootstrapHost = $bootstrapHost.Trim('[', ']')
$psqlConnectionArguments = @("--host", $bootstrapHost, "--port", $bootstrapPort, "--username", $User, "--no-psqlrc", "--no-password")
$Psql = (Get-Command $Psql -CommandType Application -ErrorAction Stop).Source
$env:PATH = "$(Split-Path -Parent $Psql);$env:PATH"
Push-Location $ProjectRoot
try {
  @'
import { connectionUrl, resolveDatabases, resolveSqlxBinary } from "./tools/db.js";
try {
  for (const database of resolveDatabases("all")) {
    const url = new URL(connectionUrl(database));
    for (const key of url.searchParams.keys()) {
      if (["host", "hostaddr", "port", "dbname", "database", "service"].includes(key.toLowerCase())) {
        throw new Error(`${database.urlEnvironment} cannot override its local endpoint via query parameters`);
      }
    }
  }
  resolveSqlxBinary();
} catch (error) {
  console.error(error.message);
  process.exitCode = 1;
}
'@ | node --input-type=module
  if ($LASTEXITCODE -ne 0) { throw "Migration preflight failed. No databases were changed." }
} finally {
  Pop-Location
}

& $Psql @psqlConnectionArguments --dbname "postgres" -v ON_ERROR_STOP=1 -c "SELECT 1;" | Out-Null
if ($LASTEXITCODE -ne 0) { throw "PostgreSQL bootstrap connection failed. No databases were changed." }

if ($Confirm) {
  foreach ($connection in $databaseConnections) {
    $database = $connection.Database
    Write-Host "Resetting $database..."
    & $Psql @psqlConnectionArguments --dbname "postgres" -v ON_ERROR_STOP=1 -c "DROP DATABASE IF EXISTS $database WITH (FORCE);"
    if ($LASTEXITCODE -ne 0) { throw "Failed to drop $database." }
  }
}

& $Psql @psqlConnectionArguments --dbname "postgres" -v ON_ERROR_STOP=1 -f (Join-Path $ProjectRoot "db/bootstrap/development.sql")
if ($LASTEXITCODE -ne 0) { throw "Database bootstrap failed." }

$actor = if ($Confirm) { "local-reset" } else { "local-init" }
& node (Join-Path $ProjectRoot "tools/db.js") up --database all --actor $actor
if ($LASTEXITCODE -ne 0) { throw "Versioned migration failed. Inspect the per-database reports before retrying." }

& $Psql @psqlConnectionArguments --dbname "myserver_auth" -v ON_ERROR_STOP=1 --single-transaction -f (Join-Path $ProjectRoot "db/seeds/development/auth-local-world.sql")
if ($LASTEXITCODE -ne 0) { throw "Development seed failed." }

Write-Host "Local MyServer development databases are ready."
