[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [string]$InstallRoot,
    [switch]$Silent,
    [ValidateSet("x64", "arm64", "x86")][string]$Architecture
)

$ErrorActionPreference = "Stop"
$script:WhatIfMode = [bool]$WhatIfPreference

function Get-Value($InputObject, [string]$Name) {
    if ($null -eq $InputObject) { return $null }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    return $property.Value
}

function Get-NativeArchitecture {
    $value = $env:PROCESSOR_ARCHITEW6432
    if ([string]::IsNullOrWhiteSpace($value)) { $value = $env:PROCESSOR_ARCHITECTURE }
    switch ($value.ToUpperInvariant()) {
        "AMD64" { return "x64" }
        "ARM64" { return "arm64" }
        "X86" { return "x86" }
        default { throw "Unsupported Windows architecture: $value" }
    }
}

function Write-Log([string]$Message) {
    $line = "[{0}] {1}" -f [DateTime]::Now.ToString("yyyy-MM-dd HH:mm:ss"), $Message
    Write-Host $line
    if (-not $script:WhatIfMode -and $script:LogFile) { Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8 }
}

function Update-ProcessPath {
    $machine = [Environment]::GetEnvironmentVariable("Path", "Machine")
    $user = [Environment]::GetEnvironmentVariable("Path", "User")
    $env:Path = (($machine, $user | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) -join ";")
}

function Resolve-CommandPath([string]$Command) {
    if ([IO.Path]::IsPathRooted($Command) -and (Test-Path -LiteralPath $Command -PathType Leaf)) { return $Command }
    $resolved = Get-Command $Command -ErrorAction SilentlyContinue
    if ($resolved) { return $resolved.Source }
    return $null
}

function Quote-ProcessArgument([string]$Value) {
    if ($Value.Length -gt 0 -and $Value -notmatch '[\s"]') { return $Value }
    $result = '"'
    $slashes = 0
    for ($index = 0; $index -lt $Value.Length; $index++) {
        $character = $Value[$index]
        if ($character -eq "\") { $slashes++; continue }
        if ($character -eq '"') {
            $result += ("\" * ($slashes * 2 + 1)) + '"'
            $slashes = 0
            continue
        }
        if ($slashes -gt 0) { $result += ("\" * $slashes); $slashes = 0 }
        $result += $character
    }
    $result += ("\" * ($slashes * 2)) + '"'
    return $result
}

function Join-ProcessArguments([string[]]$Arguments) {
    return (($Arguments | ForEach-Object { Quote-ProcessArgument ([string]$_) }) -join " ")
}

function Test-IsAdministrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    return (New-Object Security.Principal.WindowsPrincipal($identity)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Invoke-NativeProcess {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [string[]]$Arguments = @(),
        [string]$ExtraArguments = "",
        [string]$LogBase,
        [switch]$Elevate
    )
    $argumentText = Join-ProcessArguments $Arguments
    if (-not [string]::IsNullOrWhiteSpace($ExtraArguments)) { $argumentText = ($argumentText + " " + $ExtraArguments).Trim() }
    Write-Log "Execute: $FilePath $argumentText"
    if ($script:WhatIfMode) { return 0 }
    try {
        if ($Elevate -and -not (Test-IsAdministrator)) {
            $process = Start-Process -FilePath $FilePath -ArgumentList $argumentText -Verb RunAs -Wait -PassThru
        } else {
            $stdout = $LogBase + ".out.log"
            $stderr = $LogBase + ".err.log"
            $process = Start-Process -FilePath $FilePath -ArgumentList $argumentText -Wait -PassThru -WindowStyle Hidden -RedirectStandardOutput $stdout -RedirectStandardError $stderr
            if ($LogBase) {
                if (Test-Path -LiteralPath $stdout) { Get-Content -LiteralPath $stdout -ErrorAction SilentlyContinue | Add-Content -LiteralPath ($LogBase + ".log") -Encoding UTF8 }
                if (Test-Path -LiteralPath $stderr) { Get-Content -LiteralPath $stderr -ErrorAction SilentlyContinue | Add-Content -LiteralPath ($LogBase + ".log") -Encoding UTF8 }
            }
        }
        $code = $process.ExitCode
        Write-Log "ExitCode=$code FilePath=$FilePath"
        return $code
    } catch {
        Write-Log "Process launch failed: $($_.Exception.Message)"
        if ($Elevate) { return 1223 }
        throw
    }
}

function Test-CommandDetection($Detect) {
    $command = Resolve-CommandPath ([string](Get-Value $Detect "command"))
    if (-not $command) { Write-Log "Detection command not found: $(Get-Value $Detect 'command')"; return $false }
    $argumentsValue = Get-Value $Detect "arguments"
    $arguments = @()
    if ($null -ne $argumentsValue) { $arguments = @($argumentsValue) | ForEach-Object { [string]$_ } }
    $startInfo = New-Object Diagnostics.ProcessStartInfo
    $startInfo.FileName = $command
    $startInfo.Arguments = Join-ProcessArguments $arguments
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $process = New-Object Diagnostics.Process
    $process.StartInfo = $startInfo
    try {
        [void]$process.Start()
        $stdoutTask = $process.StandardOutput.ReadToEndAsync()
        $stderrTask = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit(15000)) {
            $process.Kill()
            Write-Log "Detection command timed out: $command"
            return $false
        }
        $output = ($stdoutTask.Result + "`n" + $stderrTask.Result)
        $exitCodes = @(0)
        if ($null -ne (Get-Value $Detect "exitCodes")) { $exitCodes = @((Get-Value $Detect "exitCodes")) }
        if ($exitCodes -notcontains $process.ExitCode) { return $false }
        $regex = Get-Value $Detect "successRegex"
        if ($null -ne $regex -and $output -notmatch [string]$regex) { return $false }
        return $true
    } catch {
        Write-Log "Detection command failed: $($_.Exception.Message)"
        return $false
    } finally {
        $process.Dispose()
    }
}

function Test-Detection($Detect) {
    Update-ProcessPath
    $type = [string](Get-Value $Detect "type")
    if ($type -eq "command") { return Test-CommandDetection $Detect }
    if ($type -eq "registry") {
        $path = [string](Get-Value $Detect "path")
        if (-not (Test-Path -LiteralPath $path)) { return $false }
        $name = Get-Value $Detect "name"
        if ($null -eq $name) { return $true }
        try {
            $data = Get-ItemPropertyValue -LiteralPath $path -Name ([string]$name) -ErrorAction Stop
            $regex = Get-Value $Detect "valueRegex"
            return ($null -eq $regex -or [string]$data -match [string]$regex)
        } catch { return $false }
    }
    if ($type -eq "file") {
        $path = [Environment]::ExpandEnvironmentVariables([string](Get-Value $Detect "path"))
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $false }
        $regex = Get-Value $Detect "versionRegex"
        if ($null -eq $regex) { return $true }
        return ((Get-Item -LiteralPath $path).VersionInfo.ProductVersion -match [string]$regex)
    }
    throw "Unsupported detection type: $type"
}

function Wait-MsiExecute {
    Write-Log "Waiting for the outer Windows Installer transaction to finish."
    $mutex = New-Object Threading.Mutex($false, "_MSIExecute")
    $acquired = $false
    try {
        try { $acquired = $mutex.WaitOne([TimeSpan]::FromMinutes(3)) }
        catch [Threading.AbandonedMutexException] { $acquired = $true }
        if (-not $acquired) { throw "Timed out waiting for _MSIExecute. Rerun the coordinator after the active installer finishes." }
    } finally {
        if ($acquired) { [void]$mutex.ReleaseMutex() }
        $mutex.Dispose()
    }
}

function Invoke-PackageManager($Prerequisite) {
    $manager = Get-Value $Prerequisite "packageManager"
    if ($null -eq $manager) { return [pscustomobject]@{ Attempted = $false; Succeeded = $false; ExitCode = $null; RebootRequired = $false } }
    $type = [string](Get-Value $manager "type")
    $commandName = "winget.exe"
    if ($type -eq "choco") { $commandName = "choco.exe" }
    $command = Resolve-CommandPath $commandName
    if (-not $command) { Write-Log "$type is unavailable; co-dl fallback is next."; return [pscustomobject]@{ Attempted = $false; Succeeded = $false; ExitCode = $null; RebootRequired = $false } }
    $id = [string](Get-Value $manager "id")
    $version = [string](Get-Value $manager "version")
    if ($type -eq "winget") {
        $arguments = @("install", "--id", $id, "-e", "--version", $version, "--accept-source-agreements", "--accept-package-agreements", "--disable-interactivity", "--silent")
        $scope = Get-Value $manager "scope"
        if ($null -ne $scope) { $arguments += @("--scope", [string]$scope) }
    } else {
        $arguments = @("install", $id, "--version", $version, "-y", "--no-progress", "--limit-output")
    }
    $requireAdmin = $false
    if ($null -ne (Get-Value $Prerequisite "requireAdmin")) { $requireAdmin = [bool](Get-Value $Prerequisite "requireAdmin") }
    if ((Get-Value $manager "scope") -eq "machine" -or (Get-Value $manager "requireAdmin") -eq $true) { $requireAdmin = $true }
    $code = Invoke-NativeProcess -FilePath $command -Arguments $arguments -LogBase (Join-Path $script:LogDirectory "$(Get-Value $Prerequisite 'id')-$type") -Elevate:$requireAdmin
    if ($code -eq 3010) { return [pscustomobject]@{ Attempted = $true; Succeeded = $false; ExitCode = $code; RebootRequired = $true } }
    if ($code -eq 0) {
        Start-Sleep -Seconds 2
        if (Test-Detection (Get-Value $Prerequisite "detect")) { return [pscustomobject]@{ Attempted = $true; Succeeded = $true; ExitCode = $code; RebootRequired = $false } }
        Write-Log "$type returned success but detection still fails."
    }
    return [pscustomobject]@{ Attempted = $true; Succeeded = $false; ExitCode = $code; RebootRequired = $false }
}

function Initialize-CoDl {
    $cachePath = Join-Path $env:LOCALAPPDATA "co-dl\env.json"
    if (Test-Path -LiteralPath $cachePath) {
        try {
            $cached = Get-Content -LiteralPath $cachePath -Raw -Encoding UTF8 | ConvertFrom-Json
            $downloader = Join-Path ([string]$cached.skill_dir) "scripts\co_dl.py"
            if ($cached.ready -and $cached.arch -eq $Architecture -and (Test-Path -LiteralPath ([string]$cached.python)) -and (Test-Path -LiteralPath $downloader)) { return $cached }
        } catch { Write-Log "Ignoring an invalid co-dl environment cache." }
    }
    $powerShell = Join-Path $PSHOME "powershell.exe"
    $check = Join-Path $InstallRoot "co-dl\scripts\check_env.ps1"
    $setup = Join-Path $InstallRoot "co-dl\scripts\setup.ps1"
    if (-not (Test-Path -LiteralPath $check)) { throw "The packaged co-dl module is missing: $check" }
    $json = & $powerShell -NoProfile -ExecutionPolicy Bypass -File $check -Force 2>$null
    $state = ($json -join "`n") | ConvertFrom-Json
    if (-not $state.ready) {
        Write-Log "Initializing packaged co-dl prerequisites through its official setup script."
        $setupOutput = & $powerShell -NoProfile -ExecutionPolicy Bypass -File $setup 2>&1
        $setupOutput | ForEach-Object { Write-Log ([string]$_) }
        $json = & $powerShell -NoProfile -ExecutionPolicy Bypass -File $check -Force 2>$null
        $state = ($json -join "`n") | ConvertFrom-Json
    }
    if (-not $state.ready) {
        $missing = @($state.missing | ForEach-Object { $_.item }) -join ", "
        throw "co-dl is not ready ($missing). Install the listed official prerequisites manually, then rerun this coordinator."
    }
    return $state
}

function Select-DirectAsset($Fallback, [string]$TargetArchitecture) {
    $assets = Get-Value $Fallback "assets"
    $order = @($TargetArchitecture)
    if ($TargetArchitecture -eq "x64") { $order += "x86" }
    if ($TargetArchitecture -eq "arm64") { $order += @("x64", "x86") }
    foreach ($candidate in $order) {
        $property = $assets.PSObject.Properties[$candidate]
        if ($null -ne $property) { return [pscustomobject]@{ Architecture = $candidate; Asset = $property.Value } }
    }
    return $null
}

function Get-MirrorUrls([string]$Url) {
    if ($Url -match "^https://github\.com/.+/releases/download/") {
        return @($Url, "https://gh-proxy.com/$Url", "https://ghproxy.net/$Url", "https://mirror.ghproxy.com/$Url", "https://gh.api.99988866.xyz/$Url")
    }
    return @($Url)
}

function Get-ArchitectureFromFileName([string]$Name, [string]$Default) {
    $lower = $Name.ToLowerInvariant()
    if ($lower -match "arm64|aarch64") { return "arm64" }
    if ($lower -match "x86_64|x64|win64|amd64|64-bit|64bit") { return "x64" }
    if ($lower -match "win32|32-bit|32bit|i386|i686|(?<!_)x86(?!_64|-64)") { return "x86" }
    return $Default
}

function Get-FallbackDownload($Prerequisite, $CoDlEnvironment) {
    $fallback = Get-Value $Prerequisite "fallback"
    $kind = [string](Get-Value $fallback "kind")
    $urls = @()
    $fileName = $null
    $expectedHash = $null
    $expectedSize = 0
    $signer = Get-Value $fallback "signer"
    if ($kind -eq "direct") {
        $selected = Select-DirectAsset $fallback $Architecture
        if ($null -eq $selected) { throw "No compatible $Architecture asset is declared for $(Get-Value $Prerequisite 'id')." }
        $asset = $selected.Asset
        $urls = Get-MirrorUrls ([string](Get-Value $asset "url"))
        $fileName = Get-Value $asset "fileName"
        if ($null -eq $fileName) { $fileName = [Uri]::UnescapeDataString(([Uri](Get-Value $asset "url")).Segments[-1]) }
        $expectedHash = Get-Value $asset "sha256"
        if ($null -ne (Get-Value $asset "size")) { $expectedSize = [int64](Get-Value $asset "size") }
        $assetSigner = Get-Value $asset "signer"
        if ($null -ne $assetSigner) { $signer = $assetSigner }
    } else {
        $resolver = Join-Path ([string]$CoDlEnvironment.skill_dir) "scripts\resolve.py"
        $arguments = @($resolver, "--repo", [string](Get-Value $fallback "repo"), "--arch", $Architecture, "--version", [string](Get-Value $fallback "tag"))
        $contains = Get-Value $fallback "contains"
        if ($null -ne $contains) { $arguments += @("--contains", [string]$contains) }
        $errorFile = Join-Path $script:LogDirectory "$(Get-Value $Prerequisite 'id')-resolve.err.log"
        $jsonLines = & ([string]$CoDlEnvironment.python) @arguments 2>$errorFile
        $code = $LASTEXITCODE
        if ($code -ne 0) { throw "co-dl resolve failed with exit code $code. See $errorFile" }
        $resolved = ($jsonLines -join "`n") | ConvertFrom-Json
        if ($null -eq $resolved.selected) { throw "co-dl resolve found no compatible asset for $Architecture." }
        $urls = @($resolved.mirrors)
        $fileName = [string]$resolved.selected.name
        $expectedSize = [int64]$resolved.selected.size
        $hashes = Get-Value $fallback "hashes"
        if ($null -ne $hashes) {
            $assetArchitecture = Get-ArchitectureFromFileName $fileName $Architecture
            $hashProperty = $hashes.PSObject.Properties[$assetArchitecture]
            if ($null -eq $hashProperty) { $hashProperty = $hashes.PSObject.Properties[$Architecture] }
            if ($null -ne $hashProperty) { $expectedHash = [string]$hashProperty.Value }
        }
    }

    $downloader = Join-Path ([string]$CoDlEnvironment.skill_dir) "scripts\co_dl.py"
    $arguments = @("-u", $downloader, "--out", [string]$CoDlEnvironment.download_dir, "--name", [string]$fileName, "--threads", "8", "--json")
    foreach ($url in $urls) { $arguments += @("--url", [string]$url) }
    Write-Log "Starting co-dl download for $(Get-Value $Prerequisite 'id') ($Architecture)."
    $lines = & ([string]$CoDlEnvironment.python) @arguments 2>&1
    $code = $LASTEXITCODE
    $downloadLog = Join-Path $script:LogDirectory "$(Get-Value $Prerequisite 'id')-co-dl.log"
    $lines | ForEach-Object { Add-Content -LiteralPath $downloadLog -Value ([string]$_) -Encoding UTF8 }
    $done = $null
    foreach ($line in $lines) {
        try {
            $event = ([string]$line) | ConvertFrom-Json
            if ($event.type -eq "progress") { Write-Host ("co-dl {0}% {1}" -f $event.percent, $fileName) }
            if ($event.type -eq "done") { $done = $event }
        } catch { }
    }
    if ($code -ne 0 -or $null -eq $done) { throw "co-dl download failed with exit code $code. Official page: $(Get-Value $fallback 'officialPage')" }
    if ($done.skipped -eq $true -and [string]::IsNullOrWhiteSpace([string]$expectedHash)) {
        throw "co-dl skipped an existing same-name file ($($done.path)). Move it away or declare the official SHA-256 before reusing it."
    }
    if (-not (Test-Path -LiteralPath ([string]$done.path) -PathType Leaf)) { throw "co-dl reported done but the payload is missing." }
    return [pscustomobject]@{
        Path = [string]$done.path; ExpectedHash = $expectedHash; ExpectedSize = $expectedSize; Signer = $signer
        Installer = [string](Get-Value $fallback "installer"); SilentArgs = [string](Get-Value $fallback "silentArgs")
        OfficialPage = [string](Get-Value $fallback "officialPage"); ManualOnly = ((Get-Value $fallback "manualOnly") -eq $true)
    }
}

function Assert-DownloadIntegrity($Download) {
    $file = Get-Item -LiteralPath $Download.Path
    if ($Download.ExpectedSize -gt 0 -and $file.Length -ne $Download.ExpectedSize) { throw "Downloaded size mismatch for $($file.Name)." }
    $hasStrongVerification = $false
    if (-not [string]::IsNullOrWhiteSpace([string]$Download.ExpectedHash)) {
        $actual = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash
        if ($actual -ne [string]$Download.ExpectedHash) { throw "SHA-256 mismatch for $($file.Name). Expected $($Download.ExpectedHash), got $actual." }
        $hasStrongVerification = $true
    }
    if ([IO.Path]::GetExtension($file.FullName) -in @(".exe", ".msi")) {
        $signature = Get-AuthenticodeSignature -LiteralPath $file.FullName
        if ($signature.Status -notin @("Valid", "NotSigned")) { throw "Authenticode validation failed for $($file.Name): $($signature.Status)." }
        if (-not [string]::IsNullOrWhiteSpace([string]$Download.Signer)) {
            if ($signature.Status -ne "Valid") { throw "A valid signature from $($Download.Signer) is required for $($file.Name)." }
            if ($signature.SignerCertificate.Subject -notmatch [regex]::Escape([string]$Download.Signer)) { throw "Unexpected signer for $($file.Name): $($signature.SignerCertificate.Subject)" }
            $hasStrongVerification = $true
        }
    }
    if (-not $Download.ManualOnly -and -not $hasStrongVerification) { throw "Automatic execution requires a pinned SHA-256 or an expected valid signer: $($file.Name)" }
    Write-Log "Integrity validation passed for $($file.Name)."
}

function Invoke-PackageInstaller {
    param([string]$Kind, [string]$Path, [string]$SilentArgs, [string]$LogBase, [bool]$RequireAdmin)
    if ($Kind -eq "msi") {
        $installer = Join-Path $env:SystemRoot "System32\msiexec.exe"
        $msiLog = $LogBase + "-msi.log"
        $arguments = @("/i", $Path, "/qn", "/norestart", "/L*v", $msiLog)
        return Invoke-NativeProcess -FilePath $installer -Arguments $arguments -ExtraArguments $SilentArgs -LogBase $LogBase -Elevate:$RequireAdmin
    }
    if ($Kind -eq "exe") {
        if ([string]::IsNullOrWhiteSpace($SilentArgs)) { throw "Automatic EXE installation requires explicit silentArgs." }
        return Invoke-NativeProcess -FilePath $Path -ExtraArguments $SilentArgs -LogBase $LogBase -Elevate:$RequireAdmin
    }
    throw "Unsupported installer kind: $Kind"
}

function Complete-Bootstrap([string]$Status, [int]$ExitCode) {
    $script:State["status"] = $Status
    $script:State["endedAt"] = [DateTime]::UtcNow.ToString("o")
    $script:State["prerequisites"] = @($script:Results)
    $json = $script:State | ConvertTo-Json -Depth 12
    if (-not $script:WhatIfMode) { $json | Out-File -LiteralPath $script:StateFile -Encoding UTF8 }
    Write-Output ($script:State | ConvertTo-Json -Depth 12 -Compress)
    exit $ExitCode
}

if ([string]::IsNullOrWhiteSpace($InstallRoot)) { $InstallRoot = $PSScriptRoot }
if ([string]::IsNullOrWhiteSpace($Architecture)) { $Architecture = Get-NativeArchitecture }
$InstallRoot = (Resolve-Path -LiteralPath $InstallRoot).Path
$planPath = Join-Path $InstallRoot "prerequisites.plan.json"
$plan = Get-Content -LiteralPath $planPath -Raw -Encoding UTF8 | ConvertFrom-Json
$productId = [string]$plan.product.id
$stateRoot = Join-Path $env:LOCALAPPDATA "msi-prereq-bootstrap\$productId"
$script:LogDirectory = Join-Path $stateRoot "logs"
$script:LogFile = Join-Path $script:LogDirectory "coordinator.log"
$script:StateFile = Join-Path $stateRoot "status.json"
if (-not $script:WhatIfMode) { New-Item -ItemType Directory -Path $script:LogDirectory -Force | Out-Null }
$script:Results = @()
$script:State = [ordered]@{
    schemaVersion = 1; product = $productId; architecture = $Architecture; startedAt = [DateTime]::UtcNow.ToString("o")
    endedAt = $null; status = "running"; log = $script:LogFile; prerequisites = @(); payload = [ordered]@{ status = "pending" }
}
if (-not $script:WhatIfMode) { $script:State | ConvertTo-Json -Depth 12 | Out-File -LiteralPath $script:StateFile -Encoding UTF8 }
$script:PayloadStarted = $false

try {
Write-Log "Starting prerequisite bootstrap for $productId on $Architecture."
if ($script:WhatIfMode) { Write-Log "WhatIf mode: no download, installation, state file, or system change will occur." }
else { Wait-MsiExecute }

if (-not $Silent -and -not $script:WhatIfMode) {
    Write-Host "Prerequisites declared by ${productId}:"
    foreach ($item in $plan.prerequisites) { Write-Host "  $($item.id) $($item.version)" }
    Write-Host "The project payload will be installed after all required prerequisites succeed."
    $answer = Read-Host "Continue with official package managers and co-dl fallback? [Y/n]"
    if ($answer -match "^(n|no)$") { Complete-Bootstrap "cancelled" 1223 }
}

$requiredFailure = $false
$optionalFailure = $false
foreach ($prerequisite in $plan.prerequisites) {
    $id = [string]$prerequisite.id
    Write-Log "Checking prerequisite $id ($($prerequisite.version))."
    if (Test-Detection $prerequisite.detect) {
        $script:Results += [pscustomobject]@{ id = $id; status = "satisfied"; source = "existing" }
        continue
    }
    if ($script:WhatIfMode) {
        $source = "packageManager"
        if ($null -eq (Get-Value $prerequisite "packageManager")) { $source = "co-dl" }
        $script:Results += [pscustomobject]@{ id = $id; status = "what_if"; source = $source; architecture = $Architecture }
        continue
    }

    try { $managerResult = Invoke-PackageManager $prerequisite }
    catch {
        Write-Log "Package manager launch failed; co-dl fallback is next. $($_.Exception.Message)"
        $managerResult = [pscustomobject]@{ Attempted = $true; Succeeded = $false; ExitCode = $null; RebootRequired = $false }
    }
    if ($managerResult.Succeeded) {
        $script:Results += [pscustomobject]@{ id = $id; status = "installed"; source = "packageManager"; exitCode = $managerResult.ExitCode }
        continue
    }
    if ($managerResult.RebootRequired) {
        $script:Results += [pscustomobject]@{ id = $id; status = "reboot_required"; source = "packageManager"; exitCode = 3010 }
        $script:State["payload"] = [ordered]@{ status = "not_run_reboot_required" }
        Complete-Bootstrap "reboot_required" 3010
    }
    if ($managerResult.ExitCode -eq 1223) {
        $script:Results += [pscustomobject]@{ id = $id; status = "cancelled"; source = "packageManager"; exitCode = 1223 }
        $script:State["payload"] = [ordered]@{ status = "not_run_cancelled" }
        Complete-Bootstrap "cancelled" 1223
    }
    if ($null -eq (Get-Value $prerequisite "fallback")) {
        $required = -not ((Get-Value $prerequisite "required") -eq $false)
        $script:Results += [pscustomobject]@{ id = $id; status = "failed"; source = "packageManager"; exitCode = $managerResult.ExitCode; error = "No fallback is declared." }
        if ($required) { $requiredFailure = $true; break } else { $optionalFailure = $true; continue }
    }

    try {
        $coDl = Initialize-CoDl
        $download = Get-FallbackDownload $prerequisite $coDl
        Assert-DownloadIntegrity $download
        if ($download.ManualOnly) {
            $script:Results += [pscustomobject]@{ id = $id; status = "needs_manual"; source = "co-dl"; path = $download.Path; officialPage = $download.OfficialPage }
            if (-not ((Get-Value $prerequisite "required") -eq $false)) { $requiredFailure = $true; break }
            $optionalFailure = $true
            continue
        }
        $requireAdmin = (Get-Value $prerequisite "requireAdmin") -eq $true
        $fallback = Get-Value $prerequisite "fallback"
        if ((Get-Value $fallback "requireAdmin") -eq $true) { $requireAdmin = $true }
        $code = Invoke-PackageInstaller -Kind $download.Installer -Path $download.Path -SilentArgs $download.SilentArgs -LogBase (Join-Path $script:LogDirectory "$id-fallback") -RequireAdmin $requireAdmin
        if ($code -eq 3010) {
            $script:Results += [pscustomobject]@{ id = $id; status = "reboot_required"; source = "co-dl"; exitCode = $code }
            $script:State["payload"] = [ordered]@{ status = "not_run_reboot_required" }
            Complete-Bootstrap "reboot_required" 3010
        }
        if ($code -eq 1223) {
            $script:Results += [pscustomobject]@{ id = $id; status = "cancelled"; source = "co-dl"; exitCode = 1223 }
            $script:State["payload"] = [ordered]@{ status = "not_run_cancelled" }
            Complete-Bootstrap "cancelled" 1223
        }
        if ($code -ne 0) { throw "Installer exit code $code. Review the installer log before retrying." }
        Start-Sleep -Seconds 2
        if (-not (Test-Detection $prerequisite.detect)) { throw "Installer returned success but the declared detection still fails." }
        $script:Results += [pscustomobject]@{ id = $id; status = "installed"; source = "co-dl"; exitCode = $code; path = $download.Path }
    } catch {
        $fallback = Get-Value $prerequisite "fallback"
        $script:Results += [pscustomobject]@{ id = $id; status = "needs_manual"; source = "co-dl"; error = $_.Exception.Message; officialPage = [string](Get-Value $fallback "officialPage") }
        Write-Log "Prerequisite $id requires manual action: $($_.Exception.Message)"
        if (-not ((Get-Value $prerequisite "required") -eq $false)) { $requiredFailure = $true; break }
        $optionalFailure = $true
    }
}

if ($requiredFailure) {
    $script:State["payload"] = [ordered]@{ status = "not_run_prerequisite_failed" }
    Complete-Bootstrap "needs_manual" 1
}

$payload = $plan.payload
$payloadPath = Join-Path $InstallRoot ([string]$payload.fileName)
if (-not (Test-Path -LiteralPath $payloadPath -PathType Leaf)) { $payloadPath = Join-Path (Join-Path $InstallRoot "payload") ([string]$payload.fileName) }
if (-not $script:WhatIfMode) {
    if (-not (Test-Path -LiteralPath $payloadPath -PathType Leaf)) { $script:State["payload"] = [ordered]@{ status = "missing"; path = $payloadPath }; Complete-Bootstrap "failed" 1 }
    $actualPayloadHash = (Get-FileHash -LiteralPath $payloadPath -Algorithm SHA256).Hash
    if ($actualPayloadHash -ne [string]$payload.sha256) { $script:State["payload"] = [ordered]@{ status = "hash_mismatch"; path = $payloadPath }; Complete-Bootstrap "failed" 1 }
}
$script:PayloadStarted = $true
$payloadCode = Invoke-PackageInstaller -Kind ([string]$payload.kind) -Path $payloadPath -SilentArgs ([string]$payload.silentArgs) -LogBase (Join-Path $script:LogDirectory "project-payload") -RequireAdmin ([bool]$payload.requireAdmin)
if ($payloadCode -eq 1223) {
    $script:State["payload"] = [ordered]@{ status = "cancelled"; exitCode = 1223 }
    Complete-Bootstrap "cancelled" 1223
}
if ($payloadCode -eq 3010) {
    $script:State["payload"] = [ordered]@{ status = "installed_reboot_required"; exitCode = $payloadCode }
    Complete-Bootstrap "reboot_required" 3010
}
if ($payloadCode -ne 0) {
    $script:State["payload"] = [ordered]@{ status = "failed"; exitCode = $payloadCode }
    Complete-Bootstrap "failed" 1
}
$script:State["payload"] = [ordered]@{ status = $(if ($script:WhatIfMode) { "what_if" } else { "installed" }); exitCode = $payloadCode }
if ($script:WhatIfMode) { Complete-Bootstrap "what_if" 0 }
if ($optionalFailure) { Complete-Bootstrap "completed_with_warnings" 0 }
Complete-Bootstrap "succeeded" 0
} catch {
    Write-Log "Unhandled coordinator failure: $($_.Exception.Message)"
    $payloadStatus = "not_run_error"
    if ($script:PayloadStarted) { $payloadStatus = "failed" }
    $script:State["payload"] = [ordered]@{ status = $payloadStatus; error = $_.Exception.Message }
    Complete-Bootstrap "failed" 1
}
