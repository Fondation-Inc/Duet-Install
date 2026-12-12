# Duet installer for Windows (PowerShell).
#
# One-line install (run in Windows PowerShell, not as Administrator):
#   irm https://duet.lat/install.ps1 | iex
#
# What it does:
#   1. Detects your CPU (x64/arm64).
#   2. Downloads the matching prebuilt Duet binary from the public
#      release in Fondation-Inc/Duet-Install - no source checkout, no build,
#      no git, no account needed.
#   3. Verifies the download's SHA-256 checksum against versions.json from
#      the same release, and refuses to install on any mismatch.
#   4. Installs it as duet.exe (plus the compatibility aliases fable.exe
#      and tera.exe) into $env:LOCALAPPDATA\FableCode\bin, adds that
#      folder to your user PATH, then verifies with `duet --version`.
#
# To install a different release, set $env:DUET_VERSION (e.g. duet-v0.0.1).
# $env:FABLE_VERSION still works as a fallback.
# To update later, re-run this same command. To uninstall, delete
# duet.exe, fable.exe and tera.exe from the bin folder; your data in
# %USERPROFILE%\.duet is kept unless you delete it yourself.
# Requires Windows 10 version 1809 or later.
# If Windows gives trouble, WSL2 + the Unix installer is the fallback.
$ErrorActionPreference = "Stop"
$stagedFile = $null
$tmpFile = $null

function Say($msg) { Write-Host "[duet] $msg" }
function Die($msg) { throw "[duet] ERROR: $msg" }

# Windows PowerShell 5.1 does not expose the HTTPS-to-HTTP redirect guard
# that PowerShell 7.4 added to Invoke-WebRequest. Follow redirects explicitly
# so every request is checked before it is sent.
function Invoke-VerifiedHttpsRequest {
  param(
    [Parameter(Mandatory = $true)][string]$Uri,
    [string]$OutFile
  )

  $currentUri = [Uri]$Uri
  for ($redirectCount = 0; $redirectCount -le 5; $redirectCount++) {
    if ($currentUri.Scheme -ne 'https' -or $currentUri.UserInfo) {
      throw "Refusing a non-HTTPS or credential-bearing download URL."
    }

    $request = [System.Net.HttpWebRequest]::Create($currentUri)
    $request.AllowAutoRedirect = $false
    $request.Timeout = 300000
    $request.ReadWriteTimeout = 300000
    $request.UserAgent = 'Duet-Installer/1.0'
    $response = $null
    try {
      $response = $request.GetResponse()
    } catch [System.Net.WebException] {
      $response = $_.Exception.Response
      if (-not $response) { throw }
    }

    $status = [int]$response.StatusCode
    if ($status -in @(301, 302, 303, 307, 308)) {
      $location = $response.Headers['Location']
      $response.Close()
      if (-not $location) { throw "The HTTPS server returned a redirect without a Location header." }
      if ($redirectCount -eq 5) { throw "The HTTPS request exceeded five redirects." }
      $currentUri = [Uri]::new($currentUri, $location)
      continue
    }

    if ($status -lt 200 -or $status -ge 300) {
      $response.Close()
      throw "The HTTPS server returned HTTP $status."
    }

    $responseStream = $response.GetResponseStream()
    try {
      if ($OutFile) {
        $fileStream = [System.IO.File]::Create($OutFile)
        try { $responseStream.CopyTo($fileStream) } finally { $fileStream.Dispose() }
        return [PSCustomObject]@{ Uri = $currentUri }
      }

      $reader = [System.IO.StreamReader]::new($responseStream)
      try { $content = $reader.ReadToEnd() } finally { $reader.Dispose() }
      return [PSCustomObject]@{ Uri = $currentUri; Content = $content }
    } finally {
      $responseStream.Dispose()
      $response.Dispose()
    }
  }
}

$version = if ($env:DUET_VERSION) { $env:DUET_VERSION } elseif ($env:FABLE_VERSION) { $env:FABLE_VERSION } else { $null }
$repo = "Fondation-Inc/Duet-Install"
if ($PSVersionTable.PSVersion.Major -le 5) {
  [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
}
if (-not $version) {
  try {
    $latest = Invoke-VerifiedHttpsRequest -Uri "https://github.com/$repo/releases/latest"
    $latestPathMatch = [regex]::Match($latest.Uri.AbsolutePath, '^/Fondation-Inc/Duet-Install/releases/tag/([^/]+)$')
    if ($latest.Uri.Host -ine 'github.com' -or -not $latestPathMatch.Success) { throw "No Duet release tag in redirect" }
    $version = $latestPathMatch.Groups[1].Value
  } catch { Die "Could not determine the latest Duet release. Check your network connection or set DUET_VERSION." }
}
if ($version -notmatch '^[A-Za-z0-9][A-Za-z0-9._+-]{0,127}$') {
  Die "DUET_VERSION must be a release tag containing only letters, numbers, dots, underscores, plus signs, and hyphens."
}
# The folder name FableCode is kept on purpose: existing installs already
# have it on their user PATH, and moving it would break their updates.
$binDir = if ($env:DUET_BIN_DIR) { $env:DUET_BIN_DIR } elseif ($env:FABLE_BIN_DIR) { $env:FABLE_BIN_DIR } else { Join-Path $env:LOCALAPPDATA "FableCode\bin" }

# --- platform ---------------------------------------------------------------
$arch = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE }
try { $arch = [System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString() } catch { }
if ($arch -eq "ARM64") { $platformKey = "windows-arm64" }
elseif ($arch -eq "AMD64" -or $arch -eq "X64") { $platformKey = "windows-x64" }
else { Die "Unsupported CPU architecture: $arch" }
Say "Installing Duet $version on Windows ($platformKey)."

# --- release metadata -------------------------------------------------------
# versions.json is the single source of truth for file names and checksums.
$versionsUrl = "https://raw.githubusercontent.com/$repo/$version/versions.json"
Say "Fetching release metadata ($versionsUrl)..."
try {
  $versionsResponse = Invoke-VerifiedHttpsRequest -Uri $versionsUrl
  $versions = $versionsResponse.Content | ConvertFrom-Json
} catch {
  Die "Could not download versions.json for $version. Check your network connection."
}
$asset = $versions.assets.$platformKey
if (-not $asset) { Die "No binary listed for platform '$platformKey' in $version. See https://github.com/$repo/releases for supported platforms." }
$file = $asset.file
$expectedSha = $asset.sha256
if (-not $file -or -not $expectedSha) { Die "Could not read the file name or checksum for '$platformKey' from versions.json." }
if ($file -notmatch '^[A-Za-z0-9][A-Za-z0-9._+-]{0,254}$') { Die "The release contains an invalid file name for '$platformKey'." }
if ($expectedSha -notmatch '^[A-Fa-f0-9]{64}$') { Die "The release contains an invalid SHA-256 checksum for '$platformKey'." }

# --- download + verify ------------------------------------------------------
$tmpDir = Join-Path $env:TEMP ("duet-install-" + [Guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Force -Path $tmpDir | Out-Null
try {
  $downloadUrl = "https://github.com/$repo/releases/download/$version/$file"
  $tmpFile = Join-Path $tmpDir $file
  Say "Downloading $file..."
  Invoke-VerifiedHttpsRequest -Uri $downloadUrl -OutFile $tmpFile | Out-Null
  Say "Verifying SHA-256 checksum..."
  $actualSha = (Get-FileHash -Algorithm SHA256 -Path $tmpFile).Hash.ToLower()
  if ($actualSha -ne $expectedSha.ToLower()) {
    Die "Checksum mismatch for $file (expected $expectedSha, got $actualSha). The download may be corrupted - delete it and re-run. Nothing was installed."
  }

  # --- install --------------------------------------------------------------
  New-Item -ItemType Directory -Force -Path $binDir | Out-Null
  $binDir = (Get-Item -LiteralPath $binDir -Force).FullName
  $stagedFile = Join-Path $binDir (".duet-" + [Guid]::NewGuid().ToString("N") + ".exe")
  Copy-Item -LiteralPath $tmpFile -Destination $stagedFile
  $installedVersion = & $stagedFile --version
  if ($LASTEXITCODE -ne 0) { Die "'duet --version' failed before install. The previous binary was kept." }
  & $stagedFile --help | Out-Null
  if ($LASTEXITCODE -ne 0) { Die "'duet --help' failed before install. The previous binary was kept." }
  $installedFile = Join-Path $binDir "duet.exe"
  if (Test-Path -LiteralPath $installedFile) {
    [System.IO.File]::Replace($stagedFile, $installedFile, [NullString]::Value)
  } else {
    [System.IO.File]::Move($stagedFile, $installedFile)
  }
  # Compatibility aliases: the CLI was previously called Fable Code
  # (command `fable`), and before that Tera (command `tera`). Both keep
  # working as copies of `duet` so existing scripts and muscle memory
  # do not break.
  Copy-Item -Path $tmpFile -Destination (Join-Path $binDir "fable.exe") -Force
  Copy-Item -Path $tmpFile -Destination (Join-Path $binDir "tera.exe") -Force
} finally {
  if ($stagedFile -and (Test-Path -LiteralPath $stagedFile)) { Remove-Item -LiteralPath $stagedFile -Force -ErrorAction SilentlyContinue }
  Remove-Item -Recurse -Force -Path $tmpDir -ErrorAction SilentlyContinue
}

# --- user PATH ---------------------------------------------------------------
$userPath = [System.Environment]::GetEnvironmentVariable("Path", "User")
$normalizedBinDir = $binDir.TrimEnd('\', '/')
$userPathEntries = @($userPath -split ';' | ForEach-Object { $_.Trim().TrimEnd('\', '/') } | Where-Object { $_ })
if ($userPathEntries -notcontains $normalizedBinDir) {
  $updatedUserPath = if ([string]::IsNullOrWhiteSpace($userPath)) { $binDir } else { "$userPath;$binDir" }
  try {
    [System.Environment]::SetEnvironmentVariable("Path", $updatedUserPath, "User")
    Say "Added $binDir to your user PATH. Open a NEW terminal window to use it."
  } catch {
    Say "Warning: Duet is installed, but Windows could not update your user PATH. Add $binDir to PATH manually."
  }
} else {
  Say "$binDir is already on your user PATH."
}
$processPathEntries = @($env:Path -split ';' | ForEach-Object { $_.Trim().TrimEnd('\', '/') } | Where-Object { $_ })
if ($processPathEntries -notcontains $normalizedBinDir) {
  $env:Path = if ([string]::IsNullOrEmpty($env:Path)) { $binDir } else { "$binDir;$env:Path" }
}

# --- verify -----------------------------------------------------------------
Say "Verifying the install..."
$installedVersion = & (Join-Path $binDir "duet.exe") --version
if ($LASTEXITCODE -ne 0) { Die "'duet --version' failed after install." }
Say "duet --version: $installedVersion"
& (Join-Path $binDir "duet.exe") --help | Out-Null
if ($LASTEXITCODE -ne 0) { Die "'duet --help' failed after install." }
Say "Installed Duet $installedVersion ($version, $platformKey)."
Say "Installed at $installedFile"
Say "Next steps:"
Say "  duet login      Sign in with your Fable account"
Say "  duet --help     See all commands"
Say "  Docs: https://www.fondation.ink/fable/docs/fable-code/install/"
Say "Update later by re-running this same installer."
