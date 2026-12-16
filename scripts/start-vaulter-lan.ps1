$ErrorActionPreference = "Stop"
$ControlUrl = "http://127.0.0.1:6061"
$ReleaseApi = "https://api.github.com/repos/Krish-006-19/vaulter/releases/latest"
$InstallDirectory = Join-Path $env:LOCALAPPDATA "Vaulter\bin"
$LogDirectory = Join-Path $env:LOCALAPPDATA "Vaulter\logs"
$FirewallRuleName = "Vaulter Vault TCP 6060 (Local Subnet)"

New-Item -ItemType Directory -Path $InstallDirectory, $LogDirectory -Force | Out-Null
Write-Host ""
Write-Host "VAULTER - WINDOWS LAN CONNECTION SETUP" -ForegroundColor Green
Write-Host "This configures private-LAN access and runs the host helper in the background."
Write-Host ""

Write-Host "[1/5] Checking the Vaulter controller..."
try {
    $health = Invoke-RestMethod -Uri "$ControlUrl/healthz" -TimeoutSec 4
}
catch {
    throw "Cannot reach $ControlUrl. Start the Vaulter Docker container first. It must publish -p 127.0.0.1:6061:6061. Details: $($_.Exception.Message)"
}
if (-not $health.ok) { throw "The Vaulter controller is unhealthy. Check: docker logs ghost-vault" }
$helperProtocol = 0
if ($health.capabilities -and $null -ne $health.capabilities.lanHelperProtocol) {
    $helperProtocol = [int]$health.capabilities.lanHelperProtocol
}
if ($helperProtocol -lt 1) {
    throw "The running Docker image is outdated. Update the container with the latest Vaulter image and reattach the existing ghost-vault-data volume. Do NOT delete that volume."
}

Write-Host "[2/5] Checking Docker's LAN port mapping..."
$dockerCommand = Get-Command docker -ErrorAction SilentlyContinue
if ($dockerCommand) {
    $portMappings = @(& docker port ghost-vault 6060/tcp 2>$null)
    $dockerExitCode = $LASTEXITCODE
    if ($dockerExitCode -eq 0 -and $portMappings.Count -gt 0) {
        $externalBinding = $portMappings | Where-Object { $_ -match '^(0\.0\.0\.0:|\[::\]:|:::)\d+$' }
        if (-not $externalBinding) {
            throw "Docker publishes port 6060 only on localhost: $($portMappings -join ', '). Phones cannot reach a localhost-only binding. Recreate with -p 6060:6060 and keep -v ghost-vault-data:/app/data."
        }
        Write-Host "Dashboard published for LAN access: $($externalBinding -join ', ')" -ForegroundColor Green
    }
    elseif ($dockerExitCode -ne 0) {
        Write-Warning "Could not inspect 'ghost-vault' port mapping. Verify that Docker publishes 6060 beyond 127.0.0.1."
    }
}
else {
    Write-Warning "Docker CLI is not on PATH; the container port mapping could not be verified."
}

Write-Host "[3/5] Preparing the Windows firewall rule..."
try {
    $physicalInterfaceIndexes = @(Get-NetAdapter -Physical -ErrorAction Stop |
        Where-Object { $_.Status -eq "Up" } |
        Select-Object -ExpandProperty ifIndex)
    if ($physicalInterfaceIndexes.Count -eq 0) { throw "No active physical Wi-Fi/Ethernet adapter was found." }
    $defaultRoute = Get-NetRoute -AddressFamily IPv4 -DestinationPrefix "0.0.0.0/0" -ErrorAction Stop |
        Where-Object { $physicalInterfaceIndexes -contains $_.InterfaceIndex } |
        Sort-Object RouteMetric | Select-Object -First 1
    if (-not $defaultRoute) { throw "No IPv4 default route was found on a physical Wi-Fi/Ethernet adapter. Check your home network connection." }
    $networkProfile = Get-NetConnectionProfile -InterfaceIndex $defaultRoute.InterfaceIndex -ErrorAction Stop |
        Select-Object -First 1
    if (-not $networkProfile) { throw "Windows could not identify the active network profile." }
}
catch {
    throw "Could not inspect the active Windows network. $($_.Exception.Message)"
}

$makeNetworkPrivate = $false
if ($networkProfile.NetworkCategory -eq "Public") {
    Write-Host ""
    Write-Host "Windows currently marks '$($networkProfile.Name)' as PUBLIC." -ForegroundColor Yellow
    Write-Host "Only change this setting on your trusted home/private network."
    $confirmation = Read-Host "Is this your trusted home network? Type PRIVATE to change it to Private"
    if ($confirmation -cne "PRIVATE") {
        throw "No firewall changes made. Use a trusted home network and set its Windows profile to Private."
    }
    $makeNetworkPrivate = $true
}
elseif ($networkProfile.NetworkCategory -eq "Private") {
    Write-Host "Active network is Private: $($networkProfile.Name)"
}
elseif ($networkProfile.NetworkCategory -eq "DomainAuthenticated") {
    Write-Host "Active network is Domain authenticated: $($networkProfile.Name)"
}
else {
    throw "Unsupported Windows network profile '$($networkProfile.NetworkCategory)'. Use a trusted Private home network."
}

$firewallProfile = if ($networkProfile.NetworkCategory -eq "DomainAuthenticated" -and -not $makeNetworkPrivate) { "Domain" } else { "Private" }
$networkProfileCommand = ""
if ($makeNetworkPrivate) {
    $networkProfileCommand = "Set-NetConnectionProfile -InterfaceIndex $($defaultRoute.InterfaceIndex) -NetworkCategory Private -ErrorAction Stop"
}
$firewallLog = Join-Path $LogDirectory "firewall-setup.log"
$firewallScript = @'
$ErrorActionPreference = "Stop"
try {
    __NETWORK_PROFILE_COMMAND__
    $oldRule = Get-NetFirewallRule -DisplayName "__FIREWALL_RULE_NAME__" -ErrorAction SilentlyContinue
    if ($oldRule) { $oldRule | Remove-NetFirewallRule -ErrorAction Stop }
    New-NetFirewallRule -DisplayName "__FIREWALL_RULE_NAME__" -Direction Inbound -Action Allow -Protocol TCP -LocalPort 6060 -RemoteAddress LocalSubnet -Profile __FIREWALL_PROFILE__ -Description "Vaulter dashboard access from the trusted local subnet only." | Out-Null
    "OK" | Set-Content -LiteralPath (Join-Path $env:LOCALAPPDATA "Vaulter\logs\firewall-setup.log") -Encoding UTF8
}
catch {
    $_ | Out-String | Set-Content -LiteralPath (Join-Path $env:LOCALAPPDATA "Vaulter\logs\firewall-setup.log") -Encoding UTF8
    exit 1
}
'@
$firewallScript = $firewallScript.Replace("__NETWORK_PROFILE_COMMAND__", $networkProfileCommand)
$firewallScript = $firewallScript.Replace("__FIREWALL_RULE_NAME__", $FirewallRuleName)
$firewallScript = $firewallScript.Replace("__FIREWALL_PROFILE__", $firewallProfile)
$encodedFirewallScript = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($firewallScript))
$powerShellExe = Join-Path $PSHOME "powershell.exe"

Write-Host "Requesting permission to configure the firewall (Windows may show a UAC prompt)..."
try {
    $firewallProcess = Start-Process -FilePath $powerShellExe -ArgumentList "-NoProfile -ExecutionPolicy Bypass -EncodedCommand $encodedFirewallScript" -Verb RunAs -WindowStyle Hidden -Wait -PassThru
}
catch {
    throw "Firewall setup was cancelled or could not be elevated. Required rule: inbound TCP 6060, LocalSubnet only, Private profile. Details: $($_.Exception.Message)"
}
if ($firewallProcess.ExitCode -ne 0) {
    $firewallError = if (Test-Path $firewallLog) { Get-Content $firewallLog -Raw } else { "No firewall diagnostic was written." }
    throw "Could not configure the Windows firewall. $firewallError"
}
Write-Host "Firewall configured: TCP 6060, local subnet only, $firewallProfile profile." -ForegroundColor Green

$architecture = $env:PROCESSOR_ARCHITEW6432
if ([string]::IsNullOrWhiteSpace($architecture)) { $architecture = $env:PROCESSOR_ARCHITECTURE }
switch ($architecture.ToUpperInvariant()) {
    "AMD64" { $assetName = "vaulter-lan-agent-windows-amd64.exe" }
    "ARM64" { $assetName = "vaulter-lan-agent-windows-arm64.exe" }
    default { throw "Unsupported Windows architecture '$architecture'. Vaulter provides AMD64 and ARM64 helpers." }
}

Write-Host "[4/5] Downloading and verifying the LAN helper..."
$headers = @{ "User-Agent" = "Vaulter-LAN-Helper-Launcher"; "Accept" = "application/vnd.github+json" }
$release = Invoke-RestMethod -Uri $ReleaseApi -Headers $headers -TimeoutSec 20
$binaryAsset = $release.assets | Where-Object { $_.name -eq $assetName } | Select-Object -First 1
$checksumAsset = $release.assets | Where-Object { $_.name -eq "SHA256SUMS" } | Select-Object -First 1
if (-not $binaryAsset -or -not $checksumAsset) {
    throw "Release '$($release.tag_name)' does not contain $assetName and SHA256SUMS. Check https://github.com/Krish-006-19/vaulter/releases."
}

$helperPath = Join-Path $InstallDirectory $assetName
$tempHelperPath = "$helperPath.download"
$checksumPath = Join-Path $InstallDirectory "SHA256SUMS"
Invoke-WebRequest -Uri $binaryAsset.browser_download_url -OutFile $tempHelperPath -Headers $headers -TimeoutSec 120 -UseBasicParsing
Invoke-WebRequest -Uri $checksumAsset.browser_download_url -OutFile $checksumPath -Headers $headers -TimeoutSec 30 -UseBasicParsing
$checksumLine = Get-Content -Path $checksumPath | Where-Object { $_ -match "\s+$([regex]::Escape($assetName))$" } | Select-Object -First 1
if (-not $checksumLine) {
    Remove-Item -LiteralPath $tempHelperPath -Force -ErrorAction SilentlyContinue
    throw "No SHA-256 checksum was published for $assetName."
}
$expectedHash = ($checksumLine -split "\s+")[0].ToLowerInvariant()
$actualHash = (Get-FileHash -Path $tempHelperPath -Algorithm SHA256).Hash.ToLowerInvariant()
if ($expectedHash -ne $actualHash) {
    Remove-Item -LiteralPath $tempHelperPath -Force -ErrorAction SilentlyContinue
    throw "SHA-256 verification failed. The downloaded helper was not executed."
}
Write-Host "Verified SHA-256: $actualHash" -ForegroundColor Green

$existingHelpers = @(Get-CimInstance Win32_Process -Filter "Name = '$assetName'" -ErrorAction SilentlyContinue |
    Where-Object { $_.ExecutablePath -eq $helperPath })
foreach ($existingHelper in $existingHelpers) {
    Stop-Process -Id $existingHelper.ProcessId -Force -ErrorAction SilentlyContinue
}
if ($existingHelpers.Count -gt 0) { Start-Sleep -Milliseconds 500 }
Move-Item -LiteralPath $tempHelperPath -Destination $helperPath -Force

Write-Host "[5/5] Starting the helper in the background..."
$stdoutLog = Join-Path $LogDirectory "lan-agent.log"
$stderrLog = Join-Path $LogDirectory "lan-agent-error.log"
$agentProcess = Start-Process -FilePath $helperPath -WorkingDirectory $InstallDirectory -WindowStyle Hidden -RedirectStandardOutput $stdoutLog -RedirectStandardError $stderrLog -PassThru

Write-Host "Waiting for the host LAN address to register..."
$registeredAddress = $null
for ($attempt = 0; $attempt -lt 20; $attempt++) {
    Start-Sleep -Milliseconds 500
    try {
        $status = Invoke-RestMethod -Uri "$ControlUrl/api/control/status" -TimeoutSec 2
        if ($status.network.helperConnected -and $status.network.publicAddress) {
            $registeredAddress = [string]$status.network.publicAddress
            break
        }
    }
    catch {}
    try {
        $agentProcess.Refresh()
        if ($agentProcess.HasExited) { break }
    }
    catch {}
}
if (-not $registeredAddress) {
    $agentProcess.Refresh()
    $lastError = if (Test-Path $stderrLog) { (Get-Content $stderrLog -Tail 12) -join [Environment]::NewLine } else { "No helper error log was created." }
    $lastOutput = if (Test-Path $stdoutLog) { (Get-Content $stdoutLog -Tail 12) -join [Environment]::NewLine } else { "No helper output was created." }
    throw "The background helper did not register a usable LAN IP. Check Wi-Fi/Ethernet and logs: $stdoutLog ; $stderrLog ; $lastOutput ; $lastError"
}

Write-Host ""
Write-Host "VAULTER IS READY FOR LAN CONNECTIONS" -ForegroundColor Green
Write-Host ("Host address: http://" + $registeredAddress + ":6060")
Write-Host "Helper PID: $($agentProcess.Id)"
Write-Host "Helper logs: $stdoutLog"
Write-Host "The helper is running in the background. You can close this PowerShell window."
Write-Host "To stop it manually: Stop-Process -Id $($agentProcess.Id)"
Write-Host ""
Write-Host "The firewall rule allows TCP 6060 from this local subnet only. Port 6061 remains host-only."
