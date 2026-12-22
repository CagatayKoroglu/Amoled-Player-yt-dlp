#Requires -Version 5.1
<#
.SYNOPSIS
    Generates a persistent Android release keystore outside any git repository
    and copies its single-line Base64 encoding to the clipboard for GitHub Actions.

.DESCRIPTION
    Safely generates a 2048-bit RSA Android release keystore using keytool.
    - Refuses to write inside any git repository.
    - Refuses to overwrite an existing keystore without typing OVERWRITE.
    - Prompts for the keystore password securely (never printed or logged).
    - Passes the password to keytool via a temporary scoped environment variable
      that is cleared immediately after keytool exits.
    - Copies the single-line Base64 keystore string to the Windows clipboard and
      prints the exact GitHub Actions secret names and settings URL.

.PARAMETER KeystorePath
    Destination path for the keystore file.
    Defaults to "$env:USERPROFILE\.ytm-signing\ytm-release.jks".

.PARAMETER Alias
    Key alias inside the keystore. Defaults to "ytm".

.PARAMETER ValidityDays
    Certificate validity in days. Defaults to 10000.

.PARAMETER DName
    Distinguished name (DN) for the certificate.

.PARAMETER StoreType
    Keystore format: PKCS12 (recommended default) or JKS.
#>
[CmdletBinding()]
param(
    [string]$KeystorePath = (Join-Path -Path $env:USERPROFILE -ChildPath '.ytm-signing\ytm-release.jks'),
    [string]$Alias = 'ytm',
    [ValidateRange(1, 36500)]
    [int]$ValidityDays = 10000,
    [string]$DName = 'CN=YTM Terminal, OU=Release, O=YTM Terminal, C=US',
    [ValidateSet('PKCS12', 'JKS')]
    [string]$StoreType = 'PKCS12'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Resolve-NormalizedPath {
    param([Parameter(Mandatory = $true)][string]$InputPath)

    if ([string]::IsNullOrWhiteSpace($InputPath)) {
        throw 'Keystore path must not be empty.'
    }

    $unresolved = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($InputPath)
    return [System.IO.Path]::GetFullPath($unresolved)
}

function Test-PathInsideGitRepo {
    param([Parameter(Mandatory = $true)][string]$TargetPath)

    $candidate = $TargetPath
    if (-not (Test-Path -LiteralPath $candidate -PathType Container)) {
        $parent = [System.IO.Path]::GetDirectoryName($candidate)
        if (-not [string]::IsNullOrEmpty($parent)) {
            $candidate = $parent
        }
    }

    $current = $candidate
    $nearestExisting = $null
    while (-not [string]::IsNullOrEmpty($current)) {
        if ($null -eq $nearestExisting -and (Test-Path -LiteralPath $current -PathType Container)) {
            $nearestExisting = $current
        }

        $gitMarker = Join-Path -Path $current -ChildPath '.git'
        if (Test-Path -LiteralPath $gitMarker) {
            return $current
        }

        $next = [System.IO.Path]::GetDirectoryName($current)
        if ($next -eq $current) {
            break
        }
        $current = $next
    }

    # Extra check via git CLI if available (covers GIT_DIR / worktree edge cases)
    if ($null -ne $nearestExisting) {
        $gitCmd = Get-Command -Name 'git' -CommandType Application -ErrorAction SilentlyContinue
        if ($null -ne $gitCmd) {
            $prevEap = $ErrorActionPreference
            try {
                $ErrorActionPreference = 'Continue'
                $insideWorkTree = & $gitCmd.Source -C $nearestExisting rev-parse --is-inside-work-tree 2>$null
                if ($LASTEXITCODE -eq 0 -and ($insideWorkTree -is [string]) -and $insideWorkTree.Trim().ToLowerInvariant() -eq 'true') {
                    $topLevel = & $gitCmd.Source -C $nearestExisting rev-parse --show-toplevel 2>$null
                    if ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($topLevel)) {
                        return $topLevel.Trim()
                    }
                    return $nearestExisting
                }
            }
            finally {
                $ErrorActionPreference = $prevEap
            }
        }
    }

    return $null
}

function Find-KeytoolPath {
    $fromPath = Get-Command -Name 'keytool' -CommandType Application -ErrorAction SilentlyContinue
    if ($null -ne $fromPath) {
        return $fromPath.Source
    }

    $candidates = New-Object System.Collections.Generic.List[string]

    if (-not [string]::IsNullOrWhiteSpace($env:JAVA_HOME)) {
        $javaHomeBin = Join-Path -Path $env:JAVA_HOME -ChildPath 'bin'
        $candidates.Add((Join-Path -Path $javaHomeBin -ChildPath 'keytool.exe'))
    }

    if (-not [string]::IsNullOrWhiteSpace($env:ProgramFiles)) {
        $candidates.Add((Join-Path -Path $env:ProgramFiles -ChildPath 'Android\Android Studio\jbr\bin\keytool.exe'))
        $candidates.Add((Join-Path -Path $env:ProgramFiles -ChildPath 'Android\Android Studio\jre\bin\keytool.exe'))
    }

    if (-not [string]::IsNullOrWhiteSpace($env:LOCALAPPDATA)) {
        $candidates.Add((Join-Path -Path $env:LOCALAPPDATA -ChildPath 'Programs\Android Studio\jbr\bin\keytool.exe'))
        $candidates.Add((Join-Path -Path $env:LOCALAPPDATA -ChildPath 'Programs\Android Studio\jre\bin\keytool.exe'))
    }

    $programFilesX86 = ${env:ProgramFiles(x86)}
    if (-not [string]::IsNullOrWhiteSpace($programFilesX86)) {
        $candidates.Add((Join-Path -Path $programFilesX86 -ChildPath 'Android\Android Studio\jbr\bin\keytool.exe'))
    }

    foreach ($candidate in $candidates) {
        if (Test-Path -LiteralPath $candidate -PathType Leaf) {
            return $candidate
        }
    }

    # Check common Windows JDK installation directories
    $jdkGlobs = New-Object System.Collections.Generic.List[string]
    if (-not [string]::IsNullOrWhiteSpace($env:ProgramFiles)) {
        $jdkGlobs.Add((Join-Path -Path $env:ProgramFiles -ChildPath 'Eclipse Adoptium\*\bin\keytool.exe'))
        $jdkGlobs.Add((Join-Path -Path $env:ProgramFiles -ChildPath 'Java\*\bin\keytool.exe'))
        $jdkGlobs.Add((Join-Path -Path $env:ProgramFiles -ChildPath 'Microsoft\*\bin\keytool.exe'))
        $jdkGlobs.Add((Join-Path -Path $env:ProgramFiles -ChildPath 'AdoptOpenJDK\*\bin\keytool.exe'))
        $jdkGlobs.Add((Join-Path -Path $env:ProgramFiles -ChildPath 'Zulu\*\bin\keytool.exe'))
    }

    foreach ($glob in $jdkGlobs) {
        $jdkMatches = @(Get-Item -Path $glob -ErrorAction SilentlyContinue | Sort-Object -Property FullName -Descending)
        if ($jdkMatches.Count -gt 0) {
            return $jdkMatches[0].FullName
        }
    }

    return $null
}

function Convert-SecureStringToPlainText {
    param([Parameter(Mandatory = $true)][System.Security.SecureString]$SecureValue)

    $bstr = [System.IntPtr]::Zero
    try {
        $bstr = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($SecureValue)
        return [System.Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
    }
    finally {
        if ($bstr -ne [System.IntPtr]::Zero) {
            [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
        }
    }
}

function Read-ConfirmedKeystorePassword {
    $maxAttempts = 3
    for ($attempt = 1; $attempt -le $maxAttempts; $attempt++) {
        $secFirst = $null
        $secSecond = $null
        $plainFirst = $null
        $plainSecond = $null

        try {
            $secFirst = Read-Host -Prompt 'Enter new keystore password (minimum 6 characters)' -AsSecureString
            if ($null -eq $secFirst -or $secFirst.Length -lt 6) {
                Write-Warning "Password must be at least 6 characters (attempt $attempt of $maxAttempts)."
                continue
            }

            $secSecond = Read-Host -Prompt 'Confirm keystore password' -AsSecureString
            if ($null -eq $secSecond -or $secSecond.Length -eq 0) {
                Write-Warning "Confirmation password cannot be empty (attempt $attempt of $maxAttempts)."
                continue
            }

            $plainFirst = Convert-SecureStringToPlainText -SecureValue $secFirst
            $plainSecond = Convert-SecureStringToPlainText -SecureValue $secSecond

            if (-not [string]::Equals($plainFirst, $plainSecond, [System.StringComparison]::Ordinal)) {
                Write-Warning "Passwords do not match (attempt $attempt of $maxAttempts)."
                continue
            }

            # Return a fresh SecureString copy after validation so locals are cleared in finally
            return $secFirst.Copy()
        }
        finally {
            $plainFirst = $null
            $plainSecond = $null
            if ($null -ne $secFirst) { $secFirst.Dispose() }
            if ($null -ne $secSecond) { $secSecond.Dispose() }
        }
    }

    throw 'Failed to collect a valid confirmed password after 3 attempts.'
}

function Main {
    if ([string]::IsNullOrWhiteSpace($Alias)) {
        throw 'Key alias must not be empty.'
    }

    $resolvedPath = Resolve-NormalizedPath -InputPath $KeystorePath

    if (Test-Path -LiteralPath $resolvedPath -PathType Container) {
        throw "Target path is a directory, not a keystore file: $resolvedPath"
    }

    $gitRepoRoot = Test-PathInsideGitRepo -TargetPath $resolvedPath
    if ($null -ne $gitRepoRoot) {
        throw "REFUSED: Target path '$resolvedPath' is inside a git repository ('$gitRepoRoot'). Store release keystores strictly outside any git repo."
    }

    $keytoolPath = Find-KeytoolPath
    if ($null -eq $keytoolPath) {
        throw 'Could not locate keytool.exe. Install JDK 17+ or Android Studio (or set JAVA_HOME) and re-run this script.'
    }

    Write-Host ''
    Write-Host '=== YTM Terminal Release Keystore Setup ===' -ForegroundColor Cyan
    Write-Host "Keystore path : $resolvedPath"
    Write-Host "Key alias     : $Alias"
    Write-Host "Format / key  : $StoreType / RSA 2048-bit / validity $ValidityDays days"
    Write-Host "keytool       : $keytoolPath"
    Write-Host ''

    if (Test-Path -LiteralPath $resolvedPath -PathType Leaf) {
        Write-Warning "An existing keystore already exists at: $resolvedPath"
        Write-Warning 'Replacing it will permanently change the app signing identity and break in-place updates for existing installs unless you have a backup.'
        $confirm = Read-Host -Prompt 'Type OVERWRITE (all caps) to replace it, or press Enter to cancel'
        if (-not [string]::Equals($confirm, 'OVERWRITE', [System.StringComparison]::Ordinal)) {
            Write-Host 'Cancelled. Existing keystore was NOT modified.' -ForegroundColor Yellow
            return
        }
        Write-Host ''
    }

    $parentDir = [System.IO.Path]::GetDirectoryName($resolvedPath)
    if ([string]::IsNullOrEmpty($parentDir)) {
        throw "Could not determine parent directory for: $resolvedPath"
    }
    if (-not (Test-Path -LiteralPath $parentDir -PathType Container)) {
        New-Item -ItemType Directory -Path $parentDir -Force | Out-Null
    }

    $securePassword = $null
    $plainPassword = $null
    $tempEnvName = 'YTM_KS_PASS_' + ([guid]::NewGuid().ToString('N'))
    $tempKeystorePath = Join-Path -Path $parentDir -ChildPath ('.tmp-' + ([guid]::NewGuid().ToString('N')) + '.jks')

    try {
        $securePassword = Read-ConfirmedKeystorePassword
        $plainPassword = Convert-SecureStringToPlainText -SecureValue $securePassword
        Set-Item -Path ("Env:$tempEnvName") -Value $plainPassword

        $keytoolArgs = @(
            '-genkeypair',
            '-v',
            '-keystore', $tempKeystorePath,
            '-storetype', $StoreType,
            '-alias', $Alias,
            '-keyalg', 'RSA',
            '-keysize', '2048',
            '-validity', $ValidityDays.ToString(),
            '-dname', $DName,
            '-storepass:env', $tempEnvName,
            '-keypass:env', $tempEnvName,
            '-noprompt'
        )

        Write-Host ''
        Write-Host 'Generating keystore...' -ForegroundColor Cyan

        # keytool prints informational messages to stderr; handle exit code explicitly.
        $prevEap = $ErrorActionPreference
        $exitCode = 1
        try {
            $ErrorActionPreference = 'Continue'
            & $keytoolPath @keytoolArgs
            $exitCode = $LASTEXITCODE
        }
        finally {
            $ErrorActionPreference = $prevEap
        }

        if ($exitCode -ne 0 -or -not (Test-Path -LiteralPath $tempKeystorePath -PathType Leaf)) {
            throw "keytool failed with exit code $exitCode."
        }

        Move-Item -LiteralPath $tempKeystorePath -Destination $resolvedPath -Force
    }
    finally {
        Remove-Item -Path ("Env:$tempEnvName") -ErrorAction SilentlyContinue
        $plainPassword = $null
        if ($null -ne $securePassword) {
            $securePassword.Dispose()
            $securePassword = $null
        }
        if (Test-Path -LiteralPath $tempKeystorePath -PathType Leaf) {
            Remove-Item -LiteralPath $tempKeystorePath -Force -ErrorAction SilentlyContinue
        }
    }

    [byte[]]$keystoreBytes = [System.IO.File]::ReadAllBytes($resolvedPath)
    if ($keystoreBytes.Length -eq 0) {
        throw "Generated keystore file is empty: $resolvedPath"
    }
    [string]$base64Keystore = [System.Convert]::ToBase64String($keystoreBytes, [System.Base64FormattingOptions]::None)

    $clipboardOk = $false
    try {
        Set-Clipboard -Value $base64Keystore
        $clipboardOk = $true
    }
    catch {
        $clipboardOk = $false
    }
    finally {
        $base64Keystore = $null
        $keystoreBytes = $null
    }

    Write-Host ''
    Write-Host "Keystore created at: $resolvedPath" -ForegroundColor Green
    if ($clipboardOk) {
        Write-Host 'Single-line Base64 keystore copied to your clipboard.' -ForegroundColor Green
    }
    else {
        Write-Warning 'Could not copy to clipboard automatically in this session.'
        Write-Host "Run this locally to copy it later: [Convert]::ToBase64String([IO.File]::ReadAllBytes('$resolvedPath')) | Set-Clipboard"
    }

    Write-Host ''
    Write-Host 'Add these 4 GitHub Actions Secrets:' -ForegroundColor Cyan
    Write-Host '  1. ANDROID_KEYSTORE_BASE64    -> paste from clipboard (single-line Base64)'
    Write-Host '  2. ANDROID_KEYSTORE_PASSWORD  -> the password you just entered'
    Write-Host "  3. ANDROID_KEY_ALIAS          -> $Alias"
    Write-Host '  4. ANDROID_KEY_PASSWORD       -> the same password you just entered'
    Write-Host ''
    Write-Host 'GitHub Secrets URL:' -ForegroundColor Cyan
    Write-Host '  https://github.com/CagatayKoroglu/Amoled-Player-yt-dlp/settings/secrets/actions'
    Write-Host ''
    Write-Host 'IMPORTANT BACKUP REMINDER:' -ForegroundColor Yellow
    Write-Host "  - Back up '$resolvedPath' AND its password offline (e.g., encrypted password manager + offline drive)."
    Write-Host '  - NEVER commit the .jks file or password to git.'
    Write-Host '  - Losing this keystore or password prevents future APKs from updating existing installs in place.'
    Write-Host ''
}

Main
