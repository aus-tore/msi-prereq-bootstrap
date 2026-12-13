[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$ProjectDir,
    [string]$ManifestPath,
    [string]$OutputDir,
    [string]$WixDirectory,
    [ValidateSet("x64", "arm64", "x86")][string]$Architecture,
    [switch]$PlanOnly
)

$ErrorActionPreference = "Stop"
$CoDlCommit = "19931a97e3e8eee023e004453205a0a58273c3e0"
$CoDlRepository = "aus-tore/co-dl"
$WixVersion = "3.14.1"
$WixUrl = "https://github.com/wixtoolset/wix3/releases/download/wix3141rtm/wix314-binaries.zip"
$WixSha256 = "6AC824E1642D6F7277D0ED7EA09411A508F6116BA6FAE0AA5F2C7DAA2FF43D31"
$CoDlHashes = [ordered]@{
    "scripts/co_dl.py" = "5BB48228FA9BBE86C4BE865E9971A88BCF9B5DB310A147C6374018FEA232CC83"
    "scripts/resolve.py" = "71D4259DCC90F247C018483DFA1F88D52EEA2601FE4C1FD802D0FEBB5B1C35D2"
    "scripts/check_env.ps1" = "F2A31982CD4387CF9AF3EFAB94353594E73366D71ADDD2D63F96ECE640AE99C5"
    "scripts/setup.ps1" = "AC39E539CA950126A17F1C5226E950D7F85750AE2123598C783E44CDD8C611D6"
    "LICENSE" = "F4204BC09B5889D96C8A4FECFDCF7D6B8480F9515C4B11F8903E871DF4B578C2"
}

function Get-Value($InputObject, [string]$Name) {
    if ($null -eq $InputObject) { return $null }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    return $property.Value
}

function Assert-True([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw $Message }
}

function Require-String($Value, [string]$Name) {
    Assert-True ($null -ne $Value -and -not [string]::IsNullOrWhiteSpace([string]$Value)) "$Name is required."
    return ([string]$Value).Trim()
}

function Assert-HttpsUrl([string]$Url, [string]$Name) {
    $uri = $null
    Assert-True ([Uri]::TryCreate($Url, [UriKind]::Absolute, [ref]$uri)) "$Name must be an absolute HTTPS URL."
    Assert-True ($uri.Scheme -eq "https") "$Name must use HTTPS."
}

function Test-AllowedHost([string]$HostName, [string[]]$AllowedHosts) {
    foreach ($allowed in $AllowedHosts) {
        $normalized = $allowed.Trim().TrimEnd(".").ToLowerInvariant()
        if ($HostName.Equals($normalized) -or $HostName.EndsWith("." + $normalized)) { return $true }
    }
    return $false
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

function Resolve-ProjectFile([string]$ProjectPath, [string]$Candidate) {
    if ([IO.Path]::IsPathRooted($Candidate)) { return [IO.Path]::GetFullPath($Candidate) }
    return [IO.Path]::GetFullPath((Join-Path $ProjectPath $Candidate))
}

function Get-UrlFileName([string]$Url) {
    $uri = [Uri]$Url
    return [Uri]::UnescapeDataString($uri.Segments[$uri.Segments.Length - 1])
}

function Assert-SafeFileName([string]$FileName, [string]$Name) {
    Assert-True (-not [string]::IsNullOrWhiteSpace($FileName)) "$Name is required."
    Assert-True ($FileName.IndexOfAny([IO.Path]::GetInvalidFileNameChars()) -lt 0 -and $FileName -notmatch "[\\/]") "$Name must be a file name, not a path."
}

function Assert-Sha256([string]$Hash, [string]$Name) {
    Assert-True ($Hash -match "^[0-9a-fA-F]{64}$") "$Name must be a SHA-256 hexadecimal string."
}

function Select-DirectAsset($Fallback, [string]$TargetArchitecture) {
    $assets = Get-Value $Fallback "assets"
    $order = @($TargetArchitecture)
    if ($TargetArchitecture -eq "x64") { $order += "x86" }
    if ($TargetArchitecture -eq "arm64") { $order += @("x64", "x86") }
    foreach ($candidate in $order) {
        $property = $assets.PSObject.Properties[$candidate]
        if ($null -ne $property) {
            return [pscustomobject]@{ Architecture = $candidate; Emulated = ($candidate -ne $TargetArchitecture); Asset = $property.Value }
        }
    }
    return $null
}

function Get-StableProductId([string]$Name) {
    $id = [regex]::Replace($Name.ToLowerInvariant(), "[^a-z0-9-]+", "-").Trim("-")
    Assert-True (-not [string]::IsNullOrWhiteSpace($id)) "product.id is required when product.name has no ASCII letters or digits."
    return $id
}

function Get-StableComponentGuid([string]$UpgradeCode, [string]$ComponentName) {
    $md5 = [Security.Cryptography.MD5]::Create()
    try {
        $bytes = $md5.ComputeHash([Text.Encoding]::UTF8.GetBytes($UpgradeCode + "|" + $ComponentName))
        $hex = (($bytes | ForEach-Object { $_.ToString("x2") }) -join "")
        $text = "{0}-{1}-{2}-{3}-{4}" -f $hex.Substring(0, 8), $hex.Substring(8, 4), $hex.Substring(12, 4), $hex.Substring(16, 4), $hex.Substring(20, 12)
        return [Guid]::Parse($text).ToString().ToUpperInvariant()
    } finally { $md5.Dispose() }
}

function ConvertTo-RtfText([string]$Text) {
    $builder = New-Object Text.StringBuilder
    foreach ($character in $Text.ToCharArray()) {
        $code = [int][char]$character
        if ($character -eq "`r") { continue }
        if ($character -eq "`n") { [void]$builder.Append("\line ") ; continue }
        if ($character -eq "\" -or $character -eq "{" -or $character -eq "}") {
            [void]$builder.Append("\").Append($character)
            continue
        }
        if ($code -gt 127) {
            if ($code -gt 32767) { $code -= 65536 }
            [void]$builder.Append("\u").Append($code).Append("?")
        } else {
            [void]$builder.Append($character)
        }
    }
    return $builder.ToString()
}

function Invoke-BuildDownload([string[]]$Urls, [string]$DestinationFile) {
    $directory = Split-Path -Parent $DestinationFile
    $name = Split-Path -Leaf $DestinationFile
    New-Item -ItemType Directory -Path $directory -Force | Out-Null
    $cachePath = Join-Path $env:LOCALAPPDATA "co-dl\env.json"
    if (Test-Path -LiteralPath $cachePath) {
        try {
            $coDl = Get-Content -LiteralPath $cachePath -Raw -Encoding UTF8 | ConvertFrom-Json
            $downloader = Join-Path ([string]$coDl.skill_dir) "scripts\co_dl.py"
            if ($coDl.ready -and (Test-Path -LiteralPath ([string]$coDl.python)) -and (Test-Path -LiteralPath $downloader)) {
                $arguments = @("-u", $downloader, "--out", $directory, "--name", $name, "--threads", "8", "--json")
                foreach ($url in $Urls) { $arguments += @("--url", $url) }
                $lines = & ([string]$coDl.python) @arguments 2>&1
                $code = $LASTEXITCODE
                $lines | ForEach-Object { Write-Host $_ }
                if ($code -eq 0 -and (Test-Path -LiteralPath $DestinationFile)) { return }
            }
        } catch { Write-Warning "co-dl build download failed; using the official URL directly. $($_.Exception.Message)" }
    }
    Invoke-WebRequest -Uri $Urls[0] -OutFile $DestinationFile -UseBasicParsing -TimeoutSec 180
}

function Get-WixToolset([string]$RequestedDirectory) {
    if (-not [string]::IsNullOrWhiteSpace($RequestedDirectory)) {
        $path = [IO.Path]::GetFullPath($RequestedDirectory)
        Assert-True ((Test-Path -LiteralPath (Join-Path $path "candle.exe")) -and (Test-Path -LiteralPath (Join-Path $path "light.exe"))) "WixDirectory must contain candle.exe and light.exe."
        return $path
    }
    $candle = Get-Command "candle.exe" -ErrorAction SilentlyContinue
    $light = Get-Command "light.exe" -ErrorAction SilentlyContinue
    if ($candle -and $light) { return (Split-Path -Parent $candle.Source) }

    $cache = Join-Path $env:LOCALAPPDATA "msi-prereq-bootstrap\tools\wix3141"
    if ((Test-Path -LiteralPath (Join-Path $cache "candle.exe")) -and (Test-Path -LiteralPath (Join-Path $cache "light.exe"))) { return $cache }

    $download = Join-Path $env:LOCALAPPDATA "msi-prereq-bootstrap\tools\downloads\wix314-binaries.zip"
    $mirrors = @($WixUrl, "https://gh-proxy.com/$WixUrl", "https://ghproxy.net/$WixUrl", "https://mirror.ghproxy.com/$WixUrl", "https://gh.api.99988866.xyz/$WixUrl")
    Invoke-BuildDownload $mirrors $download
    $actualHash = (Get-FileHash -LiteralPath $download -Algorithm SHA256).Hash
    Assert-True ($actualHash -eq $WixSha256) "WiX archive SHA-256 mismatch. Expected $WixSha256, got $actualHash."
    $extract = Join-Path $env:TEMP ("wix3141-" + [Guid]::NewGuid().ToString("N"))
    try {
        Expand-Archive -LiteralPath $download -DestinationPath $extract -Force
        Assert-True ((Test-Path -LiteralPath (Join-Path $extract "candle.exe")) -and (Test-Path -LiteralPath (Join-Path $extract "light.exe"))) "The verified WiX archive has an unexpected layout."
        New-Item -ItemType Directory -Path $cache -Force | Out-Null
        Copy-Item -Path (Join-Path $extract "*") -Destination $cache -Recurse -Force
    } finally {
        if (Test-Path -LiteralPath $extract) { Remove-Item -LiteralPath $extract -Recurse -Force }
    }
    return $cache
}

function Get-CoDlSource {
    $cache = Join-Path $env:LOCALAPPDATA "msi-prereq-bootstrap\co-dl\$CoDlCommit"
    $baseUrl = "https://raw.githubusercontent.com/$CoDlRepository/$CoDlCommit/"
    foreach ($entry in $CoDlHashes.GetEnumerator()) {
        $target = Join-Path $cache ($entry.Key -replace "/", "\")
        $valid = $false
        if (Test-Path -LiteralPath $target) {
            $valid = (Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash -eq $entry.Value
        }
        if (-not $valid) {
            New-Item -ItemType Directory -Path (Split-Path -Parent $target) -Force | Out-Null
            Invoke-WebRequest -Uri ($baseUrl + $entry.Key) -OutFile $target -UseBasicParsing -TimeoutSec 60
        }
        $actual = (Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash
        Assert-True ($actual -eq $entry.Value) "Pinned co-dl file hash mismatch: $($entry.Key)"
    }
    return $cache
}

function Invoke-Wix([string]$FilePath, [string[]]$Arguments, [string]$LogPath) {
    $output = & $FilePath @Arguments 2>&1
    $code = $LASTEXITCODE
    $output | Out-File -LiteralPath $LogPath -Encoding UTF8
    $output | ForEach-Object { Write-Host $_ }
    if ($code -ne 0) { throw "WiX tool failed with exit code ${code}: $FilePath. See $LogPath" }
}

$project = Resolve-Path -LiteralPath $ProjectDir
$projectPath = $project.Path
if ([string]::IsNullOrWhiteSpace($ManifestPath)) { $ManifestPath = Join-Path $projectPath "prerequisites.json" }
else { $ManifestPath = Resolve-ProjectFile $projectPath $ManifestPath }
$manifestFile = Resolve-Path -LiteralPath $ManifestPath
if ([string]::IsNullOrWhiteSpace($OutputDir)) { $OutputDir = Join-Path $projectPath "dist\msi-prereq-bootstrap" }
else { $OutputDir = Resolve-ProjectFile $projectPath $OutputDir }
if ([string]::IsNullOrWhiteSpace($Architecture)) { $Architecture = Get-NativeArchitecture }

$manifest = Get-Content -LiteralPath $manifestFile.Path -Raw -Encoding UTF8 | ConvertFrom-Json
Assert-True ((Get-Value $manifest "schemaVersion") -eq 1) "schemaVersion must be 1."
$productInput = Get-Value $manifest "product"
Assert-True ($null -ne $productInput) "product is required."
$productName = Require-String (Get-Value $productInput "name") "product.name"
$manufacturer = Require-String (Get-Value $productInput "manufacturer") "product.manufacturer"
$versionText = Require-String (Get-Value $productInput "version") "product.version"
$productVersion = [Version]::Parse($versionText)
Assert-True ($productVersion.Build -ge 0 -and $productVersion.Revision -eq -1) "product.version must have exactly Major.Minor.Patch."
Assert-True ($productVersion.Major -le 255 -and $productVersion.Minor -le 255 -and $productVersion.Build -le 65535) "product.version exceeds Windows Installer limits."
$upgradeCode = [Guid]::Parse((Require-String (Get-Value $productInput "upgradeCode") "product.upgradeCode")).ToString().ToUpperInvariant()
$productIdValue = Get-Value $productInput "id"
if ($null -eq $productIdValue) { $productId = Get-StableProductId $productName }
else { $productId = Require-String $productIdValue "product.id" }
Assert-True ($productId -match "^[a-z0-9][a-z0-9-]{0,63}$") "product.id must be a lowercase kebab-case identifier."
$perMachine = $false
if ($null -ne (Get-Value $productInput "perMachine")) { $perMachine = [bool](Get-Value $productInput "perMachine") }

$payloadInput = Get-Value $manifest "payload"
Assert-True ($null -ne $payloadInput) "payload is required; build the project distribution before creating its bootstrap."
$payloadKind = Require-String (Get-Value $payloadInput "kind") "payload.kind"
Assert-True ($payloadKind -in @("msi", "exe")) "payload.kind must be msi or exe."
$payloadPath = Resolve-ProjectFile $projectPath (Require-String (Get-Value $payloadInput "path") "payload.path")
Assert-True (Test-Path -LiteralPath $payloadPath -PathType Leaf) "payload.path does not exist: $payloadPath"
Assert-True ([IO.Path]::GetExtension($payloadPath) -ieq "." + $payloadKind) "payload.kind does not match the payload file extension."
$payloadSilentArgs = [string](Get-Value $payloadInput "silentArgs")
if ($payloadKind -eq "exe") { $payloadSilentArgs = Require-String $payloadSilentArgs "payload.silentArgs" }
$payloadRequireAdmin = $perMachine
if ($null -ne (Get-Value $payloadInput "requireAdmin")) { $payloadRequireAdmin = [bool](Get-Value $payloadInput "requireAdmin") }
$payloadFileName = [IO.Path]::GetFileName($payloadPath)
Assert-SafeFileName $payloadFileName "payload.path"

$prerequisitesValue = Get-Value $manifest "prerequisites"
Assert-True ($null -ne $prerequisitesValue) "prerequisites must contain at least one declared item."
$prerequisites = @($prerequisitesValue)
Assert-True ($prerequisites.Count -gt 0) "prerequisites must contain at least one declared item."
$ids = @{}
$selectionPreview = @()
foreach ($prerequisite in $prerequisites) {
    $id = Require-String (Get-Value $prerequisite "id") "prerequisites[].id"
    Assert-True ($id -match "^[a-z0-9][a-z0-9-]{0,63}$") "Prerequisite $id has an invalid id."
    Assert-True (-not $ids.ContainsKey($id)) "Duplicate prerequisite id: $id"
    $ids[$id] = $true
    [void](Require-String (Get-Value $prerequisite "version") "Prerequisite $id version")

    $detect = Get-Value $prerequisite "detect"
    Assert-True ($null -ne $detect) "Prerequisite $id requires detect."
    $detectType = Require-String (Get-Value $detect "type") "Prerequisite $id detect.type"
    Assert-True ($detectType -in @("command", "registry", "file")) "Prerequisite $id has unsupported detect.type $detectType."
    if ($detectType -eq "command") { [void](Require-String (Get-Value $detect "command") "Prerequisite $id detect.command") }
    if ($detectType -eq "registry") {
        $registryPath = Require-String (Get-Value $detect "path") "Prerequisite $id detect.path"
        Assert-True ($registryPath -match "^(HKLM|HKCU):\\") "Prerequisite $id registry path must start with HKLM:\ or HKCU:\."
    }
    if ($detectType -eq "file") { [void](Require-String (Get-Value $detect "path") "Prerequisite $id detect.path") }

    $manager = Get-Value $prerequisite "packageManager"
    if ($null -ne $manager) {
        $managerType = Require-String (Get-Value $manager "type") "Prerequisite $id packageManager.type"
        Assert-True ($managerType -in @("winget", "choco")) "Prerequisite $id packageManager.type must be winget or choco."
        [void](Require-String (Get-Value $manager "id") "Prerequisite $id packageManager.id")
        [void](Require-String (Get-Value $manager "version") "Prerequisite $id packageManager.version must be an exact resolved version")
        $scope = Get-Value $manager "scope"
        if ($null -ne $scope) { Assert-True ($scope -in @("user", "machine")) "Prerequisite $id packageManager.scope must be user or machine." }
    }

    $fallback = Get-Value $prerequisite "fallback"
    Assert-True (($null -ne $manager) -or ($null -ne $fallback)) "Prerequisite $id needs packageManager, fallback, or both."
    if ($null -eq $fallback) {
        $selectionPreview += [pscustomobject]@{ id = $id; source = "packageManager"; architecture = $Architecture }
        continue
    }
    $fallbackKind = Require-String (Get-Value $fallback "kind") "Prerequisite $id fallback.kind"
    Assert-True ($fallbackKind -in @("direct", "github")) "Prerequisite $id fallback.kind must be direct or github."
    $officialPage = Require-String (Get-Value $fallback "officialPage") "Prerequisite $id fallback.officialPage"
    Assert-HttpsUrl $officialPage "Prerequisite $id fallback.officialPage"
    $installer = Require-String (Get-Value $fallback "installer") "Prerequisite $id fallback.installer"
    Assert-True ($installer -in @("msi", "exe")) "Prerequisite $id fallback.installer must be msi or exe."
    $manualOnly = $false
    if ($null -ne (Get-Value $fallback "manualOnly")) { $manualOnly = [bool](Get-Value $fallback "manualOnly") }
    $fallbackSilentArgs = [string](Get-Value $fallback "silentArgs")
    if (-not $manualOnly -and $installer -eq "exe") { $fallbackSilentArgs = Require-String $fallbackSilentArgs "Prerequisite $id fallback.silentArgs" }

    if ($fallbackKind -eq "direct") {
        $allowedHostsValue = Get-Value $fallback "officialHosts"
        Assert-True ($null -ne $allowedHostsValue) "Prerequisite $id direct fallback requires officialHosts."
        $allowedHosts = @($allowedHostsValue)
        Assert-True ($allowedHosts.Count -gt 0) "Prerequisite $id direct fallback requires officialHosts."
        $assets = Get-Value $fallback "assets"
        Assert-True ($null -ne $assets -and @($assets.PSObject.Properties).Count -gt 0) "Prerequisite $id direct fallback requires assets."
        foreach ($assetProperty in $assets.PSObject.Properties) {
            Assert-True ($assetProperty.Name -in @("x64", "arm64", "x86")) "Prerequisite $id has invalid asset architecture $($assetProperty.Name)."
            $asset = $assetProperty.Value
            $url = Require-String (Get-Value $asset "url") "Prerequisite $id asset URL"
            Assert-HttpsUrl $url "Prerequisite $id asset URL"
            $uri = [Uri]$url
            Assert-True (Test-AllowedHost $uri.Host $allowedHosts) "Prerequisite $id asset host $($uri.Host) is not declared in officialHosts."
            $fileName = Get-Value $asset "fileName"
            if ($null -eq $fileName) { $fileName = Get-UrlFileName $url }
            Assert-SafeFileName ([string]$fileName) "Prerequisite $id asset fileName"
            $hash = Get-Value $asset "sha256"
            if ($null -ne $hash) { Assert-Sha256 ([string]$hash) "Prerequisite $id asset sha256" }
            $signer = Get-Value $asset "signer"
            Assert-True ($manualOnly -or $null -ne $hash -or -not [string]::IsNullOrWhiteSpace([string]$signer)) "Prerequisite $id auto-install fallback requires sha256 or signer."
        }
        $selected = Select-DirectAsset $fallback $Architecture
        Assert-True ($null -ne $selected) "Prerequisite $id has no compatible direct asset for $Architecture."
        $selectionPreview += [pscustomobject]@{ id = $id; source = "direct"; architecture = $selected.Architecture; emulated = $selected.Emulated; url = (Get-Value $selected.Asset "url") }
    } else {
        $repo = Require-String (Get-Value $fallback "repo") "Prerequisite $id fallback.repo"
        Assert-True ($repo -match "^[^/\s]+/[^/\s]+$") "Prerequisite $id fallback.repo must be owner/repository."
        [void](Require-String (Get-Value $fallback "tag") "Prerequisite $id fallback.tag")
        $signer = Get-Value $fallback "signer"
        $hashes = Get-Value $fallback "hashes"
        $hashCount = 0
        if ($null -ne $hashes) {
            foreach ($hashProperty in $hashes.PSObject.Properties) {
                Assert-True ($hashProperty.Name -in @("x64", "arm64", "x86")) "Prerequisite $id has invalid hash architecture $($hashProperty.Name)."
                Assert-Sha256 ([string]$hashProperty.Value) "Prerequisite $id hash"
                $hashCount++
            }
        }
        Assert-True ($manualOnly -or $hashCount -gt 0 -or -not [string]::IsNullOrWhiteSpace([string]$signer)) "Prerequisite $id GitHub fallback requires hashes or signer for automatic installation."
        $selectionPreview += [pscustomobject]@{ id = $id; source = "github"; architecture = $Architecture; repository = $repo; tag = (Get-Value $fallback "tag") }
    }
}

$payloadItem = Get-Item -LiteralPath $payloadPath
$plan = [ordered]@{
    schemaVersion = 1
    generatedBy = "msi-prereq-bootstrap"
    generatedAt = [DateTime]::UtcNow.ToString("o")
    coDl = [ordered]@{ repository = $CoDlRepository; commit = $CoDlCommit; sha256 = $CoDlHashes }
    product = [ordered]@{ id = $productId; name = $productName; manufacturer = $manufacturer; version = $versionText; upgradeCode = $upgradeCode; perMachine = $perMachine }
    payload = [ordered]@{ kind = $payloadKind; fileName = $payloadFileName; silentArgs = $payloadSilentArgs; requireAdmin = $payloadRequireAdmin; size = $payloadItem.Length; sha256 = (Get-FileHash -LiteralPath $payloadPath -Algorithm SHA256).Hash }
    prerequisites = $prerequisites
    selectionPreview = $selectionPreview
}
$planJson = $plan | ConvertTo-Json -Depth 20
New-Item -ItemType Directory -Path $OutputDir -Force | Out-Null
$planPath = Join-Path $OutputDir "prerequisites.plan.json"
$planJson | Out-File -LiteralPath $planPath -Encoding UTF8

if ($PlanOnly) {
    $reportPath = Join-Path $OutputDir "build-report.json"
    [ordered]@{ status = "plan_only"; plan = $planPath; architecturePreview = $Architecture; generatedAt = $plan.generatedAt } | ConvertTo-Json -Depth 5 | Out-File -LiteralPath $reportPath -Encoding UTF8
    [ordered]@{ type = "done"; status = "plan_only"; plan = $planPath; report = $reportPath } | ConvertTo-Json -Compress
    exit 0
}

$stage = Join-Path $env:TEMP ("msi-prereq-bootstrap-" + [Guid]::NewGuid().ToString("N"))
$reportPath = Join-Path $OutputDir "build-report.json"
try {
    New-Item -ItemType Directory -Path $stage,(Join-Path $stage "payload"),(Join-Path $stage "co-dl") -Force | Out-Null
    Copy-Item -LiteralPath $payloadPath -Destination (Join-Path $stage "payload\$payloadFileName")
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot "..\assets\Start-PrereqBootstrap.ps1") -Destination (Join-Path $stage "Start-PrereqBootstrap.ps1")
    $planJson | Out-File -LiteralPath (Join-Path $stage "prerequisites.plan.json") -Encoding UTF8

    $coDlSource = Get-CoDlSource
    Copy-Item -Path (Join-Path $coDlSource "*") -Destination (Join-Path $stage "co-dl") -Recurse -Force

    $launcher = @"
@echo off
setlocal
set "BOOTSTRAP_ROOT=%~dp0"
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%BOOTSTRAP_ROOT%Start-PrereqBootstrap.ps1" -Silent
exit /b %ERRORLEVEL%
"@
    [IO.File]::WriteAllText((Join-Path $stage "Launch.cmd"), $launcher, [Text.Encoding]::ASCII)

    $licenseLines = @("MSI prerequisite bootstrap for $productName", "", "Continuing authorizes the coordinator to install the listed official prerequisites and then the project payload.", "The outer MSI transaction completes before these installers run. Shared prerequisites are not removed when this bootstrap is uninstalled.", "", "Payload: $payloadFileName", "Prerequisites:")
    foreach ($prerequisite in $prerequisites) {
        $fallback = Get-Value $prerequisite "fallback"
        $page = ""
        if ($null -ne $fallback) { $page = [string](Get-Value $fallback "officialPage") }
        $licenseLines += "- $(Get-Value $prerequisite 'id') $(Get-Value $prerequisite 'version') $page"
    }
    $licenseLines += @("", "Logs and resumable status are stored by the coordinator. No third-party download sites or insecure TLS mode are permitted.")
    $rtf = "{\rtf1\ansi\deff0{\fonttbl{\f0 Segoe UI;}}\fs20 " + (ConvertTo-RtfText ($licenseLines -join "`n")) + "}"
    [IO.File]::WriteAllText((Join-Path $stage "Prereqs.rtf"), $rtf, [Text.Encoding]::ASCII)

    $wxsTemplate = Get-Content -LiteralPath (Join-Path $PSScriptRoot "..\assets\Product.wxs") -Raw -Encoding UTF8
    $installScope = "perUser"
    $installPrivileges = "limited"
    $rootDirectory = "LocalAppDataFolder"
    $registryRoot = "HKCU"
    if ($perMachine) { $installScope = "perMachine"; $installPrivileges = "elevated"; $rootDirectory = "ProgramFilesFolder"; $registryRoot = "HKLM" }
    $folderBase = ("$productName-$productId" -replace '[\\/:*?"<>|]', "_")
    if ($folderBase.Length -gt 80) { $folderBase = $folderBase.Substring(0, 80) }
    $folderName = "$folderBase-$upgradeCode"
    $tokens = @{
        "PRODUCT_NAME" = $productName; "PRODUCT_VERSION" = $versionText; "MANUFACTURER" = $manufacturer
        "PACKAGE_DESCRIPTION" = "$productName prerequisite bootstrap"; "UPGRADE_CODE" = $upgradeCode
        "INSTALL_SCOPE" = $installScope; "INSTALL_PRIVILEGES" = $installPrivileges; "ROOT_DIRECTORY_ID" = $rootDirectory
        "INSTALL_FOLDER_NAME" = $folderName; "STAGING_DIR" = $stage; "PAYLOAD_FILE_NAME" = $payloadFileName
        "REGISTRY_ROOT" = $registryRoot; "REGISTRY_KEY" = "Software\$manufacturer\$productName\Bootstrap\$productId\$upgradeCode"
    }
    $componentTokens = [ordered]@{
        GUID_COORDINATOR = "Coordinator"; GUID_LAUNCHER = "Launcher"; GUID_PLAN = "Plan"; GUID_PAYLOAD = "Payload"
        GUID_CODL_LICENSE = "CoDlLicense"; GUID_CODL_CORE = "CoDlCore"; GUID_CODL_RESOLVE = "CoDlResolve"
        GUID_CODL_CHECK = "CoDlCheck"; GUID_CODL_SETUP = "CoDlSetup"
    }
    foreach ($componentToken in $componentTokens.GetEnumerator()) {
        $tokens[$componentToken.Key] = Get-StableComponentGuid $upgradeCode $componentToken.Value
    }
    foreach ($token in $tokens.GetEnumerator()) {
        $escaped = [Security.SecurityElement]::Escape([string]$token.Value)
        $wxsTemplate = $wxsTemplate.Replace("{{" + $token.Key + "}}", $escaped)
    }
    Assert-True ($wxsTemplate -notmatch "\{\{[A-Z_]+\}\}") "An unexpanded token remains in Product.wxs."
    $wxsPath = Join-Path $stage "Product.wxs"
    $wxsTemplate | Out-File -LiteralPath $wxsPath -Encoding UTF8

    $wix = Get-WixToolset $WixDirectory
    $wixObj = Join-Path $stage "Product.wixobj"
    $msiPath = Join-Path $OutputDir "$productId-$versionText-prereq.msi"
    if (Test-Path -LiteralPath $msiPath) { Remove-Item -LiteralPath $msiPath -Force }
    Invoke-Wix (Join-Path $wix "candle.exe") @("-nologo", "-arch", "x86", "-ext", "WixUtilExtension", "-ext", "WixUIExtension", "-out", $wixObj, $wxsPath) (Join-Path $OutputDir "candle.log")
    Invoke-Wix (Join-Path $wix "light.exe") @("-nologo", "-ext", "WixUtilExtension", "-ext", "WixUIExtension", "-out", $msiPath, $wixObj) (Join-Path $OutputDir "light.log")
    Assert-True ((Test-Path -LiteralPath $msiPath) -and (Get-Item -LiteralPath $msiPath).Length -gt 0) "WiX completed without producing an MSI."

    $report = [ordered]@{
        status = "built"; generatedAt = [DateTime]::UtcNow.ToString("o"); msi = $msiPath; msiSha256 = (Get-FileHash -LiteralPath $msiPath -Algorithm SHA256).Hash
        plan = $planPath; planSha256 = (Get-FileHash -LiteralPath $planPath -Algorithm SHA256).Hash
        wix = [ordered]@{ version = $WixVersion; url = $WixUrl; sha256 = $WixSha256; directory = $wix }
        coDl = [ordered]@{ repository = $CoDlRepository; commit = $CoDlCommit }; buildHostArchitecture = $Architecture
        installationTest = "not_run"; runtimePrerequisiteTest = "not_run"
    }
    $report | ConvertTo-Json -Depth 10 | Out-File -LiteralPath $reportPath -Encoding UTF8
    [ordered]@{ type = "done"; status = "built"; msi = $msiPath; plan = $planPath; report = $reportPath; sha256 = $report.msiSha256 } | ConvertTo-Json -Compress
} catch {
    [ordered]@{ status = "failed"; error = $_.Exception.Message; generatedAt = [DateTime]::UtcNow.ToString("o"); plan = $planPath } | ConvertTo-Json -Depth 5 | Out-File -LiteralPath $reportPath -Encoding UTF8
    throw
} finally {
    if (Test-Path -LiteralPath $stage) { Remove-Item -LiteralPath $stage -Recurse -Force }
}
