$ErrorActionPreference = 'Stop'

function Assert-HandyPlusSignature($Path) {
    $signature = Get-AuthenticodeSignature -LiteralPath $Path
    if ($signature.Status -ne 'Valid' -or $signature.SignerCertificate.Thumbprint -ne $signerThumbprint) {
        throw "Expected a valid HandyPlus signature on '$Path'. $($signature.StatusMessage) Expected signer: $signerThumbprint. If Windows does not trust the certificate, run 'just trust-cert'."
    }
}

$created = $false
$mutex = [Threading.Mutex]::new($true, 'Local\HandyPlus.LocalInstall', [ref]$created)
if (-not $created) {
    $mutex.Dispose()
    throw 'Another HandyPlus local install is already running.'
}

try {
    Push-Location (Join-Path $PSScriptRoot '..')
    try {
        $config = Get-Content -Raw 'src-tauri/tauri.conf.json' | ConvertFrom-Json
        $signing = Get-Content -Raw 'src-tauri/tauri.signed.json' | ConvertFrom-Json
        $signerThumbprint = $signing.bundle.windows.certificateThumbprint

        $metadata = cargo metadata --no-deps --format-version 1 --manifest-path src-tauri/Cargo.toml
        if ($LASTEXITCODE -ne 0) { throw 'Could not locate the Cargo target directory.' }
        $bundleDir = Join-Path ($metadata | ConvertFrom-Json).target_directory 'release/bundle/nsis'

        $buildStarted = [DateTime]::UtcNow
        bun run build-signed --bundles nsis
        if ($LASTEXITCODE -ne 0) { throw "Signed HandyPlus build failed (exit $LASTEXITCODE)." }

        $installer = @(Get-ChildItem -LiteralPath $bundleDir -Filter "$($config.productName)_$($config.version)_*-setup.exe" -File |
            Where-Object LastWriteTimeUtc -ge $buildStarted)
        if ($installer.Count -ne 1) {
            throw "Expected one freshly built HandyPlus $($config.version) installer in '$bundleDir'; found $($installer.Count)."
        }
        $installerPath = $installer[0].FullName
        Assert-HandyPlusSignature $installerPath

        $installKey = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\$($config.productName)"
        $installDir = Join-Path $env:LOCALAPPDATA $config.productName
        $installArgs = @('/S')
        if (Test-Path -LiteralPath $installKey) {
            $installDir = (Get-ItemPropertyValue -LiteralPath $installKey -Name InstallLocation).Trim('"')
            $installArgs += '/UPDATE'
        }
        if (-not [IO.Path]::IsPathRooted($installDir)) {
            throw "Invalid HandyPlus install path: '$installDir'."
        }

        $dataDir = Join-Path $env:APPDATA $config.identifier
        $settings = Join-Path $dataDir 'settings_store.json'
        $backupDir = Join-Path $dataDir 'local-install-backups'
        if (Test-Path -LiteralPath $settings -PathType Leaf) {
            New-Item -ItemType Directory -Path $backupDir -Force | Out-Null
            $timestamp = [DateTime]::UtcNow.ToString('yyyyMMddTHHmmssfffffffZ')
            $backup = Join-Path $backupDir "settings_store-$timestamp.json"
            Copy-Item -LiteralPath $settings -Destination $backup
            Write-Host "Settings backed up to '$backup'."
        }

        # NSIS closes the running app. Its /D argument must be last and unquoted.
        $installArgs += "/D=$installDir"
        $setup = Start-Process -FilePath $installerPath -ArgumentList $installArgs -Wait -PassThru
        if ($setup.ExitCode -ne 0) { throw "HandyPlus installer failed (exit $($setup.ExitCode))." }

        $app = Get-Item -LiteralPath (Join-Path $installDir 'handy.exe')
        Assert-HandyPlusSignature $app.FullName
        if ($app.VersionInfo.ProductVersion -ne $config.version) {
            throw "Expected HandyPlus $($config.version) at '$($app.FullName)', found $($app.VersionInfo.ProductVersion)."
        }

        Start-Process -FilePath $app.FullName -WorkingDirectory $installDir
        if (Test-Path -LiteralPath $backupDir -PathType Container) {
            Get-ChildItem -LiteralPath $backupDir -Filter 'settings_store-*.json' -File |
                Sort-Object Name -Descending |
                Select-Object -Skip 3 |
                ForEach-Object { Remove-Item -LiteralPath $_.FullName }
        }
        Write-Host "Installed and launched HandyPlus $($config.version)."
    } finally {
        Pop-Location
    }
} finally {
    $mutex.ReleaseMutex()
    $mutex.Dispose()
}
