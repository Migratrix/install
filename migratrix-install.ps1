#Requires -Version 5
<#
.SYNOPSIS
  One-shot local setup for the Migratrix agent (Windows).

.DESCRIPTION
  Prepares the working directory for `docker compose up`, tailored to a TLS mode:
    localhost  mkcert-trusted cert for agent.localhost   (default on a desktop Windows: the agent is reached
               by a browser on this same machine only)
    managed    Migratrix issues a subdomain + cert when the agent registers
    custom     your domain; cert uploaded in Settings > Agents > Configure Agent, pushed on register
    ip         direct IP;  cert uploaded in Settings > Agents > Configure Agent, pushed on register

  On Windows Server there is no default: choose -Mode managed, custom or ip.

  Lays down .\certs, .\traefik\dynamic\tls.yml and .env. For localhost it installs
  mkcert + the trusted cert; for the other modes the agent provisions the cert
  after it connects and the installer opens the HTTPS port in Windows Firewall.

  Needs Administrator rights (hosts file, trust store, firewall). Started without them it asks for elevation,
  waits for the elevated run, shows its output here and returns its exit code.

  The agent key: -ApiKey, or the MIGRATRIX_API_KEY environment variable, or - with neither - the installer asks
  for it without echoing it.

  Image versions: the installer writes the released image tags (the defaults of the image tags in
  docker-compose.yml, downloaded and checked by the bootstrap) into .env. They are fixed tags - nothing here
  follows "latest" - so the machine stays on them until the installer is run again with -Upgrade, which keeps
  the key, the mode and the host of the install, writes the newly released tags, pulls them and restarts the
  containers. -Upgrade needs no Administrator rights.

  Outgoing proxy: -Proxy, or HTTPS_PROXY / HTTP_PROXY / NO_PROXY of the environment the installer runs in, are
  written to .env (MIGRATRIX_HTTPS_PROXY, MIGRATRIX_HTTP_PROXY, MIGRATRIX_NO_PROXY) and given to the containers
  that call out (the agent and the Risk Assessment API). The names of the other containers are always added to
  the no-proxy list. Image pulls are made by Docker, which has its own proxy setting. "-Proxy none" removes it.

  A proxy that inspects TLS: -CaFile <PEM> (or MIGRATRIX_EXTRA_CA_FILE) adds the proxy's CA to what the agent
  and the Risk Assessment API trust (certs\extra-ca.pem, joined with the image's own CA list in
  certs\ca-bundle.pem). "-CaFile none" removes it.

  A second agent on a key whose agent is connected is refused and keeps trying: stop the other agent, or run
  the installer again with -Replace, or regenerate the key in Settings > Agents. -Replace makes this
  installation take over from the one that is connected, once (MIGRATRIX_AGENT_REPLACE in .env).

  SQL engines: the SQL analyser (mgx-sql-analyser) always runs. Nothing is chosen at install:
  the parser of an engine the analyser does not read itself (Oracle, PostgreSQL, BigQuery, ...) is a signed engine
  package that the agent downloads when the engine is picked in a connection form, into the volume
  mgx-engine-packages (ENGINE-DELIVERY-DESIGN). The agent reaches the registry through the proxy above, if any.

  Exit codes: 0 done (with -Upgrade also: nothing to upgrade, or the upgrade was refused or postponed - the reason
  is printed and nothing changed); 1 an error (the message says which); 3 the files are prepared but Docker is not
  installed or not running, so nothing was pulled or started (with -Upgrade: nothing changed); 4 a port the agent
  publishes is already in use on this machine (nothing was written); 5 -Upgrade: the new version failed its start
  checks and the previous one runs again (rolled back); 6 -Upgrade: the rollback failed too.

  Agent upgrade by drain in place (PD-9a design 4.2-4.5, decisions O-U1..O-U12), as migratrix-install.sh: -Upgrade
  pulls the new images with the new tags in a temporary env file (.env is not touched), hands the new agent
  image's engines lock to the running agent (prefetch), asks the agent to begin (the orchestrator grants it),
  waits while it finishes its work (drain), then swaps: the previous tags stay in .env as <KEY>_PREVIOUS, the new
  ones are written and the containers recreated. The new agent must answer "active" within 5 minutes (15 when the
  orchestrator cannot be reached), or the previous versions are put back. A database change is never cut by the
  installer: at the drain limit a manual upgrade waits for the person's choice in the Platform.

  -UpgradeSchedule on|off installs or removes a Scheduled Task ("Migratrix agent upgrade") that runs
  -Upgrade -Unattended every minute: it starts an upgrade when someone pressed Upgrade in Settings > Agents, and
  every 15 minutes fetches the released set (checked against SHA256SUMS). Whether the agent upgrades on its own is
  the customer's choice in Settings > Agents > Updates: manual by default. Its output goes to logs\upgrade.log.

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File migratrix-install.ps1
  powershell -ExecutionPolicy Bypass -File migratrix-install.ps1 -Mode custom -HostName agent.acme.com
  powershell -ExecutionPolicy Bypass -File migratrix-install.ps1 -Upgrade
  powershell -ExecutionPolicy Bypass -File migratrix-install.ps1 -UpgradeSchedule on
#>
# The options (read at the end of this file, before the install starts; see Read-InstallerOptions):
#   -Mode <localhost|managed|custom|ip>
#   -HostName <name>
#   -ApiKey <key>            the agent key from Settings > Agents. Left out: MIGRATRIX_API_KEY, or a hidden prompt.
#   -OrchestratorUrl <url>   the orchestrator the agent connects to (default: Migratrix SaaS)
#   -GithubToken <token>     override: a registry read token to pull with instead of the login the installer gets
#                            from Migratrix with the agent key (also MIGRATRIX_GITHUB_TOKEN). Never stored.
#   -GithubUser <user>       default migratrix-bot
#   -NoPull                  do not pull the images now
#   -NoFirewall              do not add the Windows Firewall rule for the HTTPS port (modes managed / custom / ip)
#   -Upgrade                 an installed agent: the released versions; key, mode and host are kept
#   -Proxy <url|none>        the outgoing proxy, e.g. http://proxy.example.com:3128. Left out: HTTPS_PROXY /
#                            HTTP_PROXY / NO_PROXY of the environment, or what .env already holds.
#   -NoProxy <list>          hosts reached without the proxy, comma separated
#   -CaFile <pem|none>       the CA of a proxy that inspects TLS. Left out: MIGRATRIX_EXTRA_CA_FILE.
#   -HttpsPort <port>  -AgentPort <port>   the host ports (HTTPS_PORT, 443 by default; AGENT_PORT, 4002)
#   -Replace                 take over, once, from another installation that is connected with the same key
#   -Unattended              with -Upgrade: the Scheduled Task's run (no questions)
#   -UpgradeSchedule on|off  the Scheduled Task of the Upgrade button and the update window; on its own
# Internal (the elevated run): -SecretsFile, -LogFile, -InstallUser.
$script:InstallerTokens = $args
# Set from the tokens by Read-Options, below; the names the rest of the script uses.
$Mode = ""; $HostName = ""; $ApiKey = ""; $OrchestratorUrl = ""; $GithubToken = ""; $GithubUser = "migratrix-bot"
$NoPull = $false; $NoFirewall = $false; $Upgrade = $false; $Replace = $false; $Unattended = $false; $UpgradeSchedule = ""
$Proxy = ""; $NoProxy = ""; $CaFile = ""; $HttpsPort = 0; $AgentPort = 0
$SecretsFile = ""; $LogFile = ""; $InstallUser = ""

# The options are read here, not by a param() block: PowerShell answers a wrong option name, a missing value or a
# port that is not a number itself, before the script runs, with a raw error record ("A parameter cannot be found
# that matches parameter name ...", with a script position). Read here, each of them ends as one line "ERROR: ..."
# with the list of options (INST-2). Names are matched whole, in any letter case; "-Name value" and "-Name:value".
function Read-InstallerOptions([object[]]$Tokens, [string[]]$ValueNames, [string[]]$SwitchNames, [string[]]$Shown) {
    $options = @{}
    $given = @{}
    foreach ($n in $ValueNames) { $options[$n] = '' }
    foreach ($n in $SwitchNames) { $options[$n] = $false }
    $all = @($ValueNames) + @($SwitchNames)
    $hint = "Options: " + ((@($Shown) | ForEach-Object { "-$_" }) -join ', ') + ". Nothing was installed."
    $i = 0
    $count = @($Tokens).Count
    while ($i -lt $count) {
        $token = [string]$Tokens[$i]; $i++
        if ($token -notmatch '^-([A-Za-z]+)(:(.*))?$') {
            throw "Unexpected argument '$token': every option is a dash and a name, then its value. $hint"
        }
        $name = $Matches[1]; $hasInline = [bool]$Matches[2]; $inline = [string]$Matches[3]
        $known = $all | Where-Object { $_ -ieq $name } | Select-Object -First 1
        if (-not $known) { throw "Unknown option -$name. $hint" }
        $given[$known] = $true
        if ($SwitchNames -contains $known) {
            $value = 'true'
            if ($hasInline) {
                if ($inline -ne '') { $value = $inline }
                elseif ($i -lt $count) { $value = [string]$Tokens[$i]; $i++ }
            }
            $options[$known] = ($value -notmatch '^(false|0|\$false)$')
            continue
        }
        if ($hasInline -and $inline -ne '') { $options[$known] = $inline; continue }
        $next = $null
        if ($i -lt $count) { $next = $Tokens[$i] }
        $nextIsOption = ($next -is [string]) -and ($next -match '^-([A-Za-z]+):?$') -and [bool]($all | Where-Object { $_ -ieq $Matches[1] })
        if ($null -eq $next -or $nextIsOption) { throw "Option -$known needs a value. $hint" }
        # An unquoted list (a,b) arrives as an array: it is one comma separated value.
        $options[$known] = if ($next -is [array]) { $next -join ',' } else { [string]$next }
        $i++
    }
    $options['Given'] = $given
    return $options
}

# A port option: empty (not given) is 0; anything else must be a number from 1 to 65535.
function ConvertTo-Port([string]$Option, [string]$Value) {
    if ($Value -eq '') { return 0 }
    if ($Value -notmatch '^[0-9]{1,5}$' -or [int]$Value -lt 1 -or [int]$Value -gt 65535) {
        throw "$Option '$Value' is not a port (a number from 1 to 65535). Nothing was installed."
    }
    return [int]$Value
}

function Read-Options {
    # The reader images are gone: engine parsers are packages the agent downloads on demand (lane PD-7).
    foreach ($token in @($script:InstallerTokens)) {
        if ("$token" -match '^-(Readers|AddReader)(:.*)?$') {
            throw "-$($Matches[1]) is no longer an option: the SQL readers are engine packages now, downloaded by the agent when an engine is picked in a connection form. Nothing was installed."
        }
    }
    $valueNames  = @('Mode', 'HostName', 'ApiKey', 'OrchestratorUrl', 'GithubToken', 'GithubUser', 'Proxy', 'NoProxy', 'CaFile', 'HttpsPort', 'AgentPort', 'UpgradeSchedule')
    $switchNames = @('NoPull', 'NoFirewall', 'Upgrade', 'Replace', 'Unattended')
    $internal    = @('SecretsFile', 'LogFile', 'InstallUser')
    $read = Read-InstallerOptions $script:InstallerTokens ($valueNames + $internal) $switchNames ($valueNames + $switchNames)
    foreach ($name in @('Mode', 'HostName', 'ApiKey', 'OrchestratorUrl', 'GithubToken', 'Proxy', 'NoProxy', 'CaFile', 'UpgradeSchedule', 'SecretsFile', 'LogFile', 'InstallUser') + $switchNames) {
        Set-Variable -Scope Script -Name $name -Value $read[$name]
    }
    if ($read.GithubUser) { $script:GithubUser = $read.GithubUser }
    $script:NoProxyGiven = $read.Given.ContainsKey('NoProxy')
    $script:HttpsPort = ConvertTo-Port '-HttpsPort' $read.HttpsPort
    $script:AgentPort = ConvertTo-Port '-AgentPort' $read.AgentPort
    if ($Mode -and @('localhost', 'managed', 'custom', 'ip') -notcontains $Mode) {
        throw "-Mode '$Mode' is not a mode. Use localhost, managed, custom or ip. Nothing was installed."
    }
    if ($UpgradeSchedule -and @('on', 'off') -notcontains $UpgradeSchedule) {
        throw "-UpgradeSchedule takes on or off. Nothing was changed."
    }
    if ($UpgradeSchedule -and ($read.Given.Count -gt 1)) {
        throw "-UpgradeSchedule is used on its own (it changes nothing else of the install). Nothing was changed."
    }
    if ($Unattended -and -not $Upgrade) { throw "-Unattended goes with -Upgrade. Nothing was installed." }
    if ($Unattended -and $NoPull) { throw "-Unattended pulls the images; leave out -NoPull. Nothing was installed." }
}

$ErrorActionPreference = 'Stop'
$script:NoProxyGiven = $false
$script:ProxyResolved = $false
$script:HttpsProxyValue = ""
$script:HttpProxyValue = ""
$script:NoProxyValue = ""
# The exit code of a failure that is not the general 1 (4: a published port is in use).
$script:FailExit = 0

# A proxy URL without its user name and password, for messages.
function Hide-Credentials([string]$Url) { return ($Url -replace '(://)[^/@]*@', '$1***@') }

function Assert-ProxyUrl([string]$What, [string]$Value) {
    if (-not $Value) { return }
    if ($Value -notmatch '^https?://') { throw "$What must be a URL that starts with http:// or https:// (for example http://proxy.example.com:3128)" }
    if ($Value -match '[\s$''"`]') { throw "$What holds a space, a quote or a `$ sign; write such characters of the user name or password percent-encoded (%24 for `$)" }
}

# Whether Docker answers. Through cmd: with $ErrorActionPreference = 'Stop', PowerShell 5 turns a redirected
# stderr line of a native command into a terminating error.
function Test-DockerUp {
    if (-not (Get-Command docker -ErrorAction SilentlyContinue)) { return $false }
    cmd /c "docker info >nul 2>&1"
    return ($LASTEXITCODE -eq 0)
}

function Test-PortInUse([int]$Port) {
    try {
        if (Get-Command Get-NetTCPConnection -ErrorAction SilentlyContinue) {
            return [bool](Get-NetTCPConnection -State Listen -LocalPort $Port -ErrorAction SilentlyContinue)
        }
    } catch { }
    try {
        $listeners = [System.Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpListeners()
        return [bool]($listeners | Where-Object { $_.Port -eq $Port })
    } catch { return $false }
}

# Best effort: who holds a port.
function Get-PortHolder([int]$Port, [bool]$DockerUp) {
    if ($DockerUp) {
        $name = cmd /c "docker ps --filter publish=$Port --format {{.Names}} 2>nul" | Select-Object -First 1
        if ($name) { return "the Docker container $name" }
    }
    try {
        $conn = Get-NetTCPConnection -State Listen -LocalPort $Port -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($conn) {
            $proc = Get-Process -Id $conn.OwningProcess -ErrorAction SilentlyContinue
            if ($proc) { return "$($proc.ProcessName) (pid $($proc.Id))" }
        }
    } catch { }
    return ""
}

# The folder of ANOTHER installation that a running mgx-traefik belongs to, read from the container's labels
# (key=value, comma separated, as "docker ps --format {{.Labels}}" prints them); empty when the container is this
# folder's, or does not say. Folders are compared as Windows compares them: full path, any letter case.
function Get-OtherInstallDir([string]$Labels, [string]$RepoRoot) {
    if ($Labels -notmatch '(^|,)com\.docker\.compose\.project\.working_dir=([^,]+)') { return "" }
    $theirs = $Matches[2].Trim()
    try {
        $a = [System.IO.Path]::GetFullPath($theirs).TrimEnd('\', '/')
        $b = [System.IO.Path]::GetFullPath($RepoRoot).TrimEnd('\', '/')
    } catch { return "" }
    if ($a -ieq $b) { return "" }
    return $theirs
}

# S-1-5-32-544 = Administrators, S-1-5-18 = SYSTEM (names differ per Windows language, the ids do not).
function Protect-File([string]$Path, [string]$User) {
    $grants = @('*S-1-5-32-544:F', '*S-1-5-18:F')
    if ($User) { $grants = @("${User}:F") + $grants }
    & icacls $Path /inheritance:r /grant:r @grants | Out-Null
    if ($LASTEXITCODE -ne 0) { Write-Warning "Could not restrict access to $Path (icacls exit $LASTEXITCODE)" }
}

# The last value of a key in a KEY=value file; empty when the file or the key is not there.
# KEY=value files are read and written as UTF-8 without a byte-order mark: Windows PowerShell 5 reads with the
# machine's code page by default and "-Encoding ascii" turned every non-ASCII character of .env.example's comments
# into "?" (and a mark at the start of .env would become part of the first key for docker compose).
$script:Utf8NoBom = New-Object System.Text.UTF8Encoding $false
function Read-Lines([string]$Path) {
    if (-not (Test-Path $Path)) { return @() }
    return @([System.IO.File]::ReadAllLines((Resolve-Path -LiteralPath $Path).ProviderPath, $script:Utf8NoBom))
}
function Write-Lines([string]$Path, [string[]]$Lines) {
    $full = if (Test-Path $Path) { (Resolve-Path -LiteralPath $Path).ProviderPath } else { $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path) }
    [System.IO.File]::WriteAllLines($full, [string[]]@($Lines), $script:Utf8NoBom)
}

function Get-FileValue([string]$Path, [string]$Key) {
    if (-not (Test-Path $Path)) { return "" }
    $line = Read-Lines $Path | Where-Object { $_ -match "^$Key=" } | Select-Object -Last 1
    if ($null -eq $line) { return "" }
    return ([string]$line -replace "^$Key=", '').Trim()
}

# The released tag of an image: the default of its tag in the compose file (${AGENT_TAG:-1.0.0} -> 1.0.0); empty
# when the file, the tag or its default is not there (a compose file of before has ${AGENT_TAG:?...}).
function Get-ReleasedTag([string]$ComposeFile, [string]$Key) {
    if (-not (Test-Path $ComposeFile)) { return "" }
    $m = [regex]::Match((Get-Content -Raw $ComposeFile), '\$\{' + [regex]::Escape($Key) + ':-([^}]*)\}')
    if (-not $m.Success) { return "" }
    return $m.Groups[1].Value.Trim()
}

# A key of a KEY=value file set to a value / removed (Set-EnvVar / Remove-EnvVar below are .env's, inside the install).
function Set-FileValue([string]$Path, [string]$Key, [string]$Value) {
    $lines = @(Read-Lines $Path | Where-Object { $_ -notmatch "^$Key=" })
    $lines += "$Key=$Value"
    Write-Lines $Path $lines
}
function Remove-FileValue([string]$Path, [string]$Key) {
    if (-not (Test-Path $Path)) { return }
    Write-Lines $Path @(Read-Lines $Path | Where-Object { $_ -notmatch "^$Key=" })
}

# --- agent upgrade by drain in place (PD-9a design 4.2-4.5, PD-9b lane U-3) ---------------------------------------
# The running agent answers 'upgrade begin|status|health' and 'engines prefetch' (lane U-2) through its own binary in
# its container. Its control file exists only while an agent that has these verbs runs: it is checked before every
# verb, because an agent image without them would take the verb for its arguments and start a second agent process.
$script:AgentContainer   = 'mgx-agent'
$script:AgentCli         = '/app/agent/migratrix-agent'
$script:AgentControlFile = '/data/migratrix/upgrade-control.json'
$script:AgentLockInImage = '/app/agent/engines.lock.json'
$script:UpgradeTaskName  = 'Migratrix agent upgrade'
# How often the unattended run looks for a new release (design 4.4); the Upgrade button is seen within a minute.
$script:ReleaseCheckSeconds = 900
$script:ImageRepos = @{
    AGENT_TAG = 'mgx-agent'; RISK_TAG = 'mgx-risk-assessment'; SQL_ANALYSER_TAG = 'mgx-sql-analyser'
    JAVA_ANALYZER_TAG = 'mgx-java-analyzer'; PYTHON_ANALYZER_TAG = 'mgx-python-analyzer'
}
$script:UpgradeLockDir = ""
$script:UpgradeEnvFile = ""

function Test-AgentHasVerbs {
    $script:AgentContainer = Get-ContainerName 'agent'   # upgrade-only: mtx-agent of an earlier release (see below)
    cmd /c "docker exec $script:AgentContainer test -f $script:AgentControlFile >nul 2>&1"
    return ($LASTEXITCODE -eq 0)
}

# The agent's answer to a verb: Exit (0/1 as the verb answers, 2 when no agent answers) and its Lines.
function Invoke-AgentVerb([string]$Arguments) {
    if (-not (Test-AgentHasVerbs)) { return @{ Exit = 2; Lines = @('unreachable') } }
    $lines = @(cmd /c "docker exec $script:AgentContainer $script:AgentCli $Arguments 2>&1")
    return @{ Exit = $LASTEXITCODE; Lines = @($lines | ForEach-Object { "$_".TrimEnd() }) }
}

# The first line of 'upgrade status': idle, requested, draining, at-drain-limit, ready-to-swap, aborted, refused,
# or unreachable.
function Get-AgentUpgradeState {
    $answer = Invoke-AgentVerb 'upgrade status'
    if ($answer.Exit -eq 2 -or $answer.Lines.Count -eq 0) { return 'unreachable' }
    return ([string]$answer.Lines[0]).Trim()
}

# --- UPGRADE-ONLY: installs of the releases before the mgx- names (remove once no install runs them) ---------------
# Until 2026-12 the containers and volumes were named mtx-* (mtx-agent, mtx-traefik, <project>_mtx-data,
# <project>_mtx-engine-packages). This block is the only place that knows those names. It lets -Upgrade, the
# scheduled runner and a re-run in the same folder take such an install over: the old container names are
# recognised, and the data volumes are copied once into the mgx-* ones before the new containers start. The engine
# packages are copied too, not downloaded again: the new agent's start check wants its engines, and a copy needs
# neither the registry nor the time a download takes. The old volumes are never deleted: a rollback starts the
# earlier release's compose file, which names them, on its untouched data. As migratrix-install.sh.
$script:OldVolumes = [ordered]@{ 'mtx-data' = 'mgx-data'; 'mtx-engine-packages' = 'mgx-engine-packages' }
$script:CopyMark = '.mgx-copy-incomplete'
$script:VolumesCopied = $false

# The running mgx-<base>, else a running mtx-<base>, else whichever of the two exists, else mgx-<base>.
function Get-ContainerName([string]$Base) {
    $running = @(cmd /c "docker ps --format {{.Names}} 2>nul" | ForEach-Object { "$_".Trim() })
    foreach ($name in @("mgx-$Base", "mtx-$Base")) { if ($running -contains $name) { return $name } }
    $all = @(cmd /c "docker ps -a --format {{.Names}} 2>nul" | ForEach-Object { "$_".Trim() })
    foreach ($name in @("mgx-$Base", "mtx-$Base")) { if ($all -contains $name) { return $name } }
    return "mgx-$Base"
}

# The Compose project of the install folder: its volumes are <project>_<name>.
function Get-ComposeProject([string]$RepoRoot, [string]$EnvFile) {
    $project = ""
    Push-Location $RepoRoot
    try {
        $json = (@(cmd /c "docker compose config --format json 2>nul") -join "`n")
        if ($json) { try { $project = [string]($json | ConvertFrom-Json).name } catch { } }
    } finally { Pop-Location }
    if (-not $project) { $project = Get-FileValue $EnvFile 'COMPOSE_PROJECT_NAME' }
    if (-not $project) { $project = ((Split-Path $RepoRoot -Leaf).ToLowerInvariant() -replace '[^a-z0-9_-]', '') }
    return $project
}

function Test-VolumeExists([string]$Volume) {
    cmd /c "docker volume inspect $Volume >nul 2>&1"
    return ($LASTEXITCODE -eq 0)
}

# Whether the volume holds the mark of a copy that did not finish.
function Test-CopyUnfinished([string]$Volume, [string]$Image) {
    cmd /c "docker run --rm --network none --user 0 --entrypoint sh -v ${Volume}:/to $Image -c `"test -f /to/$script:CopyMark`" >nul 2>&1"
    return ($LASTEXITCODE -eq 0)
}

# Whether this folder has an old volume at all / an old volume with no mgx-* volume yet (no image needed to ask).
function Test-OldVolumesPresent([string]$RepoRoot, [string]$EnvFile) {
    $project = Get-ComposeProject $RepoRoot $EnvFile
    foreach ($old in $script:OldVolumes.Keys) { if (Test-VolumeExists "${project}_$old") { return $true } }
    return $false
}
function Test-OldVolumesWaiting([string]$RepoRoot, [string]$EnvFile) {
    $project = Get-ComposeProject $RepoRoot $EnvFile
    foreach ($old in $script:OldVolumes.Keys) {
        if ((Test-VolumeExists "${project}_$old") -and -not (Test-VolumeExists "${project}_$($script:OldVolumes[$old])")) { return $true }
    }
    return $false
}

# Copies each old volume of the folder into its mgx-* volume, once. True when there was nothing to copy or every copy
# finished; false (said) otherwise, with the earlier release's containers started again. Safe to run again: a copy
# that did not finish leaves its mark, and the next run empties that volume and copies afresh; a finished copy (no
# mark) is never copied over.
function Invoke-OldVolumeMigration([string]$RepoRoot, [string]$EnvFile, [string]$Image) {
    $project = Get-ComposeProject $RepoRoot $EnvFile
    $todo = [ordered]@{}
    foreach ($oldName in $script:OldVolumes.Keys) {
        $old = "${project}_$oldName"; $new = "${project}_$($script:OldVolumes[$oldName])"
        if (-not (Test-VolumeExists $old)) { continue }
        if ((Test-VolumeExists $new) -and -not (Test-CopyUnfinished $new $Image)) { continue }
        $todo[$old] = $new
    }
    if ($todo.Count -eq 0) { return $true }
    Write-Host ""
    Write-Host "This installation was set up by an earlier release, whose containers and volumes are named mtx-*."
    Write-Host "Copying its data into the new volumes (once; the old volumes stay as they are)..."
    # Nothing may write to an old volume while it is copied: the containers that use one are stopped first.
    $stopped = @()
    foreach ($old in $todo.Keys) {
        foreach ($id in @(cmd /c "docker ps -q --filter volume=$old 2>nul")) {
            $id = "$id".Trim()
            if ($id -and $stopped -notcontains $id) { $stopped += $id }
        }
    }
    if ($stopped.Count -gt 0) {
        Write-Host "   Stopping the containers of the earlier release that use them..."
        cmd /c "docker stop -t 60 $($stopped -join ' ') >nul"
        if ($LASTEXITCODE -ne 0) {
            cmd /c "docker start $($stopped -join ' ') >nul 2>&1"
            Write-Host ""
            Write-Host "The containers of the earlier release could not be stopped, so their data was not copied." -ForegroundColor Red
            Write-Host "   Nothing was started on an empty volume, and the earlier release keeps running on its own data."
            return $false
        }
    }
    $copy = "set -e; touch /to/$script:CopyMark; find /to -mindepth 1 -maxdepth 1 ! -name $script:CopyMark -exec rm -rf {} +; cp -a /from/. /to/; rm -f /to/$script:CopyMark"
    foreach ($old in $todo.Keys) {
        $new = $todo[$old]
        Write-Host "   $old -> $new"
        $ok = Test-VolumeExists $new
        if (-not $ok) {
            cmd /c "docker volume create --label com.docker.compose.project=$project --label com.docker.compose.volume=$($new.Substring($project.Length + 1)) $new >nul"
            $ok = ($LASTEXITCODE -eq 0)
        }
        if ($ok) {
            # Not through cmd: its messages (a full disk, say) reach the person as they are.
            & docker run --rm --network none --user 0 --entrypoint sh -v "${old}:/from:ro" -v "${new}:/to" $Image -c $copy
            $ok = ($LASTEXITCODE -eq 0)
        }
        if (-not $ok) {
            if ($stopped.Count -gt 0) { cmd /c "docker start $($stopped -join ' ') >nul 2>&1" }
            Write-Host ""
            Write-Host "The data of the earlier release could not be copied into $new (see the message above)." -ForegroundColor Red
            Write-Host "   Nothing was started on an empty volume. The earlier release's data is untouched in $old, and its"
            Write-Host "   containers are started again on it. Free space or fix the cause, then run the installer again: the"
            Write-Host "   copy starts over."
            return $false
        }
    }
    $script:VolumesCopied = $true
    Write-Host "   Copied. The old volumes are kept; once the new version runs well you may remove them:"
    foreach ($old in $todo.Keys) { Write-Host "      docker volume rm $old" }
    return $true
}

# After a rollback onto the earlier release (whose compose file names the old volumes) the copies are out of date as
# soon as its agent writes again. They get the mark, so the next upgrade copies afresh.
function Set-CopiesStale([string]$RepoRoot, [string]$EnvFile, [string]$Image) {
    $project = Get-ComposeProject $RepoRoot $EnvFile
    foreach ($newName in $script:OldVolumes.Values) {
        $new = "${project}_$newName"
        if (-not (Test-VolumeExists $new)) { continue }
        cmd /c "docker run --rm --network none --user 0 --entrypoint sh -v ${new}:/to $Image -c `"touch /to/$script:CopyMark`" >nul 2>&1"
    }
}
# --- end of UPGRADE-ONLY ------------------------------------------------------------------------------------------

# One upgrade at a time on this machine (the Scheduled Task and a person's -Upgrade). The refreshed installer that
# the unattended run starts shares its parent's lock.
function Enter-UpgradeLock([string]$RepoRoot) {
    $dir = Join-Path $RepoRoot '.upgrade.lock'
    $pidFile = Join-Path $dir 'pid'
    try {
        New-Item -ItemType Directory -Path $dir -ErrorAction Stop | Out-Null
    } catch {
        $holder = "$(Get-Content $pidFile -ErrorAction SilentlyContinue | Select-Object -First 1)".Trim()
        if ($holder -and $holder -eq "$env:MIGRATRIX_UPGRADE_LOCK_PID") { return $true }
        $alive = $false
        if ($holder -match '^\d+$') { $alive = [bool](Get-Process -Id ([int]$holder) -ErrorAction SilentlyContinue) }
        if ($alive) { return $false }
        Remove-Item -Recurse -Force -ErrorAction SilentlyContinue $dir
        try { New-Item -ItemType Directory -Path $dir -ErrorAction Stop | Out-Null } catch { return $false }
    }
    Set-Content -Path $pidFile -Value "$PID"
    $script:UpgradeLockDir = $dir
    return $true
}

# --- the registry login of an image pull (as migratrix-install.sh "registry login and pull") ---------------------------
$script:RegistryCredentialRoute = '/api/agent-install/registry-credential'
$script:PullConfigDir = ""

# Asks the orchestrator for the registry login with the agent API key: @{ Status (the HTTP status, 0 when it was not
# reached); Body }. The key is in the request body, never on a command line; neither it nor the answer is printed.
function Request-RegistryCredential([string]$Url, [string]$Json, [string]$Proxy) {
    # Windows PowerShell 5.1 may offer TLS 1.0/1.1 only: TLS 1.2 is added to what is there, nothing is removed.
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    } catch { }
    $webArgs = @{ Uri = $Url; UseBasicParsing = $true; Method = 'Post'; ContentType = 'application/json'; Body = $Json; TimeoutSec = 30 }
    if ($Proxy) {
        # A proxy URL with a user and a password: the credentials go in -ProxyCredential, not in the URL.
        if ($Proxy -match '^(?<scheme>[a-z]+://)(?<user>[^:@/]*)(:(?<pass>[^@/]*))?@(?<rest>.*)$') {
            $webArgs['Proxy'] = $Matches.scheme + $Matches.rest
            $secure = New-Object System.Security.SecureString
            foreach ($c in ([Uri]::UnescapeDataString([string]$Matches.pass)).ToCharArray()) { $secure.AppendChar($c) }
            $webArgs['ProxyCredential'] = New-Object System.Management.Automation.PSCredential ([Uri]::UnescapeDataString($Matches.user)), $secure
        } else {
            $webArgs['Proxy'] = $Proxy
        }
    }
    try {
        $response = Invoke-WebRequest @webArgs
        return @{ Status = [int]$response.StatusCode; Body = [string]$response.Content }
    } catch {
        # A refusal: the status from the response, the body from ErrorDetails (read so on 5.1 and on 7).
        $status = 0
        if ($_.Exception.Response) { try { $status = [int]$_.Exception.Response.StatusCode } catch { $status = 0 } }
        $body = if ($_.ErrorDetails -and $_.ErrorDetails.Message) { [string]$_.ErrorDetails.Message } else { "" }
        return @{ Status = $status; Body = $body }
    }
}

# The throw-away Docker config with that one login in it, readable by the installing user, Administrators and SYSTEM
# only. Its folder is returned, and removed by Remove-PullConfig (and at the end of the run).
function New-PullConfig([string]$Registry, [string]$User, [string]$Password, [string]$InstallUser) {
    $dir = Join-Path $env:TEMP ("migratrix-pull-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $script:PullConfigDir = $dir
    $auth = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("${User}:$Password"))
    $file = Join-Path $dir 'config.json'
    [IO.File]::WriteAllText($file, ('{"auths":{"' + $Registry + '":{"auth":"' + $auth + '"}}}'), $script:Utf8NoBom)
    $auth = $null
    Protect-File $file $InstallUser
    Protect-File $dir $InstallUser
    return $dir
}

function Remove-PullConfig {
    if ($script:PullConfigDir) { Remove-Item -Recurse -Force -ErrorAction SilentlyContinue $script:PullConfigDir }
    $script:PullConfigDir = ""
}

# Each private image with core 'docker --config <throw-away> pull' (the compose plugin is not looked for in a
# temporary config folder), on the Docker endpoint of the current context: a temporary config has no contexts, so
# the endpoint is resolved first and given as DOCKER_HOST, and DOCKER_HOST is put back afterwards.
function Invoke-PrivateImagePull([string]$ConfigDir, [string]$Prefix, [string]$TagsFile) {
    $savedHost = $env:DOCKER_HOST
    $endpoint = $savedHost
    if (-not $endpoint) {
        # Through cmd, as elsewhere here: a redirected stderr line of docker would end the run under 'Stop'.
        $endpoint = "$(cmd /c 'docker context inspect --format "{{.Endpoints.docker.Host}}" 2>nul' | Select-Object -First 1)".Trim()
    }
    try {
        if ($endpoint) { $env:DOCKER_HOST = $endpoint }
        foreach ($key in @('AGENT_TAG', 'RISK_TAG', 'SQL_ANALYSER_TAG', 'JAVA_ANALYZER_TAG', 'PYTHON_ANALYZER_TAG')) {
            $image = "$Prefix$($script:ImageRepos[$key]):" + (Get-FileValue $TagsFile $key)
            Write-Host "Pulling $image"
            # Out-Host: docker's progress is shown, not returned as this function's result.
            & docker --config $ConfigDir pull $image | Out-Host
            if ($LASTEXITCODE -ne 0) { return $false }
        }
        return $true
    } finally {
        $env:DOCKER_HOST = $savedHost
    }
}

# The released files, downloaded into a temporary folder, checked against SHA256SUMS, then moved in. The compose file
# of the running install is kept for a rollback.
function Update-ReleaseFiles([string]$RepoRoot, [string]$Base, [string]$Proxy) {
    $webArgs = @{}
    if ($Proxy -and $Proxy -notmatch '://[^/]*@') { $webArgs['Proxy'] = $Proxy }
    $files = [ordered]@{ 'docker-compose.yml' = 'docker-compose.yml'; '.env.example' = '.env.example'
                         'migratrix-install.ps1' = 'scripts\migratrix-install.ps1' }
    $stage = Join-Path $env:TEMP ("migratrix-release-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path $stage | Out-Null
    try {
        try {
            Invoke-WebRequest -UseBasicParsing "$Base/SHA256SUMS" -OutFile (Join-Path $stage 'SHA256SUMS') @webArgs
        } catch { throw "Could not download $Base/SHA256SUMS; nothing was changed." }
        # 0 bytes with 200 is the release site while GitHub Pages publishes (2026-12-13): said as such, not as a mismatch.
        if ((Get-Item (Join-Path $stage 'SHA256SUMS')).Length -eq 0) {
            throw "$Base/SHA256SUMS came back empty: the release site returned an empty file, try again in a few minutes; nothing was changed."
        }
        $sums = @{}
        Get-Content (Join-Path $stage 'SHA256SUMS') | ForEach-Object {
            $parts = $_ -split '\s+', 2
            if ($parts.Count -eq 2) { $sums[$parts[1].TrimStart('*').Trim()] = $parts[0].ToLowerInvariant() }
        }
        foreach ($name in $files.Keys) {
            $dest = Join-Path $stage $name
            try { Invoke-WebRequest -UseBasicParsing "$Base/$name" -OutFile $dest @webArgs }
            catch { throw "Could not download $Base/$name; nothing was changed." }
            if ((Get-Item $dest).Length -eq 0) {
                throw "$Base/$name came back empty: the release site returned an empty file, try again in a few minutes; nothing was changed."
            }
            $got = (Get-FileHash -Algorithm SHA256 -Path $dest).Hash.ToLowerInvariant()
            if (-not $sums.ContainsKey($name)) {
                throw "$name has no line in the published checksum list ($Base/SHA256SUMS): the release is incomplete; nothing was changed."
            }
            if ($sums[$name] -ne $got) {
                throw "$name does not match its published checksum (download damaged or changed); nothing was changed."
            }
        }
        $running = Join-Path $RepoRoot 'docker-compose.yml'
        $previous = Join-Path $RepoRoot 'docker-compose.previous.yml'
        if ((Test-Path $running) -and -not (Test-Path $previous) -and
            (Get-FileHash $running).Hash -ne (Get-FileHash (Join-Path $stage 'docker-compose.yml')).Hash) {
            Copy-Item -Force $running $previous
        }
        foreach ($name in $files.Keys) {
            Move-Item -Force -Path (Join-Path $stage $name) -Destination (Join-Path $RepoRoot $files[$name])
        }
    } finally {
        Remove-Item -Recurse -Force -ErrorAction SilentlyContinue $stage
    }
}

# -UpgradeSchedule on|off: a Scheduled Task of this user, every minute. S4U: it runs without a window and whether
# or not the user is logged on, with no password stored (Docker Desktop must be running for it to do anything).
function Set-UpgradeSchedule([string]$RepoRoot, [string]$EnvFile, [string]$State) {
    $installer = Join-Path $RepoRoot 'scripts\migratrix-install.ps1'
    $logDir = Join-Path $RepoRoot 'logs'
    $log = Join-Path $logDir 'upgrade.log'
    Unregister-ScheduledTask -TaskName $script:UpgradeTaskName -Confirm:$false -ErrorAction SilentlyContinue
    if ($State -eq 'on') {
        New-Item -ItemType Directory -Force -Path $logDir | Out-Null
        $run = "powershell -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$installer`" -Upgrade -Unattended >> `"$log`" 2>&1"
        $action = New-ScheduledTaskAction -Execute 'cmd.exe' -Argument "/c $run" -WorkingDirectory $RepoRoot
        $trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 1) `
            -RepetitionDuration (New-TimeSpan -Days 3650)
        # IgnoreNew: a run that is still going (a drain) is not started twice. No time limit: a drain may wait long.
        $settings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero) `
            -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
        $principal = New-ScheduledTaskPrincipal -UserId ([Security.Principal.WindowsIdentity]::GetCurrent().Name) `
            -LogonType S4U -RunLevel Limited
        Register-ScheduledTask -TaskName $script:UpgradeTaskName -Action $action -Trigger $trigger -Settings $settings `
            -Principal $principal -Description 'Migratrix agent upgrade runner (migratrix-install.ps1 -Upgrade -Unattended)' | Out-Null
        # The release address of this install, for the task (which has no environment of its own).
        $base = if ($env:MIGRATRIX_BASE_URL) { $env:MIGRATRIX_BASE_URL } else { 'https://get.migratrix.com' }
        Set-FileValue $EnvFile 'MIGRATRIX_RELEASE_URL' $base.TrimEnd('/')
        Write-Host "Upgrade runner on: Scheduled Task '$script:UpgradeTaskName', every minute." -ForegroundColor Green
        Write-Host "   It looks every minute whether someone pressed Upgrade in Settings > Agents, and every 15 minutes whether a"
        Write-Host "   new release is out (then it pulls it ahead, so an upgrade takes seconds). Whether it upgrades on its own is"
        Write-Host "   your choice in Settings > Agents > Updates: manual by default; automatic only in the window you set there."
        Write-Host "   Its log: $log.   Off again: -UpgradeSchedule off"
    } else {
        Write-Host "Upgrade runner off: the Scheduled Task '$script:UpgradeTaskName' is removed." -ForegroundColor Green
    }
    Set-FileValue $EnvFile 'MIGRATRIX_UPGRADE_SCHEDULE' $State
}

function Test-PreviousTags([string]$EnvFile) {
    foreach ($key in $script:ImageRepos.Keys) { if (Get-FileValue $EnvFile "${key}_PREVIOUS") { return $true } }
    return $false
}

# Every container on the versions .env names; Traefik and the Risk Assessment API restart plainly in the same step
# (O-U12). False when docker compose failed.
function Invoke-ComposeUp([string]$RepoRoot) {
    Push-Location $RepoRoot
    try { cmd /c "docker compose up -d --remove-orphans 2>&1" | ForEach-Object { Write-Host "   $_" } } finally { Pop-Location }
    return ($LASTEXITCODE -eq 0)
}

# Step 6: true once the agent answers 'active' (crash recovery ran, engines synced, analyser contract, registered).
# 5 minutes; 15 when only the orchestrator is missing (O-U7), and it says so. -Previous (a rollback): a previous
# version from before the drain has no health verb, so its container running for 2 minutes is taken as started.
function Wait-AgentHealthy([string]$Version, [switch]$Previous) {
    $limit = 300; $waited = 0; $said = $false
    $script:HealthFailing = "no answer"
    while ($waited -lt $limit) {
        $answer = Invoke-AgentVerb 'upgrade health'
        if ($answer.Exit -eq 0) {
            $active = ("$($answer.Lines[0])" -replace '^active ', '').Trim().TrimStart('v')
            if ($active -eq $Version -or $active.StartsWith("$Version.") -or $active.StartsWith("$Version-") -or $active.StartsWith("$Version+")) { return $true }
            if ($Version -notmatch '^[0-9a-f]{40}$') {
                Write-Warning "The agent reports version '$active' and its image tag is $Version; taken as started."
            }
            return $true
        }
        if ($answer.Exit -eq 2) {
            $script:HealthFailing = "the agent is not up yet"
            if ($Previous -and $waited -ge 120) {
                $running = "$(cmd /c "docker inspect -f {{.State.Running}} $script:AgentContainer 2>nul")".Trim()
                if ($running -eq 'true') {
                    Write-Host "   The previous agent runs (a version without the health check: taken as started)."
                    return $true
                }
            }
        } else {
            $failing = @($answer.Lines | Where-Object { $_ -match '^- ' } | ForEach-Object { $_.Substring(2) })
            $script:HealthFailing = $failing -join '; '
            $others = @($failing | Where-Object { $_ -notmatch '^registered:' })
            if (-not $said -and $failing.Count -gt 0 -and $others.Count -eq 0) {
                $said = $true; $limit = 900
                Write-Host "   The new agent is up but has not reached the orchestrator yet: waiting up to 15 minutes before rolling back."
            }
        }
        Start-Sleep -Seconds 5
        $waited += 5
    }
    return $false
}

# Step 7: the previous tags leave .env, their images leave the machine.
function Complete-Upgrade([string]$RepoRoot, [string]$EnvFile, [string]$RegistryPrefix) {
    foreach ($key in $script:ImageRepos.Keys) {
        $prev = Get-FileValue $EnvFile "${key}_PREVIOUS"
        if (-not $prev) { continue }
        Remove-FileValue $EnvFile "${key}_PREVIOUS"
        if ($prev -ne (Get-FileValue $EnvFile $key)) {
            cmd /c "docker image rm ${RegistryPrefix}$($script:ImageRepos[$key]):$prev >nul 2>&1"
        }
    }
    Remove-FileValue $EnvFile 'MIGRATRIX_UPGRADE_FAILED'
    Remove-Item -Force -ErrorAction SilentlyContinue (Join-Path $RepoRoot 'docker-compose.previous.yml')
}

# Design 4.3: the previous versions back (their images are still here), then their health. Ends the run: exit 5
# when the previous version runs again, 6 when the rollback failed too.
function Invoke-Rollback([string]$RepoRoot, [string]$EnvFile, [string]$Target, [string]$Why, [string]$RegistryPrefix) {
    Write-Host ""
    Write-Host "The new version did not pass its start checks: $Why" -ForegroundColor Yellow
    Write-Host "Rolling back to the previous versions..."
    $newAgentImage = "${RegistryPrefix}mgx-agent:" + (Get-FileValue $EnvFile 'AGENT_TAG')
    foreach ($key in $script:ImageRepos.Keys) {
        $prev = Get-FileValue $EnvFile "${key}_PREVIOUS"
        if ($prev) { Set-FileValue $EnvFile $key $prev }
    }
    $previousCompose = Join-Path $RepoRoot 'docker-compose.previous.yml'
    if (Test-Path $previousCompose) { Copy-Item -Force $previousCompose (Join-Path $RepoRoot 'docker-compose.yml') }
    # Upgrade-only: back onto an earlier release that names the mtx-* volumes, the mgx-* copies go out of date.
    if (Select-String -Path (Join-Path $RepoRoot 'docker-compose.yml') -SimpleMatch 'mtx-data:' -Quiet) { Set-CopiesStale $RepoRoot $EnvFile $newAgentImage }
    Set-FileValue $EnvFile 'MIGRATRIX_UPGRADE_FAILED' $Target
    $previousAgent = (Get-FileValue $EnvFile 'AGENT_TAG').TrimStart('v')
    if ((Invoke-ComposeUp $RepoRoot) -and (Wait-AgentHealthy $previousAgent -Previous)) {
        foreach ($key in $script:ImageRepos.Keys) { Remove-FileValue $EnvFile "${key}_PREVIOUS" }
        Remove-Item -Force -ErrorAction SilentlyContinue $previousCompose
        $script:FailExit = 5
        throw "The upgrade to $Target failed and was rolled back: $Why. The previous version $previousAgent runs again and takes up the waiting work. The scheduled runner does not try $Target again; to try it once more, press Upgrade in Settings > Agents or run '$(Join-Path $RepoRoot 'scripts\migratrix-install.ps1') -Upgrade' (it fetches the published release again first). 'docker compose logs agent' in $RepoRoot shows why the new agent did not start."
    }
    Write-Host "The containers of this installation now:"
    Push-Location $RepoRoot
    try { cmd /c "docker compose ps --all 2>nul" | ForEach-Object { Write-Host "   $_" } } finally { Pop-Location }
    $script:FailExit = 6
    throw "The upgrade to $Target failed ($Why), and the rollback failed too ($script:HealthFailing). The agent's work waits in the queue until an agent runs. 'docker compose logs agent' in $RepoRoot shows why; contact Migratrix support with it."
}

function Install-Migratrix {
    $RepoRoot     = Split-Path $PSScriptRoot -Parent
    $EnvFile      = Join-Path $RepoRoot '.env'
    $ComposeFile  = Join-Path $RepoRoot 'docker-compose.yml'

    # --- -UpgradeSchedule on|off: the runner of the Upgrade button and the update window, on its own -------------
    if ($UpgradeSchedule) {
        if (-not (Get-FileValue $EnvFile 'MIGRATRIX_API_KEY')) {
            throw "There is no installed agent in $RepoRoot (no .env with a key): install it first."
        }
        Set-UpgradeSchedule $RepoRoot $EnvFile $UpgradeSchedule
        $script:InstallExit = 0
        return
    }

    # --- -Unattended: the Scheduled Task's run ---------------------------------------------------------------------
    # Every minute: nothing to do unless the agent says someone pressed Upgrade (requested), an upgrade is under way,
    # or the release check is due. Then the released files are fetched (checked) and the fresh installer runs on.
    if ($Unattended) {
        $script:InstallExit = 0
        if (-not (Test-DockerUp)) { return }
        if (-not (Enter-UpgradeLock $RepoRoot)) { return }
        if ($env:MIGRATRIX_UPGRADE_REFRESHED -ne '1') {
            $state = Get-AgentUpgradeState
            $due = $state -in @('requested', 'draining', 'at-drain-limit', 'ready-to-swap')
            $stamp = Join-Path $RepoRoot '.upgrade-last-check'
            $last = 0
            if (Test-Path $stamp) { [long]::TryParse("$(Get-Content $stamp | Select-Object -First 1)".Trim(), [ref]$last) | Out-Null }
            $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
            if ($now - $last -ge $script:ReleaseCheckSeconds) { $due = $true }
            if (-not $due) { return }
            Write-Host ""
            Write-Host "=== $([DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')) unattended upgrade run (agent: $state)"
            Set-Content -Path $stamp -Value "$now"
            $base = if ($env:MIGRATRIX_BASE_URL) { $env:MIGRATRIX_BASE_URL } else { Get-FileValue $EnvFile 'MIGRATRIX_RELEASE_URL' }
            if (-not $base) { $base = 'https://get.migratrix.com' }
            Update-ReleaseFiles $RepoRoot $base.TrimEnd('/') (Get-FileValue $EnvFile 'MIGRATRIX_HTTPS_PROXY')
            $env:MIGRATRIX_UPGRADE_REFRESHED = '1'
            $env:MIGRATRIX_UPGRADE_LOCK_PID = "$PID"
            $fresh = Join-Path $RepoRoot 'scripts\migratrix-install.ps1'
            cmd /c "powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$fresh`" -Upgrade -Unattended 2>&1" | ForEach-Object { Write-Host $_ }
            $script:InstallExit = $LASTEXITCODE
            return
        }
        $script:InstallExit = 1
    }

    # --- -Upgrade run by hand: the published release first -----------------------------------------------------------
    # The released set is the defaults of docker-compose.yml, so an upgrade must look at the PUBLISHED compose file, not
    # the one in this folder: run as "scripts\migratrix-install.ps1 -Upgrade" from the install it used to compare the
    # install with itself, say "Already on the released versions" and stay on the old version (installer tests,
    # 2026-12-14), also after a rollback, which puts the previous compose file back. So, as the Scheduled Task's run
    # does: the released files are fetched (each checked against SHA256SUMS, an empty one refused, see
    # Update-ReleaseFiles) and the fresh installer runs on, with the same options. The bootstrap (install.ps1) has
    # fetched them already and says so with MIGRATRIX_UPGRADE_REFRESHED=1. An upgrade never runs elevated, so the
    # fresh installer runs as this user, in this window. Taken before anything is fetched: the lock.
    if ($Upgrade -and -not $Unattended -and $env:MIGRATRIX_UPGRADE_REFRESHED -ne '1') {
        if ($Mode -or $HostName -or $ApiKey -or $OrchestratorUrl) {
            throw "-Upgrade keeps the settings of the install; leave out -Mode, -HostName, -ApiKey and -OrchestratorUrl"
        }
        if (-not (Get-FileValue $EnvFile 'MIGRATRIX_API_KEY') -or (Get-FileValue $EnvFile 'MIGRATRIX_MODE') -notin @('localhost', 'managed', 'custom', 'ip')) {
            throw "There is no installed agent in $RepoRoot to upgrade (no .env with a key and a mode). Run the installer without -Upgrade to install one."
        }
        if (-not (Enter-UpgradeLock $RepoRoot)) {
            throw "Another upgrade of this install is running (the Scheduled Task, or another window): wait for it, or follow it in $(Join-Path $RepoRoot 'logs\upgrade.log')."
        }
        $base = if ($env:MIGRATRIX_BASE_URL) { $env:MIGRATRIX_BASE_URL } else { Get-FileValue $EnvFile 'MIGRATRIX_RELEASE_URL' }
        if (-not $base) { $base = 'https://get.migratrix.com' }
        $base = $base.TrimEnd('/')
        Write-Host "Fetching the published release from $base..."
        try {
            Update-ReleaseFiles $RepoRoot $base (Get-FileValue $EnvFile 'MIGRATRIX_HTTPS_PROXY')
        } catch {
            throw "$($_.Exception.Message) Nothing was upgraded: the install runs on as it was. Run the same command again later."
        }
        Write-Host "  release files checked against $base/SHA256SUMS"
        $fresh = Join-Path $RepoRoot 'scripts\migratrix-install.ps1'
        # The options as given; an unquoted list (a,b) arrives as an array and is one comma separated value.
        $forward = @($script:InstallerTokens | ForEach-Object { if ($_ -is [array]) { $_ -join ',' } else { [string]$_ } })
        $hadRefreshed = $env:MIGRATRIX_UPGRADE_REFRESHED
        $hadLockPid = $env:MIGRATRIX_UPGRADE_LOCK_PID
        try {
            $env:MIGRATRIX_UPGRADE_REFRESHED = '1'
            $env:MIGRATRIX_UPGRADE_LOCK_PID = "$PID"
            & powershell -NoProfile -ExecutionPolicy Bypass -File $fresh @forward
            $script:InstallExit = $LASTEXITCODE
        } finally {
            $env:MIGRATRIX_UPGRADE_REFRESHED = $hadRefreshed
            $env:MIGRATRIX_UPGRADE_LOCK_PID = $hadLockPid
        }
        return
    }

    # --- the released image versions -------------------------------------------
    # Read before anything is written: a set that is missing or not made of fixed tags stops the install.
    $imageKeys = @('AGENT_TAG', 'RISK_TAG', 'SQL_ANALYSER_TAG', 'JAVA_ANALYZER_TAG', 'PYTHON_ANALYZER_TAG')
    if (-not (Test-Path $ComposeFile)) {
        throw "$ComposeFile (it names the released image versions) is missing. Run the install command again: & ([scriptblock]::Create((irm https://get.migratrix.com/install.ps1))) ..."
    }
    $released = @{}
    foreach ($key in $imageKeys) {
        $value = Get-ReleasedTag $ComposeFile $key
        # A version X.Y.Z, or the commit an image was built from. Never a tag that moves.
        if ($value -cnotmatch '^(v?[0-9]+\.[0-9]+\.[0-9]+|[0-9a-f]{40})$') {
            throw "The default of $key in $ComposeFile is '$value', not a released version. Run the install command again; if it repeats, contact Migratrix support. Nothing was installed."
        }
        $released[$key] = $value
    }

    # --- upgrade: the settings of the install that is already here ---------------
    if ($Upgrade) {
        if ($Mode -or $HostName -or $ApiKey -or $OrchestratorUrl) {
            throw "-Upgrade keeps the settings of the install; leave out -Mode, -HostName, -ApiKey and -OrchestratorUrl"
        }
        $script:ApiKey   = Get-FileValue $EnvFile 'MIGRATRIX_API_KEY'
        $savedMode       = Get-FileValue $EnvFile 'MIGRATRIX_MODE'
        $script:HostName = Get-FileValue $EnvFile 'AGENT_HOST'
        if (-not $ApiKey -or $savedMode -notin @('localhost', 'managed', 'custom', 'ip')) {
            throw "There is no installed agent in $RepoRoot to upgrade (no .env with a key and a mode). Run the installer without -Upgrade to install one."
        }
        $script:Mode = $savedMode
        if (-not $Unattended -and -not (Enter-UpgradeLock $RepoRoot)) {
            throw "Another upgrade of this install is running (the Scheduled Task, or another window): wait for it, or follow it in $(Join-Path $RepoRoot 'logs\upgrade.log')."
        }
    }

    # -Replace on a machine that already holds an install is about that install: what the command leaves out (the
    # mode with its host, the key) is read from it, as -Upgrade does. Without this a bare -Replace on a server
    # stopped at "choose a mode" although the mode was already chosen (onboarding trials, round 5).
    if ($Replace -and -not $Upgrade -and (Test-Path $EnvFile)) {
        if (-not $Mode) {
            $savedMode = Get-FileValue $EnvFile 'MIGRATRIX_MODE'
            if ($savedMode -in @('localhost', 'managed', 'custom', 'ip')) {
                $script:Mode = $savedMode
                if (-not $HostName) { $script:HostName = Get-FileValue $EnvFile 'AGENT_HOST' }
            }
        }
        if (-not $ApiKey -and -not $env:MIGRATRIX_API_KEY) { $script:ApiKey = Get-FileValue $EnvFile 'MIGRATRIX_API_KEY' }
    }

    # --- secrets handed over by the non-elevated run ---------------------------
    if ($SecretsFile) {
        if (-not (Test-Path $SecretsFile)) { throw "The installer's hand-over file is missing; run the installer again." }
        $handed = Get-Content -Raw -Path $SecretsFile | ConvertFrom-Json
        Remove-Item -Force $SecretsFile
        if ($handed.ApiKey)      { $script:ApiKey = [string]$handed.ApiKey }
        if ($handed.GithubToken) { $script:GithubToken = [string]$handed.GithubToken }
        # The proxy was worked out by the first run: the elevated one does not have its environment, and a proxy
        # URL may hold a password, so it does not travel on the command line.
        if ($handed.ProxyResolved) {
            $script:ProxyResolved   = $true
            $script:HttpsProxyValue = [string]$handed.HttpsProxy
            $script:HttpProxyValue  = [string]$handed.HttpProxy
            $script:NoProxyValue    = [string]$handed.NoProxy
        }
    }

    # --- mode: no default on a server -----------------------------------------
    if (-not $Mode) {
        $isServer = $false
        try { $isServer = ((Get-CimInstance Win32_OperatingSystem).ProductType -ne 1) } catch { }
        if ($isServer) {
            throw @"
This is Windows Server: the default mode (localhost) would give an agent that only a browser on this machine could reach. Choose how the agent is reached:
  -Mode managed                           Migratrix assigns a public name and certificate
  -Mode custom -HostName <your domain>    your own name; upload its certificate in Settings > Agents
  -Mode ip -HostName <address>            this machine's address; upload its certificate in Settings > Agents
(-Mode localhost still installs the local-only setup, if that is what you want.)
"@
        }
        $script:Mode = "localhost"
    }

    # --- host defaulting / validation per mode ---------------------------------
    switch ($Mode) {
        "localhost" { if (-not $HostName) { $script:HostName = "agent.localhost" } }
        { $_ -in "custom", "ip" } { if (-not $HostName) { throw "-HostName is required for -Mode $Mode" } }
        "managed" { } # hostname assigned by Migratrix at registration
    }

    # --- the agent key: option, environment, or a prompt that does not echo -----
    if (-not $ApiKey -and $env:MIGRATRIX_API_KEY) { $script:ApiKey = $env:MIGRATRIX_API_KEY }
    if (-not $GithubToken -and $env:MIGRATRIX_GITHUB_TOKEN) { $script:GithubToken = $env:MIGRATRIX_GITHUB_TOKEN }
    if (-not $ApiKey -and [Environment]::UserInteractive -and -not $SecretsFile) {
        # A session that cannot prompt (-NonInteractive, a scheduled task) falls through to the sentence below,
        # not to PowerShell's own "Read and Prompt functionality is not available".
        $secure = $null
        try { $secure = Read-Host -AsSecureString "Migratrix agent API key (Settings > Agents in the Platform; input is hidden)" } catch { }
        if ($secure) {
            $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
            try { $script:ApiKey = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) }
            finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
        }
    }
    if (-not $ApiKey) { throw "No agent API key: pass -ApiKey <key>, or set MIGRATRIX_API_KEY (the key is in Settings > Agents in the Platform). Nothing was installed." }

    # Placeholders copied from an example are refused before anything is installed or written.
    if ($ApiKey -match 'xxxx' -or $ApiKey -match '^<.*>$' -or $ApiKey -eq 'mgx_xxx') {
        throw "The API key is a placeholder; copy the real key from Settings > Agents in the Platform"
    }
    if ($GithubToken -match 'xxxx' -or $GithubToken -match '^<.*>$') {
        throw "-GithubToken is a placeholder; leave it out (the installer gets the registry login from Migratrix with the agent key), or pass the token Migratrix gave you"
    }

    # --- outgoing proxy ----------------------------------------------------------
    # The option, then the environment the installer runs in, then what an earlier run wrote to .env.
    if (-not $ProxyResolved) {
        if ($Proxy -eq 'none') {
            # no proxy: also drops what .env held
        } elseif ($Proxy) {
            $script:HttpsProxyValue = $Proxy; $script:HttpProxyValue = $Proxy
        } else {
            $script:HttpsProxyValue = [string]$env:HTTPS_PROXY
            $script:HttpProxyValue  = [string]$env:HTTP_PROXY
            if (-not $HttpsProxyValue -and -not $HttpProxyValue) {
                $script:HttpsProxyValue = Get-FileValue $EnvFile 'MIGRATRIX_HTTPS_PROXY'
                $script:HttpProxyValue  = Get-FileValue $EnvFile 'MIGRATRIX_HTTP_PROXY'
            }
        }
        Assert-ProxyUrl "The HTTPS proxy" $HttpsProxyValue
        Assert-ProxyUrl "The HTTP proxy" $HttpProxyValue
        if ($HttpsProxyValue -or $HttpProxyValue) {
            $list = if ($NoProxyGiven) { $NoProxy } elseif ($env:NO_PROXY) { [string]$env:NO_PROXY } else { Get-FileValue $EnvFile 'MIGRATRIX_NO_PROXY' }
            $list = $list -replace '[\s$''"`]', ''
            # The other containers are reached by name, never through the proxy.
            $names = @()
            # 'sqlglot' (the analyser's container name before mgx-sql-analyser) is dropped from a list an earlier install wrote.
            foreach ($name in (@($list -split ',' | Where-Object { $_.Trim() -ne 'sqlglot' }) + @('localhost', '127.0.0.1', 'risk-assessment', 'mgx-sql-analyser', 'java-analyzer', 'python-analyzer', 'host.docker.internal'))) {
                if ($name -and ($names -notcontains $name)) { $names += $name }
            }
            $script:NoProxyValue = $names -join ','
        }
        $script:ProxyResolved = $true
    }

    # --- extra CA (a proxy that inspects TLS) ------------------------------------
    if (-not $CaFile -and $env:MIGRATRIX_EXTRA_CA_FILE) { $script:CaFile = $env:MIGRATRIX_EXTRA_CA_FILE }
    if ($CaFile -and $CaFile -ne 'none') {
        if (-not (Test-Path -PathType Leaf $CaFile)) { throw "-CaFile: $CaFile does not exist" }
        $script:CaFile = (Resolve-Path $CaFile).Path
        if (-not (Select-String -Path $CaFile -SimpleMatch '-----BEGIN CERTIFICATE-----' -Quiet)) {
            throw "-CaFile: $CaFile is not a PEM certificate file (no '-----BEGIN CERTIFICATE-----' line). A .cer / .der file can be converted with: certutil -encode <file> ca.pem"
        }
    }

    # --- the published ports must be free ----------------------------------------
    # Checked before anything is written. A port held by this installation's own proxy container is fine.
    $httpsPortValue = if ($HttpsPort) { "$HttpsPort" } else { Get-FileValue $EnvFile 'HTTPS_PORT' }
    if ($httpsPortValue -notmatch '^\d+$') { $httpsPortValue = '443' }
    $agentPortValue = if ($AgentPort) { "$AgentPort" } else { Get-FileValue $EnvFile 'AGENT_PORT' }
    if ($agentPortValue -notmatch '^\d+$') { $agentPortValue = '4002' }
    if ($httpsPortValue -eq $agentPortValue) { throw "HTTPS_PORT and AGENT_PORT are both $httpsPortValue; they must differ" }
    $dockerUp = Test-DockerUp
    # "Own" is the container Docker Compose started from THIS folder: a running mgx-traefik of another
    # installation folder holds its ports against this one (INST-3; the check used to exempt any container of that
    # name). A container that does not say which folder it belongs to is taken as this installation's, as before.
    $ownPorts = ""
    $otherInstallDir = ""
    if ($dockerUp) {
        $traefikName = Get-ContainerName 'traefik'   # upgrade-only: mtx-traefik of an earlier release counts too
        $labels = [string](cmd /c "docker ps --filter name=$traefikName --format {{.Labels}} 2>nul" | Select-Object -First 1)
        $otherInstallDir = Get-OtherInstallDir $labels $RepoRoot
        if (-not $otherInstallDir) { $ownPorts = [string](cmd /c "docker ps --filter name=$traefikName --format {{.Ports}} 2>nul") }
    }
    $taken = @()
    foreach ($check in @(@('HTTPS_PORT', $httpsPortValue, '-HttpsPort'), @('AGENT_PORT', $agentPortValue, '-AgentPort'))) {
        $key = $check[0]; $port = $check[1]; $option = $check[2]
        if ($ownPorts -match (":" + $port + "->")) { continue }
        if (Test-PortInUse ([int]$port)) {
            $holder = Get-PortHolder ([int]$port) $dockerUp
            $by = if ($holder) { " by $holder" } else { "" }
            $line = "Port $port on this machine is already in use$by. The agent's proxy publishes it ($key). Free the port, or choose another one: run the installer again with $option <port> (it writes $key to $EnvFile)."
            if ($key -eq 'HTTPS_PORT') { $line += " With another HTTPS port the agent's address carries it: https://<host>:<port>." }
            $taken += $line
        }
    }
    if ($taken.Count -gt 0) {
        if ($otherInstallDir) {
            $taken += "Another Migratrix installation on this machine is running, from $otherInstallDir. To work on that one, run the installer there (set MIGRATRIX_DIR to that folder). To replace it with this one, stop it first: run 'docker compose down' in that folder."
        }
        $script:FailExit = 4
        throw (($taken -join " ") + " Nothing was installed or started.")
    }

    # --- self-elevate (hosts file, machine trust store and firewall need admin) --
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $isAdmin = ([Security.Principal.WindowsPrincipal]$identity).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    # An upgrade touches none of them: it writes .env, pulls and restarts, as the user who installed.
    if (-not $isAdmin -and -not $Upgrade) {
        $script:InstallExit = Invoke-Elevated $identity.Name
        return
    }
    if (-not $InstallUser) { $script:InstallUser = $identity.Name }

    $CertsDir   = Join-Path $RepoRoot 'certs'
    $DynamicDir = Join-Path $RepoRoot 'traefik\dynamic'
    $TlsFile    = Join-Path $DynamicDir 'tls.yml'
    New-Item -ItemType Directory -Force -Path $CertsDir, $DynamicDir | Out-Null
    # Where an operator puts the vendor drivers Migratrix does not ship; mounted read-only into the agent.
    New-Item -ItemType Directory -Force -Path (Join-Path $RepoRoot 'drivers\db2'), (Join-Path $RepoRoot 'drivers\hana'), (Join-Path $RepoRoot 'drivers\teradata') | Out-Null

    # --- TLS bootstrap (mode-specific) -----------------------------------------
    if ($Upgrade) {
        Write-Host "Upgrade: the certificate and the settings of the install (mode: $Mode) are kept."
    } elseif ($Mode -eq "localhost") {
        if (-not (Get-Command mkcert -ErrorAction SilentlyContinue)) {
            Write-Host "mkcert not found - attempting to install..."
            if (Get-Command choco -ErrorAction SilentlyContinue) {
                choco install mkcert -y
            } elseif (Get-Command winget -ErrorAction SilentlyContinue) {
                winget install -e --id FiloSottile.mkcert --accept-source-agreements --accept-package-agreements
            } else {
                # Windows Server ships neither package manager (onboarding trials AGI-04).
                throw @"
Mode localhost needs mkcert, and this machine has neither Chocolatey nor winget to install it with. Either:
  - choose a mode that needs no local certificate: -Mode managed, -Mode custom -HostName <your domain> or -Mode ip -HostName <address> (the right choice on a server), or
  - download mkcert-<version>-windows-amd64.exe from https://github.com/FiloSottile/mkcert/releases, save it as mkcert.exe in a folder on PATH (for example C:\Windows), and run the installer again.
"@
            }
            $env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' +
                        [Environment]::GetEnvironmentVariable('Path', 'User')
        }
        if (-not (Get-Command mkcert -ErrorAction SilentlyContinue)) { throw "mkcert still not on PATH after install; open a new PowerShell window and run the installer again" }

        mkcert -install
        # Real cert as agent.crt/agent.key so the agent adopts it.
        mkcert -cert-file (Join-Path $CertsDir 'agent.crt') -key-file (Join-Path $CertsDir 'agent.key') `
            $HostName "*.localhost" localhost 127.0.0.1 ::1
        Copy-Item (Join-Path $CertsDir 'agent.crt') (Join-Path $CertsDir 'live-bootstrap.pem') -Force
        Copy-Item (Join-Path $CertsDir 'agent.key') (Join-Path $CertsDir 'live-bootstrap-key.pem') -Force
        @"
tls:
  certificates:
    - certFile: /certs/live-bootstrap.pem
      keyFile: /certs/live-bootstrap-key.pem
  # Also the default certificate: a client that connects by address sends no server name (N-R2A-1).
  stores:
    default:
      defaultCertificate:
        certFile: /certs/live-bootstrap.pem
        keyFile: /certs/live-bootstrap-key.pem
"@ | Set-Content -Path $TlsFile -Encoding ascii
        Write-Host "Generated mkcert certificate for $HostName; wrote $TlsFile"

        # Windows does not auto-resolve *.localhost
        $HostsFile = "$env:windir\System32\drivers\etc\hosts"
        $pattern = "\b" + [regex]::Escape($HostName) + "\b"
        if (-not (Select-String -Path $HostsFile -Pattern $pattern -Quiet)) {
            Add-Content -Path $HostsFile -Value "`r`n127.0.0.1`t$HostName"
            Write-Host "Added 127.0.0.1 $HostName to hosts"
        }
    } else {
        # managed/custom/ip: the agent generates a temporary self-signed cert on
        # first boot and hot-swaps the real one after it connects. No hosts entry:
        # custom/managed use real DNS, ip is an address.
        Write-Host "No local certificate for mode '$Mode' - the agent provisions it after it connects."
    }

    # --- env -------------------------------------------------------------------
    $EnvExample = Join-Path $RepoRoot '.env.example'
    if ((-not (Test-Path $EnvFile)) -and (Test-Path $EnvExample)) {
        Copy-Item $EnvExample $EnvFile
        Write-Host "Seeded $EnvFile from .env.example"
    }
    if (-not (Test-Path $EnvFile)) { New-Item -ItemType File -Path $EnvFile | Out-Null }
    # .env holds the agent key: the installing user, Administrators and SYSTEM only (SEC-06).
    Protect-File $EnvFile $InstallUser

    function Set-EnvVar([string]$Key, [string]$Value) {
        $lines = @(Read-Lines $EnvFile | Where-Object { $_ -notmatch "^$Key=" })
        $lines += "$Key=$Value"
        Write-Lines $EnvFile $lines
    }
    function Remove-EnvVar([string]$Key) {
        $lines = @(Read-Lines $EnvFile | Where-Object { $_ -notmatch "^$Key=" })
        Write-Lines $EnvFile $lines
    }
    Set-EnvVar 'MIGRATRIX_MODE' $Mode
    if ($HttpsPort) { Set-EnvVar 'HTTPS_PORT' "$HttpsPort" }
    if ($AgentPort) { Set-EnvVar 'AGENT_PORT' "$AgentPort" }
    # The outgoing proxy of the agent and the Risk Assessment API. Under their own names: docker compose prefers
    # the shell's variables to .env, and a NO_PROXY of the shell would drop the container names added here.
    $proxyNote = ""
    if ($HttpsProxyValue -or $HttpProxyValue) {
        if ($HttpsProxyValue) { Set-EnvVar 'MIGRATRIX_HTTPS_PROXY' $HttpsProxyValue } else { Remove-EnvVar 'MIGRATRIX_HTTPS_PROXY' }
        if ($HttpProxyValue)  { Set-EnvVar 'MIGRATRIX_HTTP_PROXY' $HttpProxyValue }   else { Remove-EnvVar 'MIGRATRIX_HTTP_PROXY' }
        Set-EnvVar 'MIGRATRIX_NO_PROXY' $NoProxyValue
        $proxyNote = Hide-Credentials $(if ($HttpsProxyValue) { $HttpsProxyValue } else { $HttpProxyValue })
        Write-Host "Outgoing proxy for the agent and the Risk Assessment API: $proxyNote"
        Write-Host "   not through the proxy: $NoProxyValue"
        Write-Host "   Image pulls are made by Docker, which does not read this: if the pull below cannot reach the registry,"
        Write-Host "   give Docker the proxy (Docker Desktop: Settings > Resources > Proxies)."
    } else {
        Remove-EnvVar 'MIGRATRIX_HTTPS_PROXY'; Remove-EnvVar 'MIGRATRIX_HTTP_PROXY'; Remove-EnvVar 'MIGRATRIX_NO_PROXY'
    }
    # The extra CA: kept as certs\extra-ca.pem; the list the containers read is built after the images are here.
    $ExtraCa  = Join-Path $CertsDir 'extra-ca.pem'
    $CaBundle = Join-Path $CertsDir 'ca-bundle.pem'
    if ($CaFile -eq 'none') {
        Remove-Item -Force -ErrorAction SilentlyContinue $ExtraCa, $CaBundle
        Remove-EnvVar 'MIGRATRIX_SSL_CERT_FILE'
        Write-Host "Extra CA removed: the containers trust their own CA list only."
    } elseif ($CaFile) {
        if ($CaFile -ne $ExtraCa) { Copy-Item $CaFile $ExtraCa -Force }
        Write-Host "Extra CA copied to $ExtraCa"
    }
    # Take over from another installation on the same key: only for the start that asked for it.
    if ($Replace) {
        Set-EnvVar 'MIGRATRIX_AGENT_REPLACE' ([string][DateTimeOffset]::UtcNow.ToUnixTimeSeconds())
        Write-Host "-Replace: this agent takes over from the installation that is connected with the same key (once)."
    } else {
        Remove-EnvVar 'MIGRATRIX_AGENT_REPLACE'
    }
    if ($HostName) { Set-EnvVar 'AGENT_HOST' $HostName }
    Set-EnvVar 'MIGRATRIX_API_KEY' $ApiKey
    if ($OrchestratorUrl) { Set-EnvVar 'MIGRATRIX_ORCHESTRATOR_URL' $OrchestratorUrl.TrimEnd('/') }
    # The Risk Assessment API's GitHub webhook secret: generated once, kept on later runs (GitHub holds the same value).
    if (-not (Select-String -Path $EnvFile -Pattern '^MIGRATRIX_GITHUB_WEBHOOK_SECRET=.+' -Quiet)) {
        $bytes = New-Object byte[] 32
        [System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
        Set-EnvVar 'MIGRATRIX_GITHUB_WEBHOOK_SECRET' (($bytes | ForEach-Object { $_.ToString('x2') }) -join '')
        Write-Host "Generated MIGRATRIX_GITHUB_WEBHOOK_SECRET in $EnvFile (use it as the GitHub webhook secret)"
    }
    # The released image versions. What ran before is kept for the summary of an upgrade.
    $versionsChanged = $false
    $versionLines = @()
    $newTags = [ordered]@{}
    # An install made by the installer of before fixed versions has one line for all five images, TAG=latest.
    # Nothing reads it any more: it is removed, and the summary says what the images ran on ("was latest").
    $legacyTag = Get-FileValue $EnvFile 'TAG'
    if (Read-Lines $EnvFile | Where-Object { $_ -match '^TAG=' }) { Remove-EnvVar 'TAG' }
    foreach ($key in $imageKeys) {
        $new = $released[$key]
        $old = Get-FileValue $EnvFile $key
        if (-not $old) { $old = $legacyTag }
        if ($old -eq $new) {
            $versionLines += "   $key=$new (unchanged)"
        } else {
            $versionsChanged = $true
            $was = if ($old) { " (was $old)" } else { "" }
            $versionLines += "   $key=$new$was"
            if ($Upgrade) {
                # Not into .env yet: the running containers keep their versions until the swap (design 4.2 step 5).
                $newTags[$key] = $new
            } else {
                Set-EnvVar $key $new
            }
        }
    }
    # The analyser's tag before it had its own image name and the readers their own images; nothing reads it.
    Remove-EnvVar 'SQLGLOT_TAG'
    # The released set of before it moved into the compose file's defaults: nothing reads it any more, and a copy left
    # here would only mislead whoever looks for the versions. .env above names the tags the machine runs.
    Remove-Item -Force -ErrorAction SilentlyContinue (Join-Path $RepoRoot 'versions.env')
    # The reader images of before engine packages, and the sqlglot reader (gone with code SQL lane AZ): their tags and
    # their compose profiles. Nothing reads them; the containers they started are removed by
    # 'docker compose up --remove-orphans' (their services are gone).
    foreach ($key in @('READER_ORACLE_TAG', 'READER_POSTGRESQL_TAG', 'READER_BIGQUERY_TAG', 'READER_CLICKHOUSE_TAG', 'READER_TIDB_TAG', 'READER_COCKROACHDB_TAG', 'READER_SQLGLOT_TAG', 'COMPOSE_PROFILES')) {
        Remove-EnvVar $key
    }
    Write-Host "Updated $EnvFile (MIGRATRIX_MODE=$Mode; readable by $InstallUser and Administrators only)"
    Write-Host "Image versions:"
    $versionLines | ForEach-Object { Write-Host $_ }
    # The tags the images are pulled and checked with. An upgrade pulls with the new tags in a temporary env file
    # (design 4.2 step 1): .env, and so the running containers, keep the versions they run until the swap.
    $tagsFile = $EnvFile
    $upgradeTarget = ""
    if ($Upgrade) {
        $script:UpgradeEnvFile = Join-Path $RepoRoot '.env.upgrade'
        Copy-Item -Force $EnvFile $script:UpgradeEnvFile
        Protect-File $script:UpgradeEnvFile $InstallUser
        foreach ($key in $newTags.Keys) { Set-FileValue $script:UpgradeEnvFile $key $newTags[$key] }
        $tagsFile = $script:UpgradeEnvFile
        $upgradeTarget = (Get-FileValue $tagsFile 'AGENT_TAG').TrimStart('v')
        if ($Unattended -and -not $versionsChanged -and -not (Test-PreviousTags $EnvFile)) {
            Write-Host "Nothing to upgrade: the released versions run already."
            $script:InstallExit = 0
            return
        }
        # A version that failed its start checks here is not tried again by the runner, unless someone pressed Upgrade.
        if ($Unattended -and (Get-FileValue $EnvFile 'MIGRATRIX_UPGRADE_FAILED') -eq $upgradeTarget -and (Get-AgentUpgradeState) -ne 'requested') {
            Write-Host "Not upgrading: $upgradeTarget failed its start checks on this machine before and was rolled back."
            Write-Host "   Press Upgrade in Settings > Agents, or run -Upgrade by hand, to try it again."
            $script:InstallExit = 0
            return
        }
    }

    # --- Windows Firewall: the HTTPS port, for a browser on another machine ------
    $HttpsPort = (Read-Lines $EnvFile | Where-Object { $_ -match '^HTTPS_PORT=\d+' } | Select-Object -Last 1) -replace '^HTTPS_PORT=', ''
    if (-not $HttpsPort) { $HttpsPort = '443' }
    $firewallNote = ""
    if ($Upgrade) {
        # The rule of the install is kept as it is.
    } elseif ($Mode -ne "localhost" -and -not $NoFirewall) {
        $ruleName = "Migratrix Agent (HTTPS $HttpsPort)"
        try {
            if (-not (Get-NetFirewallRule -DisplayName $ruleName -ErrorAction SilentlyContinue)) {
                New-NetFirewallRule -DisplayName $ruleName -Direction Inbound -Action Allow -Protocol TCP `
                    -LocalPort ([int]$HttpsPort) -Profile Any | Out-Null
                Write-Host "Windows Firewall: opened inbound TCP $HttpsPort (rule '$ruleName')"
            } else {
                Write-Host "Windows Firewall: rule '$ruleName' already exists"
            }
        } catch {
            $firewallNote = "Windows Firewall rule not added ($($_.Exception.Message)). Open inbound TCP $HttpsPort yourself, or the agent cannot be reached from another machine."
            Write-Warning $firewallNote
        }
    } elseif ($Mode -ne "localhost") {
        $firewallNote = "-NoFirewall: inbound TCP $HttpsPort must be open in Windows Firewall for the agent to be reached from another machine."
    }

    # --- registry login and pull ---------------------------------------------------
    # As migratrix-install.sh: the private images are pulled with a registry login that is never stored on this
    # machine - no 'docker login'; the login lives only in a throw-away Docker config folder under %TEMP% (locked down
    # with Protect-File, removed right after the pulls and at the end of the run). Where the login comes from, first
    # that applies: -GithubToken / MIGRATRIX_GITHUB_TOKEN (an override); Migratrix, for the agent API key, while the
    # organisation's licence lets it (POST /api/agent-install/registry-credential, the key in the request body);
    # only when the orchestrator hands out no login (self-hosted): a login Docker already holds here, or anonymous.
    # This runs in the run that pulls: on the elevated path that is the elevated run, which has the key from the
    # hand-over file, so no registry login ever crosses the hand-over.
    $RegistryPrefix = (Read-Lines $EnvFile | Where-Object { $_ -match '^REGISTRY=' } | Select-Object -Last 1) -replace '^REGISTRY=', ''
    $RegistryHost = if ($RegistryPrefix) { ($RegistryPrefix -split '/')[0] } else { 'ghcr.io' }
    $nothingDone = if ($Upgrade) { "Nothing changed (.env still names the versions that run)." } else { "Nothing was started." }

    $dockerDown = $false
    if (-not $NoPull) {
        if (-not $dockerUp -and $Upgrade) {
            # Exit code 3, as for an install: prepared, not started (the table in the header).
            Write-Host ""
            Write-Host "NOT upgraded: Docker is not installed or not running, so the new images were not pulled and nothing changed (.env still names the versions that run)." -ForegroundColor Yellow
            Write-Host "   Start Docker and run the upgrade again."
            $script:InstallExit = 3
            return
        }
        if (-not $dockerUp) {
            $dockerDown = $true
            Write-Host "Docker is not installed or not running: no image was pulled."
        } else {
            $login = $null
            if ($GithubToken) {
                $login = @{ Registry = $RegistryHost; User = $GithubUser; Password = $GithubToken; From = 'token' }
                Write-Host "Registry login for this download: the token given with -GithubToken (not stored on this machine)."
            } else {
                $orchestrator = if ($OrchestratorUrl) { $OrchestratorUrl } else { Get-FileValue $EnvFile 'MIGRATRIX_ORCHESTRATOR_URL' }
                if (-not $orchestrator) { $orchestrator = 'https://api.migratrix.com' }
                $orchestrator = $orchestrator.TrimEnd('/')
                $purpose = if (-not $Upgrade) { 'install' } elseif ($Unattended) { 'unattended-upgrade' } else { 'upgrade' }
                $installerVersion = Get-ReleasedTag $ComposeFile 'AGENT_TAG'
                if (-not $installerVersion) { $installerVersion = 'unknown' }
                $requestJson = @{ apiKey = $ApiKey; purpose = $purpose; installerVersion = $installerVersion; os = 'windows'; registry = $RegistryHost } |
                    ConvertTo-Json -Compress
                $answer = Request-RegistryCredential "$orchestrator$script:RegistryCredentialRoute" $requestJson $HttpsProxyValue
                $requestJson = $null
                $status = $answer.Status
                $parsed = $null
                if ($answer.Body) { try { $parsed = $answer.Body | ConvertFrom-Json } catch { $parsed = $null } }
                $answer = $null
                if ($status -eq 200) {
                    if (-not $parsed -or -not $parsed.registry -or -not $parsed.username -or -not $parsed.password) {
                        throw "$orchestrator answered without a usable registry login. Try again in a few minutes; if it repeats, contact Migratrix support. $nothingDone"
                    }
                    # Where the images are is the orchestrator's to say: a new prefix is written to .env (and the
                    # upgrade's tag file) before the pull, so the containers start from the same images.
                    $newPrefix = [string]$parsed.imagePrefix
                    if ($newPrefix -and $newPrefix -ne $RegistryPrefix) {
                        Set-EnvVar 'REGISTRY' $newPrefix
                        if ($tagsFile -ne $EnvFile) { Set-FileValue $tagsFile 'REGISTRY' $newPrefix }
                        $RegistryPrefix = $newPrefix
                        Write-Host "Image registry set to $RegistryPrefix (as Migratrix names it)"
                    }
                    $RegistryHost = [string]$parsed.registry
                    $login = @{ Registry = $RegistryHost; User = [string]$parsed.username; Password = [string]$parsed.password; From = 'migratrix' }
                    $notice = [string]$parsed.notice
                    $parsed = $null
                    Write-Host "Registry login for this download received from Migratrix (not stored on this machine)."
                    if ($notice) { Write-Host "Notice: $notice" -ForegroundColor Yellow }
                } elseif ($status -eq 401) {
                    throw "Migratrix did not accept the agent API key for downloading the images. Copy the key again from Settings > Agents (Agent API key), or generate a new one there, and run the command again. $nothingDone"
                } elseif ($status -eq 403) {
                    $message = if ($parsed -and $parsed.message) { ([string]$parsed.message).TrimEnd('.') } else { "Your organisation cannot download the images now" }
                    throw "$message. The agent's images cannot be downloaded until it is resolved; contact your Migratrix account manager. $nothingDone"
                } elseif ($status -eq 429) {
                    $wait = if ($parsed -and $parsed.retryAfterSeconds) { [int]$parsed.retryAfterSeconds } else { 600 }
                    throw "Too many attempts from this address; wait $([math]::Ceiling($wait / 60)) minutes and run the command again. $nothingDone"
                } elseif ($status -eq 503 -and $parsed -and $parsed.code -eq 'NOT_CONFIGURED') {
                    Write-Host "This Migratrix server does not hand out a registry login."
                } elseif ($status -eq 503) {
                    $message = if ($parsed -and $parsed.message) { [string]$parsed.message } else { "Migratrix could not hand out the registry login just now. Try again in a few minutes." }
                    throw "$message $nothingDone"
                } elseif ($status -eq 0) {
                    throw "Could not reach $orchestrator to get the registry login (behind a proxy? use -Proxy). $nothingDone"
                } else {
                    throw "$orchestrator answered HTTP $status when asked for the registry login. Try again in a few minutes; if it repeats, contact Migratrix support. $nothingDone"
                }
            }

            if ($login) {
                $pullDir = New-PullConfig $login.Registry $login.User $login.Password $InstallUser
                $login.Password = $null
                $pulled = $false
                try { $pulled = Invoke-PrivateImagePull $pullDir $RegistryPrefix $tagsFile } finally { Remove-PullConfig }
                if (-not $pulled) {
                    if ($login.From -eq 'token') {
                        throw "$RegistryHost refused the token given with -GithubToken (expired or wrong?), or the images do not exist there. Run the command again with a valid token, or without -GithubToken to get the login from Migratrix. $nothingDone"
                    }
                    throw "$RegistryHost refused the registry login Migratrix gave (it may be being renewed). Try again in a few minutes; if it repeats, contact Migratrix support. $nothingDone"
                }
                # Traefik is public: pulled with the normal config, by compose.
                Push-Location $RepoRoot
                try { docker compose --env-file "$tagsFile" pull traefik } finally { Pop-Location }
                if ($LASTEXITCODE -ne 0) {
                    throw "Could not pull the Traefik image (traefik) from Docker Hub. Check this machine's access to it, and run the command again. $nothingDone"
                }
            } else {
                # A self-hosted orchestrator: the login Docker already holds on this machine, or anonymous, as before.
                $dockerConfigDir = if ($env:DOCKER_CONFIG) { $env:DOCKER_CONFIG } else { Join-Path $env:USERPROFILE '.docker' }
                $dockerConfig = Join-Path $dockerConfigDir 'config.json'
                $storedLogin = (Test-Path $dockerConfig) -and
                    [bool](Select-String -Path $dockerConfig -SimpleMatch ('"' + $RegistryHost + '"') -Quiet)
                if ($storedLogin) { Write-Host "The images are pulled with the $RegistryHost login already stored on this machine." }
                else { Write-Host "The images are pulled from $RegistryHost anonymously." }
                Push-Location $RepoRoot
                try { docker compose --env-file "$tagsFile" pull } finally { Pop-Location }
                if ($LASTEXITCODE -ne 0) {
                    $what = if ($RegistryPrefix) { $RegistryPrefix } else { $RegistryHost }
                    $why = if ($storedLogin) { "the registry refused the login stored on this machine, or the images do not exist there" } else { "the registry refused anonymous access" }
                    throw "Could not pull the Migratrix images from ${what}: $why. If Migratrix gave you a registry token, set MIGRATRIX_GITHUB_TOKEN and run the command again. $nothingDone"
                }
            }
        }
    }

    # --- the engine packages' key: checked before anything starts --------------------
    # As migratrix-install.sh: the packages are not in the image (the agent downloads them on demand into
    # mgx-engine-packages, empty at install), so only the analyser's trust key is checked here: present, and a key.
    # Each package is verified when the agent writes it and again when the analyser loads it.
    if ($dockerUp) {
        $analyserImage = "${RegistryPrefix}mgx-sql-analyser:" + (Get-FileValue $tagsFile 'SQL_ANALYSER_TAG')
        cmd /c "docker image inspect $analyserImage >nul 2>&1"
        if ($LASTEXITCODE -eq 0) {
            docker run --rm --network none --entrypoint /app/analyser/Migratrix.SqlAnalyser $analyserImage packages verify --key-only
            if ($LASTEXITCODE -ne 0) {
                throw "$analyserImage failed its engine-package key check (see above): its trust key is missing or unreadable. The image is not the one Migratrix built, or it was changed. Nothing was started. Pull it again; if it repeats, contact Migratrix support."
            }
        } else {
            Write-Warning "$analyserImage is not on this machine, so its engine-package key was not checked; the analyser checks it when it starts."
        }
    }

    # --- extra CA: the list the containers read -------------------------------------
    # SSL_CERT_FILE replaces the image's CA list, it does not add to it: the file given to the containers is the
    # image's own list followed by the extra CA. Rebuilt on every run (a new image may carry a newer list).
    $caNote = ""
    if (Test-Path $ExtraCa) {
        $agentImage = "${RegistryPrefix}mgx-agent:" + (Get-FileValue $tagsFile 'AGENT_TAG')
        $tmpBundle = Join-Path $env:TEMP ("migratrix-ca-" + [guid]::NewGuid().ToString('N') + ".pem")
        $built = $false
        if ($dockerUp) {
            cmd /c "docker image inspect $agentImage >nul 2>&1"
            if ($LASTEXITCODE -eq 0) {
                # cmd writes the bytes as they are; PowerShell 5 would re-encode the redirected text.
                cmd /c "docker run --rm --network none --entrypoint cat $agentImage /etc/ssl/certs/ca-certificates.crt > `"$tmpBundle`" 2>nul"
                if ($LASTEXITCODE -eq 0 -and (Test-Path $tmpBundle) -and (Select-String -Path $tmpBundle -SimpleMatch '-----BEGIN CERTIFICATE-----' -Quiet)) {
                    $out = [IO.File]::Create($CaBundle)
                    try {
                        foreach ($part in @($tmpBundle, $ExtraCa)) {
                            $bytes = [IO.File]::ReadAllBytes($part)
                            $out.Write($bytes, 0, $bytes.Length)
                            $out.WriteByte(10)
                        }
                    } finally { $out.Dispose() }
                    Set-EnvVar 'MIGRATRIX_SSL_CERT_FILE' '/certs/ca-bundle.pem'
                    $built = $true
                    Write-Host "Extra CA: the agent and the Risk Assessment API trust $ExtraCa in addition to their own CA list ($CaBundle)"
                }
            }
        }
        Remove-Item -Force -ErrorAction SilentlyContinue $tmpBundle
        if (-not $built) {
            if ((Test-Path $CaBundle) -and (Get-FileValue $EnvFile 'MIGRATRIX_SSL_CERT_FILE') -and -not $CaFile) {
                Write-Host "Extra CA: the CA list built by an earlier run is kept ($CaBundle)"
            } else {
                $caNote = "The extra CA is saved ($ExtraCa) but NOT in use yet: the CA list is built from the agent image, which is not on this machine. Run the installer again, with Docker running and without -NoPull."
                Write-Warning $caNote
            }
        }
    }

    # --- upgrade: prefetch, drain, swap, health wait, rollback (PD-9a design 4.2-4.3, 4.5) -------------------------
    if ($Upgrade) {
        Write-Host ""
        if ($NoPull) {
            # -NoPull keeps its meaning: .env names the new versions, nothing is pulled or restarted (nor drained).
            foreach ($key in $newTags.Keys) { Set-EnvVar $key $newTags[$key] }
            Write-Host ".env names the released versions (-NoPull: nothing was pulled or restarted). To move the containers to them:" -ForegroundColor Green
            Write-Host "   scripts\migratrix-install.ps1 -Upgrade"
            Write-Host "   (It gets the registry login from Migratrix, pulls the images, and lets the agent finish its work first.)"
            $script:InstallExit = 0
            return
        }

        if (-not $versionsChanged) {
            if (Test-PreviousTags $EnvFile) {
                # An upgrade stopped after its swap (the machine or this window was stopped): finished here.
                Write-Host "An upgrade to $upgradeTarget was swapped but not finished: checking the agent..."
                if (-not (Wait-AgentHealthy $upgradeTarget)) { Invoke-Rollback $RepoRoot $EnvFile $upgradeTarget $script:HealthFailing $RegistryPrefix }
                Complete-Upgrade $RepoRoot $EnvFile $RegistryPrefix
                Write-Host "Upgraded to $upgradeTarget; the previous images are removed." -ForegroundColor Green
                $script:InstallExit = 0
                return
            }
            # Said only after a look at the published release: fetched above, by the bootstrap or by the Scheduled Task.
            Write-Host "Already on the released versions (agent $upgradeTarget); nothing to upgrade." -ForegroundColor Green
            $script:InstallExit = 0
            return
        }

        $agentChanged = $newTags.Contains('AGENT_TAG')
        $agentState = Get-AgentUpgradeState
        $script:AgentContainer = Get-ContainerName 'agent'   # upgrade-only: mtx-agent of an earlier release
        $agentRunning = [bool](@(cmd /c "docker ps --format {{.Names}} 2>nul") -contains $script:AgentContainer)

        # Step 5: the versions that run are kept as <KEY>_PREVIOUS, the new ones written, the containers recreated.
        $swap = {
            # Upgrade-only: an install of an earlier release keeps its data in mtx-* volumes; they are copied first,
            # while .env still names the running versions. A failed copy ends here with nothing changed.
            if (-not (Invoke-OldVolumeMigration $RepoRoot $EnvFile ("${RegistryPrefix}mgx-agent:" + (Get-FileValue $tagsFile 'AGENT_TAG')))) {
                throw "The upgrade to $upgradeTarget was not made; the earlier version runs again."
            }
            foreach ($key in $newTags.Keys) {
                $old = Get-FileValue $EnvFile $key
                if ($old) { Set-EnvVar "${key}_PREVIOUS" $old }
                Set-EnvVar $key $newTags[$key]
            }
            if (-not (Invoke-ComposeUp $RepoRoot)) {
                Invoke-Rollback $RepoRoot $EnvFile $upgradeTarget "the containers could not be started on the new versions (see the message above)" $RegistryPrefix
            }
        }

        if ($agentChanged -and $agentState -ne 'unreachable') {
            # --- 2. prefetch: the new image's lock to the running agent, which fetches its engines ahead (not fatal)
            $newAgentImage = "${RegistryPrefix}mgx-agent:" + (Get-FileValue $tagsFile 'AGENT_TAG')
            Write-Host "Fetching the engines of $upgradeTarget ahead; the agent keeps working meanwhile..."
            $lockFile = Join-Path $env:TEMP ("migratrix-lock-" + [guid]::NewGuid().ToString('N') + ".json")
            try {
                # cmd writes the bytes as they are; PowerShell 5 would re-encode redirected text.
                cmd /c "docker run --rm --network none --entrypoint cat $newAgentImage $script:AgentLockInImage > `"$lockFile`" 2>nul"
                if ($LASTEXITCODE -eq 0 -and (Test-Path $lockFile) -and (Get-Item $lockFile).Length -gt 0 -and (Test-AgentHasVerbs)) {
                    cmd /c "docker exec -i $script:AgentContainer $script:AgentCli engines prefetch --target $upgradeTarget --images-ready --lock - < `"$lockFile`" 2>&1" |
                        ForEach-Object { Write-Host "   $_" }
                } else {
                    Write-Host "   The new image's engines lock could not be read: the new agent fetches its engines when it starts (slower)."
                }
            } finally { Remove-Item -Force -ErrorAction SilentlyContinue $lockFile }

            # --- 3. begin: the orchestrator grants it (window, idle, one at a time)
            if ($agentState -in @('draining', 'at-drain-limit', 'ready-to-swap')) {
                Write-Host "An upgrade is already under way on the agent ($agentState): following it."
            } else {
                $trigger = 'command-line'
                if ($Unattended) {
                    # A start someone asked for with the Upgrade button is a manual upgrade; otherwise the customer's window.
                    $trigger = if ($agentState -eq 'requested') { 'platform' } else { 'automatic' }
                }
                $answer = Invoke-AgentVerb "upgrade begin --target $upgradeTarget --trigger $trigger"
                if ($answer.Exit -ne 0) {
                    if ($answer.Exit -eq 2) {
                        Write-Host "Upgrade not started: the agent stopped answering. Nothing changed; run the upgrade again."
                    } else {
                        $code = if ($answer.Lines.Count -gt 1) { $answer.Lines[1] } else { 'refused' }
                        $why = (@($answer.Lines | Select-Object -Skip 2) -join ' ').Trim()
                        Write-Host "Upgrade not started: $code$(if ($why) { " - $why" })"
                        Write-Host "   Nothing changed. The new images are pulled, so the next try takes seconds."
                        if ($code -eq 'MANUAL_MODE') { Write-Host "   This agent upgrades only when someone asks: Upgrade in Settings > Agents, or -Upgrade." }
                        if ($code -in @('OUTSIDE_WINDOW', 'NOT_IDLE')) { Write-Host "   The scheduled runner tries again; Settings > Agents > Updates holds the window." }
                    }
                    $script:InstallExit = 0
                    return
                }
                Write-Host "Upgrade to $upgradeTarget granted: the agent takes no new work and finishes what runs ($($answer.Lines | Select-Object -Skip 1 -First 1))."
                if (-not $Unattended) { Write-Host "   Closing this window does not stop the drain: cancel it in Settings > Agents on the Platform." }
            }

            # --- 4. wait for the drain
            $lastStatus = ""; $limitSaid = $false; $lost = 0
            while ($true) {
                $answer = Invoke-AgentVerb 'upgrade status'
                $state = if ($answer.Lines.Count -gt 0) { "$($answer.Lines[0])".Trim() } else { 'unreachable' }
                if ($answer.Exit -eq 2 -or $state -eq 'unreachable') {
                    $lost += 5
                    if ($lost -ge 180) {
                        Write-Host "Upgrade postponed: the agent stopped during the drain. Docker starts it again on the version it had, and it recovers what it was doing as after any restart. Nothing changed; run the upgrade again."
                        $script:InstallExit = 0
                        return
                    }
                    Start-Sleep -Seconds 5
                    continue
                }
                $lost = 0
                $text = $answer.Lines -join "`n"
                if ($text -ne $lastStatus) { $answer.Lines | ForEach-Object { Write-Host "   $_" }; $lastStatus = $text }
                if ($state -eq 'ready-to-swap') { break }
                if ($state -eq 'at-drain-limit' -and -not $limitSaid) {
                    $limitSaid = $true
                    Write-Host "The drain limit is reached and work that is never cut still runs (listed above). Nothing is cut without a person: in Settings > Agents on the Platform choose wait longer, cancel, or force (after seeing what would be cut). This waits for that choice."
                }
                if ($state -in @('aborted', 'idle', 'refused')) {
                    Write-Host "Upgrade postponed$(if ($answer.Lines.Count -gt 1) { ': ' + $answer.Lines[1] })."
                    Write-Host "   Nothing changed; the agent takes up its work again on the version it runs."
                    $script:InstallExit = 0
                    return
                }
                Start-Sleep -Seconds 5
            }

            # --- 5. swap, 6. health wait, 7. finish
            Write-Host ""
            Write-Host "Drained. Swapping to the new versions..."
            & $swap
            Write-Host "Waiting for the new agent to pass its start checks..."
            if (-not (Wait-AgentHealthy $upgradeTarget)) { Invoke-Rollback $RepoRoot $EnvFile $upgradeTarget $script:HealthFailing $RegistryPrefix }
            Complete-Upgrade $RepoRoot $EnvFile $RegistryPrefix
            Write-Host "Upgraded to $upgradeTarget. The agent took up the work that waited; the previous images are removed." -ForegroundColor Green
            Write-Host "   Settings > Agents on the Platform shows its version.   docker compose logs -f agent   shows it working."
            $script:InstallExit = 0
            return
        }

        if ($agentChanged -and $Unattended) {
            # The runner never restarts an agent that cannot drain: a database change is never cut without a person.
            if ($agentRunning) {
                Write-Host "Not upgrading: the running agent is of a version that cannot finish its work before an upgrade. Run -Upgrade by hand once; from then on the Upgrade button and the update window work."
            } else {
                Write-Host "Not upgrading: no agent runs here. Start it (docker compose up -d), or run -Upgrade by hand."
            }
            $script:InstallExit = 0
            return
        }
        if ($agentChanged) {
            if ($agentRunning) {
                Write-Warning "The running agent is of a version without the upgrade drain: it is restarted now, as by earlier upgrades. What it was doing is recovered by the new agent as after any restart."
            } else {
                Write-Host "No agent runs: the new versions are started."
            }
        }
        & $swap
        $waitFor = (Get-FileValue $EnvFile 'AGENT_TAG').TrimStart('v')
        if ($agentChanged -or (Test-AgentHasVerbs)) {
            Write-Host "Waiting for the agent to pass its start checks..."
            if (-not (Wait-AgentHealthy $waitFor)) { Invoke-Rollback $RepoRoot $EnvFile $upgradeTarget $script:HealthFailing $RegistryPrefix }
        }
        Complete-Upgrade $RepoRoot $EnvFile $RegistryPrefix
        Write-Host "Upgraded. Settings > Agents on the Platform shows the agent's version; the previous images are removed." -ForegroundColor Green
        Write-Host "   docker compose logs -f agent   shows the agent starting."
        $script:InstallExit = 0
        return
    }

    # --- upgrade-only: a re-run in the folder of an install of an earlier release (mtx-* volumes) ----------------
    # 'docker compose up -d' below would start the new containers on new, empty volumes: the data is copied first.
    # Its containers are stopped for the copy; the start below replaces them.
    if (-not $dockerDown -and -not $NoPull -and (Test-OldVolumesPresent $RepoRoot $EnvFile)) {
        if (-not (Invoke-OldVolumeMigration $RepoRoot $EnvFile ("${RegistryPrefix}mgx-agent:" + (Get-FileValue $tagsFile 'AGENT_TAG')))) {
            throw "The data of the earlier release was not copied, so the agent must not be started yet (see above)."
        }
    }
    if (-not $dockerDown -and $NoPull -and (Test-OldVolumesWaiting $RepoRoot $EnvFile)) {
        Write-Warning "This folder holds the data of an earlier release in volumes named mtx-*. Do not start the agent yet: run the installer again without -NoPull first. It copies that data into the new volumes; started now, the agent would begin on empty ones."
    }

    Write-Host ""
    if ($dockerDown) {
        # Not the green "Done", and not exit 0: nothing was pulled and nothing runs (onboarding trials ERR-05).
        Write-Host "Prepared, NOT started (mode: $Mode): Docker is not installed or not running on this machine." -ForegroundColor Yellow
        Write-Host "   The settings are in $EnvFile, but no image was pulled and no container runs."
        Write-Host "   Start Docker Desktop (or install it: https://docs.docker.com/get-docker/), then run the same command again:"
        Write-Host "   it gets the registry login from Migratrix, pulls the images and starts the agent."
        if ($caNote) { Write-Host "   $caNote" }
        if ($firewallNote) { Write-Host "   $firewallNote" }
        Write-Host "   (To prepare the files on purpose without Docker, run the installer with -NoPull: it then ends with exit code 0.)"
        $script:InstallExit = 3
        return
    }
    if ($NoPull) {
        Write-Host "Prepared (mode: $Mode; -NoPull: no image was pulled, nothing was started). Start the agent:" -ForegroundColor Green
    } else {
        Write-Host "Done (mode: $Mode). Start the agent:" -ForegroundColor Green
    }
    Write-Host "   cd `"$RepoRoot`""
    Write-Host "   docker compose up -d"
    Write-Host ""
    if ($caNote) { Write-Host "   WARNING: $caNote" }
    if ($script:VolumesCopied) { Write-Host "   The containers of the earlier release are stopped and their data is copied: this start replaces them." }
    if ($proxyNote) { Write-Host "   The agent reaches Migratrix through the proxy $proxyNote." }
    if ($Replace) { Write-Host "   This start takes over from the agent that is connected with the same key; that one then stops serving." }
    switch ($Mode) {
        "localhost" { Write-Host "   Agent will be reachable at: https://$HostName - from a browser on this machine only." }
        { $_ -in "custom", "ip" } {
            $reach = if ($httpsPortValue -eq '443') { "https://$HostName" } else { "https://${HostName}:$httpsPortValue" }
            Write-Host "   Reachable at: $reach once the agent applies its certificate."
        }
        "managed" { Write-Host "   Migratrix will assign a subdomain + certificate after the agent connects." }
    }
    if ($firewallNote) { Write-Host "   $firewallNote" }
    Write-Host ""
    Write-Host "   Then check that the agent connected - a wrong key or an unreachable orchestrator is said there, in words:"
    Write-Host "   docker compose logs -f agent"
    Write-Host "   and on the Platform: Settings > Agents shows the agent as Connected."
    Write-Host "   If the log says another agent is connected with this key: stop that agent, or run the installer again"
    Write-Host "   with -Replace, or regenerate the key in Settings > Agents."
    Write-Host ""
    Write-Host "   The agent stays on the versions installed now. To move it to a newer release, run the install command"
    Write-Host "   again with -Upgrade in place of its other options."
    $script:InstallExit = 0
}

# Runs this script again as Administrator, waits for it, shows what it wrote and returns its exit code. The key
# and the registry token travel in a file only this user and Administrators can read, never on the command line
# (onboarding trials SEC-06); the elevated run deletes it. The elevated window closes when it ends, so its output
# is written to a log that is shown here (AGI-04: the first window used to report success whatever happened).
function Invoke-Elevated([string]$User) {
    $id = [guid]::NewGuid().ToString('N')
    $secrets = Join-Path $env:TEMP "migratrix-install-$id.json"
    $log = Join-Path $env:TEMP "migratrix-install-$id.log"
    New-Item -ItemType File -Path $secrets -Force | Out-Null
    Protect-File $secrets $User
    @{ ApiKey = $ApiKey; GithubToken = $GithubToken; ProxyResolved = $true; HttpsProxy = $HttpsProxyValue
       HttpProxy = $HttpProxyValue; NoProxy = $NoProxyValue } | ConvertTo-Json | Set-Content -Path $secrets -Encoding UTF8

    $argLine = "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" -Mode `"$Mode`" -GithubUser `"$GithubUser`"" +
               " -SecretsFile `"$secrets`" -LogFile `"$log`" -InstallUser `"$User`""
    if ($HostName)        { $argLine += " -HostName `"$HostName`"" }
    if ($OrchestratorUrl) { $argLine += " -OrchestratorUrl `"$OrchestratorUrl`"" }
    if ($NoPull)          { $argLine += " -NoPull" }
    if ($NoFirewall)      { $argLine += " -NoFirewall" }
    if ($CaFile)          { $argLine += " -CaFile `"$CaFile`"" }
    if ($HttpsPort)       { $argLine += " -HttpsPort $HttpsPort" }
    if ($AgentPort)       { $argLine += " -AgentPort $AgentPort" }
    if ($Replace)         { $argLine += " -Replace" }

    Write-Host "The installer needs Administrator rights: approve the Windows prompt. Waiting for the elevated run..."
    try {
        $process = Start-Process powershell -ArgumentList $argLine -Verb RunAs -Wait -PassThru
    } catch {
        Remove-Item -Force -ErrorAction SilentlyContinue $secrets, $log
        throw "The installer was not run: the request for Administrator rights was declined or failed ($($_.Exception.Message)). Nothing was installed."
    }

    if (Test-Path $log) {
        Get-Content $log | ForEach-Object { Write-Host $_ }
        Remove-Item -Force -ErrorAction SilentlyContinue $log
    } else {
        Write-Warning "The elevated run left no output."
    }
    Remove-Item -Force -ErrorAction SilentlyContinue $secrets

    return [int]$process.ExitCode
}

# --- run ---------------------------------------------------------------------
try { Read-Options } catch {
    Microsoft.PowerShell.Utility\Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}
if ($LogFile) {
    # The elevated run: what the installer says also goes to the log that the first window shows. (No stream
    # redirection: with $ErrorActionPreference = 'Stop' a redirected stderr line of docker would end the run.)
    function Write-Host {
        param([Parameter(Position = 0)]$Object, $ForegroundColor)
        Add-Content -Path $LogFile -Value "$Object"
        Microsoft.PowerShell.Utility\Write-Host @PSBoundParameters
    }
    function Write-Warning {
        param([Parameter(Position = 0)][string]$Message)
        Add-Content -Path $LogFile -Value "WARNING: $Message"
        Microsoft.PowerShell.Utility\Write-Warning $Message
    }
}

$script:InstallExit = 1
try {
    # Out-Host: what mkcert, choco and docker print is shown as it comes, not collected as the function's result.
    Install-Migratrix | Out-Host
} catch {
    $message = "ERROR: $($_.Exception.Message)"
    if ($LogFile) { Add-Content -Path $LogFile -Value $message }
    Microsoft.PowerShell.Utility\Write-Host $message -ForegroundColor Red
    $script:InstallExit = if ($script:FailExit) { $script:FailExit } else { 1 }
} finally {
    if ($SecretsFile) { Remove-Item -Force -ErrorAction SilentlyContinue $SecretsFile }
    if ($script:UpgradeEnvFile) { Remove-Item -Force -ErrorAction SilentlyContinue $script:UpgradeEnvFile }
    # The throw-away Docker config of the image pulls, with the registry login in it.
    if ($script:PullConfigDir) { Remove-Item -Recurse -Force -ErrorAction SilentlyContinue $script:PullConfigDir }
    if ($script:UpgradeLockDir) { Remove-Item -Recurse -Force -ErrorAction SilentlyContinue $script:UpgradeLockDir }
}
exit $script:InstallExit
