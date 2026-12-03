# Installs the floot CLI for windows. This is loaded via
# `irm https://floot.dev/install.ps1 | iex`, so it must not declare a
# param block and must not rely on $MyInvocation or $PSScriptRoot;
# all configuration comes from environment variables instead.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
# Windows PowerShell 5.1 redraws its progress bar for every chunk a download
# receives, which slows Invoke-WebRequest down by an order of magnitude.
$ProgressPreference = 'SilentlyContinue'

$repo = 'flootdotdev/floot'
$apiUrl = "https://api.github.com/repos/$repo/releases/latest"
$downloadBase = "https://github.com/$repo/releases/download"

# only x64 builds are published for windows today, so anything else
# (arm64, for example) is unsupported rather than silently mismatched.
#
# PowerShell 7 knows the OS architecture from .NET. Windows PowerShell 5.1,
# the one every Windows ships with, runs on .NET Framework, whose
# RuntimeInformation has no OSArchitecture, and strict mode makes reading it
# an error (run-on-device 29). There the processor variables answer instead:
# PROCESSOR_ARCHITEW6432 names the OS when a 32-bit PowerShell runs on 64-bit
# Windows, PROCESSOR_ARCHITECTURE otherwise.
$osArch = $null
try {
    $osArch = [string][System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture
} catch {
    $osArch = $null
}
if ([string]::IsNullOrEmpty($osArch)) {
    $osArch = $env:PROCESSOR_ARCHITEW6432
    if ([string]::IsNullOrEmpty($osArch)) { $osArch = $env:PROCESSOR_ARCHITECTURE }
}
if ($osArch -notin @('X64', 'AMD64')) {
    throw "unsupported architecture for windows: $osArch (only x64 is published)"
}

# archives ship as .zip on windows because Expand-Archive can unpack zip
# natively here, with no built-in tar.gz support to lean on instead
$asset = 'floot-windows-x64.zip'

$headers = @{}
$token = $env:GITHUB_TOKEN
if ([string]::IsNullOrEmpty($token)) { $token = $env:GH_TOKEN }
if (-not [string]::IsNullOrEmpty($token)) {
    $headers['Authorization'] = "Bearer $token"
}

# FLOOT_VERSION pins the release (1.1.4 or cli-v1.1.4), so a caller that
# reviewed one version, such as the Claude Code plugin, installs that one.
# Otherwise the API names the latest: it is used instead of following the
# /releases/latest redirect because it is what skips pre-releases
if (-not [string]::IsNullOrEmpty($env:FLOOT_VERSION)) {
    $tag = 'cli-v' + ($env:FLOOT_VERSION -replace '^cli-v', '')
} else {
    Write-Host 'resolving latest release...'
    $release = Invoke-RestMethod -Uri $apiUrl -Headers $headers -UseBasicParsing
    $tag = $release.tag_name
    if ([string]::IsNullOrEmpty($tag)) {
        throw 'could not determine the latest release tag'
    }
}
$version = $tag -replace '^cli-v', ''

Write-Host "installing floot $version for windows-x64"

$workDir = Join-Path ([System.IO.Path]::GetTempPath()) ('floot-install-' + [System.Guid]::NewGuid())
New-Item -ItemType Directory -Path $workDir | Out-Null

try {
    $archivePath = Join-Path $workDir $asset
    $checksumsPath = Join-Path $workDir 'checksums.txt'

    # No authorization header on these two: a release download redirects to an
    # object store that signs the redirect itself and answers 400 when a second
    # credential rides along, and Invoke-WebRequest forwards headers across the
    # redirect. The token only ever helps the API call above.
    Invoke-WebRequest -Uri "$downloadBase/$tag/$asset" -OutFile $archivePath -UseBasicParsing

    # FLOOT_SHA256 is the archive's checksum, written by a caller that pinned
    # FLOOT_VERSION, so the archive must be exactly the one it reviewed.
    # Otherwise the release's own checksums.txt names it.
    if (-not [string]::IsNullOrEmpty($env:FLOOT_SHA256)) {
        $expected = $env:FLOOT_SHA256
    } else {
        Invoke-WebRequest -Uri "$downloadBase/$tag/checksums.txt" -OutFile $checksumsPath -UseBasicParsing

        # Anchored on the whole file name: the release also carries the package
        # manager builds, whose names end in the same architecture and extension.
        $expectedLine = Select-String -Path $checksumsPath -Pattern ('\s\*?' + [regex]::Escape($asset) + '$') | Select-Object -First 1
        if (-not $expectedLine) {
            throw "no checksum entry found for $asset in checksums.txt"
        }
        $expected = ($expectedLine.Line -split '\s+')[0]
    }
    $actual = (Get-FileHash -Path $archivePath -Algorithm SHA256).Hash

    if ($actual.ToLower() -ne $expected.ToLower()) {
        throw "checksum mismatch for ${asset}: expected $expected, got $actual"
    }

    $extractDir = Join-Path $workDir 'extracted'
    Expand-Archive -Path $archivePath -DestinationPath $extractDir -Force

    $binary = Get-ChildItem -Path $extractDir -Recurse -Filter 'floot.exe' | Select-Object -First 1
    if (-not $binary) {
        throw "could not find floot.exe inside $asset"
    }

    # the install directory has to stay user writable because "floot update"
    # replaces this binary in place later and must never need an elevated prompt.
    #
    # In the user profile, not AppData: an app installed as an MSIX package,
    # such as Claude desktop, has Windows redirect the AppData writes of every
    # process it starts into a store only that app sees, so a floot its agent
    # installed there was missing from the user's own terminals
    # (run-on-device 50). floot keeps its config and cache beside this folder.
    $installDir = $env:FLOOT_INSTALL_DIR
    if ([string]::IsNullOrEmpty($installDir)) {
        $installDir = Join-Path $env:USERPROFILE '.floot\bin'
    }
    New-Item -ItemType Directory -Path $installDir -Force | Out-Null

    $targetPath = Join-Path $installDir 'floot.exe'
    Copy-Item -Path $binary.FullName -Destination $targetPath -Force

    # Up to 1.0 the script installed to AppData. That copy and its PATH entry
    # go, so the old floot cannot answer first; a floot still running from
    # there keeps its file until it exits, and the PATH no longer finds it.
    $legacyDir = Join-Path $env:LOCALAPPDATA 'floot\bin'
    if ($legacyDir -ne $installDir) {
        $legacyPath = [Environment]::GetEnvironmentVariable('Path', 'User')
        if (-not [string]::IsNullOrEmpty($legacyPath)) {
            $kept = @($legacyPath -split ';' | Where-Object { $_ -and ($_ -ne $legacyDir) })
            if ($kept.Count -ne @($legacyPath -split ';' | Where-Object { $_ }).Count) {
                [Environment]::SetEnvironmentVariable('Path', ($kept -join ';'), 'User')
                $env:Path = (@($env:Path -split ';' | Where-Object { $_ -and ($_ -ne $legacyDir) })) -join ';'
                Write-Host "removed $legacyDir, where an older floot was installed, from your user PATH"
            }
        }
        foreach ($name in @('floot.exe', 'floot.exe.old', 'floot.exe.new')) {
            Remove-Item -LiteralPath (Join-Path $legacyDir $name) -Force -ErrorAction SilentlyContinue
        }
        if ((Test-Path -LiteralPath $legacyDir) -and -not (Get-ChildItem -LiteralPath $legacyDir -Force)) {
            Remove-Item -LiteralPath $legacyDir -Force -ErrorAction SilentlyContinue
        }
    }

    # The version is taken from the tag rather than from the binary: running it
    # here would also fire its post-run check against pub.dev, on a channel that
    # does not install from there.
    Write-Host "installed floot $version to $targetPath"

    # In front of the user PATH, as install.sh does, so a floot installed some
    # other way earlier in it does not win: Flutter's installs put the pub
    # cache's bin on the user PATH, where `dart pub global activate floot_cli`
    # leaves its own floot (run-on-device 39). The folder holds only
    # floot.exe, so it shadows nothing else.
    $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
    if ([string]::IsNullOrEmpty($userPath)) { $userPath = '' }
    $pathEntries = $userPath -split ';'
    if ($pathEntries -notcontains $installDir) {
        $newPath = if ($userPath) { "$installDir;$userPath" } else { $installDir }
        [Environment]::SetEnvironmentVariable('Path', $newPath, 'User')
        $env:Path = "$installDir;$env:Path"
        Write-Host "added $installDir to your user PATH, open a new terminal for it to take effect"
    }

    # The floot a new terminal runs: Windows builds its PATH from the machine
    # PATH, then the user PATH, so one on the machine PATH, or earlier in the
    # user PATH than a folder an older install appended, still comes first.
    # Two floots would mean two update channels, and the wrong one answering.
    $sessionPath = $env:Path
    try {
        $newTerminalPath = @(
            [Environment]::GetEnvironmentVariable('Path', 'Machine'),
            [Environment]::GetEnvironmentVariable('Path', 'User')
        ) | Where-Object { -not [string]::IsNullOrEmpty($_) }
        $env:Path = $newTerminalPath -join ';'
        $first = Get-Command floot -CommandType Application, ExternalScript -All -ErrorAction SilentlyContinue |
            Select-Object -First 1
    } finally {
        $env:Path = $sessionPath
    }
    $other = if ($first) { [string]$first.Source } else { '' }

    if ($other -and ($other -ne $targetPath)) {
        Write-Host "warning: a new terminal runs another floot first: $other"
        # pub's shims carry a line naming their package, wherever the pub
        # cache is; Scoop's sit in its shims folder.
        $isPubShim = ($other -match '\.(bat|cmd)$') -and
            (Select-String -LiteralPath $other -Pattern '^rem Package: floot_cli$' -Quiet -ErrorAction SilentlyContinue)
        if ($isPubShim) {
            Write-Host 'remove it with: dart pub global deactivate floot_cli'
        } elseif ($other -match '\\scoop\\shims\\') {
            Write-Host 'remove it with: scoop uninstall floot'
        } else {
            Write-Host "remove it with: Remove-Item `"$other`""
        }
        Write-Host 'then open a new terminal and run floot login'
    } else {
        Write-Host 'next: run floot login'
    }
} finally {
    Remove-Item -Path $workDir -Recurse -Force -ErrorAction SilentlyContinue
}
