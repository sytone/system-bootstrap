# Immutable bundle cache helpers. Importing this file performs no I/O.

function Get-BootstrapBundleFile {
    <#
    .SYNOPSIS
    Lists the complete payload required by the immutable bundle protocol.
    .EXAMPLE
    Get-BootstrapBundleFile
    .OUTPUTS
    System.String filenames.
    #>
    [CmdletBinding()]
    param()
    @('CommonLibrary.ps1', 'SetupLibrary.ps1', 'BundleLibrary.ps1', 'Get-BootstrapAndRun.ps1',
        'Start-SystemBootstrap.ps1', 'Start-SystemSetup.ps1', 'basesystem.dsc.yaml')
}

function Get-BootstrapContentHash {
    <#
    .SYNOPSIS
    Hashes UTF-8 source text consistently across Desktop and Core.
    .PARAMETER Content
    Decoded source content. File BOM bytes are not part of this content hash.
    .EXAMPLE
    Get-BootstrapContentHash -Content $sourceText
    .OUTPUTS
    System.String lowercase SHA-256 digest.
    #>
    [CmdletBinding()]
    param([string]$Content)
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        return ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Content)))).Replace('-', '').ToLowerInvariant()
    } finally {
        $sha.Dispose()
    }
}

function Test-BootstrapBundleContent {
    <#
    .SYNOPSIS
    Rejects incomplete or syntactically invalid bundles without executing source.
    .PARAMETER Content
    Hashtable of required filenames and source content.
    .EXAMPLE
    Test-BootstrapBundleContent -Content $bundle
    .OUTPUTS
    None. Throws on validation failure.
    #>
    [CmdletBinding()]
    param([hashtable]$Content)
    foreach ($file in Get-BootstrapBundleFile) {
        if (-not $Content.ContainsKey($file) -or [string]::IsNullOrWhiteSpace($Content[$file])) {
            throw "Incomplete bundle: '$file'."
        }
        if ($file.EndsWith('.ps1')) {
            $tokens = $null
            $errors = $null
            $null = [Management.Automation.Language.Parser]::ParseInput($Content[$file], [ref]$tokens, [ref]$errors)
            if ($errors.Count) {
                throw "Bundle file '$file' has PowerShell parse errors: $($errors.Message -join '; ')"
            }
        }
    }
}

function Get-BootstrapCachedBundle {
    <#
    .SYNOPSIS
    Validates every cached payload hash before returning its directory.
    .PARAMETER CacheRoot
    Directory containing revision-specific immutable bundles.
    .PARAMETER Revision
    Full commit SHA or local content digest.
    .EXAMPLE
    Get-BootstrapCachedBundle -CacheRoot $cacheRoot -Revision $revision
    .OUTPUTS
    System.String path, or no output when the revision is not cached.
    .NOTES
    Corrupt or incomplete caches fail closed; no fallback or overwrite is attempted.
    #>
    [CmdletBinding()]
    param([string]$CacheRoot, [string]$Revision)
    if ($Revision -notmatch '^(?:[a-f0-9]{40}|local-[a-f0-9]{64})$') {
        throw 'Cache revision must be a commit SHA or local content digest.'
    }
    $path = Join-Path $CacheRoot $Revision
    if (-not (Test-Path -LiteralPath $path)) {
        return
    }
    $manifest = Get-Content -LiteralPath (Join-Path $path 'manifest.json') -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
    if ($manifest.Revision -ne $Revision -or $manifest.SchemaVersion -ne 1) {
        throw "Invalid cached bundle manifest: '$path'."
    }
    $content = @{}
    foreach ($file in Get-BootstrapBundleFile) {
        $content[$file] = [IO.File]::ReadAllText((Join-Path $path $file))
        if ((Get-BootstrapContentHash $content[$file]) -ne $manifest.Hashes.$file) {
            throw "Cached bundle integrity failure: '$file'. No fallback or overwrite attempted."
        }
    }
    Test-BootstrapBundleContent $content
    return $path
}

function Save-BootstrapBundle {
    <#
    .SYNOPSIS
    Publishes a complete validated bundle using a same-volume directory rename.
    .PARAMETER CacheRoot
    Directory for versioned bundles and unique temporary staging directories.
    .PARAMETER Revision
    Full commit SHA or local content digest.
    .PARAMETER Content
    Hashtable of all filenames from Get-BootstrapBundleFile and their source text.
    .EXAMPLE
    Save-BootstrapBundle -CacheRoot $cacheRoot -Revision $revision -Content $content
    .OUTPUTS
    System.String validated published directory.
    .NOTES
    Caller must hold the apply lock. Unique staging does not replace locking:
    simultaneous publishers could otherwise race on the same destination.
    #>
    [CmdletBinding()]
    param([string]$CacheRoot, [string]$Revision, [hashtable]$Content)
    Test-BootstrapBundleContent $Content
    $cached = Get-BootstrapCachedBundle -CacheRoot $CacheRoot -Revision $Revision
    if ($cached) {
        return $cached
    }
    $null = New-Item -Path $CacheRoot -ItemType Directory -Force -ErrorAction Stop
    $stage = Join-Path $CacheRoot ('.staging-' + [guid]::NewGuid().ToString('N'))
    $null = New-Item -Path $stage -ItemType Directory -ErrorAction Stop
    try {
        $hashes = @{}
        foreach ($file in Get-BootstrapBundleFile) {
            [IO.File]::WriteAllText((Join-Path $stage $file), $Content[$file], [Text.UTF8Encoding]::new($true))
            $hashes[$file] = Get-BootstrapContentHash $Content[$file]
        }
        [pscustomobject]@{
            SchemaVersion = 1
            Revision      = $Revision
            Hashes        = $hashes
        } |
            ConvertTo-Json -Depth 10 | Set-Content -LiteralPath (Join-Path $stage 'manifest.json') -Encoding UTF8 -ErrorAction Stop
        # Directory rename on the same volume publishes only a complete validated snapshot.
        $destination = Join-Path $CacheRoot $Revision
        Move-Item -LiteralPath $stage -Destination $destination -ErrorAction Stop
        return Get-BootstrapCachedBundle -CacheRoot $CacheRoot -Revision $Revision
    } finally {
        if (Test-Path -LiteralPath $stage) {
            Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction Stop
        }
    }
}
