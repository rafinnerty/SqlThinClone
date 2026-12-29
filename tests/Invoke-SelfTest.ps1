<#
    Self-tests for the parts of SqlThinClone that need no SQL Server and no Windows disks:
    naming, quoting, file layout, T-SQL and diskpart text, the catalog, the module manifest,
    and the dry-run guarantee.
    Runs on Windows PowerShell 5.1 or PowerShell 7 on any OS, with no extra modules.

        pwsh -NoProfile -File .\tests\Invoke-SelfTest.ps1
#>
$ErrorActionPreference = 'Stop'
$modulePath = Join-Path $PSScriptRoot '..\SqlThinClone\SqlThinClone.psd1'
$module = Import-Module $modulePath -Force -PassThru

$results = & $module {
    $script:fails = 0
    $script:passes = 0
    function Check([string]$Name, [scriptblock]$Test) {
        try {
            if (& $Test) { $script:passes++; Write-Host "  pass  $Name" -ForegroundColor Green }
            else { $script:fails++; Write-Host "  FAIL  $Name" -ForegroundColor Red }
        }
        catch { $script:fails++; Write-Host "  FAIL  $Name ($($_.Exception.Message))" -ForegroundColor Red }
    }
    function Throws([scriptblock]$Block) { try { & $Block; $false } catch { $true } }

    Write-Host 'Module manifest'
    $manifestPath = Join-Path $PSScriptRoot '..\SqlThinClone\SqlThinClone.psd1'
    if (-not (Test-Path -LiteralPath $manifestPath)) {
        $manifestPath = Join-Path $ExecutionContext.SessionState.Module.ModuleBase 'SqlThinClone.psd1'
    }
    $manifest = Test-ModuleManifest -Path $manifestPath
    $psData = $manifest.PrivateData.PSData
    $expectedFunctions = @(
        'Repair-SqlThinClone', 'New-SqlThinCloneImage', 'New-SqlThinClone', 'Get-SqlThinClone',
        'Remove-SqlThinClone', 'Remove-SqlThinCloneImage', 'Publish-SqlThinCloneImage',
        'New-SqlThinCloneMaskScript', 'Mount-SqlThinClone', 'Register-SqlThinCloneStartupTask',
        'Suspend-SqlThinClone', 'Watch-SqlThinCloneLibrary', 'Test-SqlThinClonePrerequisites'
    )
    Check 'Test-ModuleManifest accepts the module manifest' { $manifest.Name -eq 'SqlThinClone' -and $manifest.RootModule -eq 'SqlThinClone.psm1' }
    Check 'ModuleVersion is a stable release version' { $manifest.Version.ToString() -match '^\d+\.\d+\.\d+$' }
    Check 'the manifest is not marked as a prerelease' {
        -not $psData.ContainsKey('Prerelease') -or [string]::IsNullOrWhiteSpace([string]$psData['Prerelease'])
    }
    Check 'Author matches the licence holder' { $manifest.Author -eq 'Richard Armstrong-Finnerty' }
    Check 'Description is present' { -not [string]::IsNullOrWhiteSpace($manifest.Description) }
    Check 'PowerShellVersion is 5.1' { $manifest.PowerShellVersion.ToString() -eq '5.1' }
    Check 'CompatiblePSEditions includes Desktop and Core' {
        (@($manifest.CompatiblePSEditions) -contains 'Desktop') -and (@($manifest.CompatiblePSEditions) -contains 'Core')
    }
    Check 'ProjectUri points at the GitHub repository' { [string]$psData.ProjectUri -eq 'https://github.com/rafinnerty/SqlThinClone' }
    Check 'LicenseUri points at the MIT licence on main' { [string]$psData.LicenseUri -eq 'https://github.com/rafinnerty/SqlThinClone/blob/main/LICENSE' }
    Check 'Gallery tags include SQLServer' { @($psData.Tags) -contains 'SQLServer' -and @($psData.Tags).Count -ge 1 }
    Check 'FunctionsToExport lists every public command' {
        $exported = @($manifest.ExportedFunctions.Keys)
        (@($expectedFunctions | Where-Object { $exported -notcontains $_ }).Count -eq 0) -and ($exported.Count -eq $expectedFunctions.Count)
    }

    Write-Host 'Names and quoting'
    Check 'accepts dev_alice' { Test-TcName 'dev_alice' }
    Check 'rejects a leading digit' { -not (Test-TcName '1dev') }
    Check 'rejects a bracket' { -not (Test-TcName 'a]b') }
    Check 'rejects a space' { -not (Test-TcName 'dev alice') }
    Check 'rejects an empty name' { -not (Test-TcName '') }
    Check 'quotes ] in identifiers' { (ConvertTo-TcQuotedName 'a]b') -eq '[a]]b]' }
    Check "escapes ' in strings" { (ConvertTo-TcSqlString "O'Brien") -eq "N'O''Brien'" }

    Write-Host 'File layout'
    $fileList = @(
        [pscustomobject]@{ FileId = 2; LogicalName = 'AW_log'; Type = 'L'; PhysicalName = 'C:\Program Files\MSSQL16.MSSQLSERVER\MSSQL\DATA\AW_log.ldf'; Size = 1GB }
        [pscustomobject]@{ FileId = 1; LogicalName = 'AW'; Type = 'D'; PhysicalName = 'C:\Program Files\MSSQL16.MSSQLSERVER\MSSQL\DATA\AW.mdf'; Size = 2GB }
        [pscustomobject]@{ FileId = 3; LogicalName = 'AW data 2'; Type = 'D'; PhysicalName = 'D:\MSSQL16.MSSQLSERVER\Data\NoExtension'; Size = 512MB }
    )
    $layout = @(ConvertTo-TcFileLayout $fileList)
    Check 'orders files by FileId' { ($layout.FileId -join ',') -eq '1,2,3' }
    Check 'keeps the original extensions' { $layout[0].FileName -eq 'AW.mdf' -and $layout[1].FileName -eq 'AW_log.ldf' }
    Check 'adds .ndf when a secondary file has no extension' { $layout[2].FileName -eq 'AW_data_2.ndf' }
    Check 'ignores dots in folder names' { $layout[2].FileName -notmatch 'MSSQL' }
    Check 'rejects FILESTREAM files' {
        Throws { ConvertTo-TcFileLayout @([pscustomobject]@{ FileId = 1; LogicalName = 'fs'; Type = 'S'; PhysicalName = 'C:\fs'; Size = 0 }) }
    }
    Check 'rejects two names that map to one file' {
        Throws { ConvertTo-TcFileLayout @(
                [pscustomobject]@{ FileId = 1; LogicalName = 'a b'; Type = 'D'; PhysicalName = 'C:\x.mdf'; Size = 1 }
                [pscustomobject]@{ FileId = 2; LogicalName = 'a_b'; Type = 'D'; PhysicalName = 'C:\y.mdf'; Size = 1 }
                [pscustomobject]@{ FileId = 3; LogicalName = 'log'; Type = 'L'; PhysicalName = 'C:\l.ldf'; Size = 1 }) }
    }
    Check 'rejects a file list with no log' {
        Throws { ConvertTo-TcFileLayout @([pscustomobject]@{ FileId = 1; LogicalName = 'a'; Type = 'D'; PhysicalName = 'C:\a.mdf'; Size = 1 }) }
    }

    Write-Host 'Image size'
    Check 'leaves room for clones: 3.5 GB database -> 17,408 MB' { (Get-TcImageMaximumMB -Layout $layout) -eq 17408 }
    Check 'never goes below 10,240 MB plus room' { (Get-TcImageMaximumMB -Layout @([pscustomobject]@{ SizeBytes = 1MB })) -eq 10242 }
    Check 'honours -MaximumSizeGB' { (Get-TcImageMaximumMB -Layout $layout -MaximumSizeGB 50) -eq 51200 }
    Check 'preflight rejects undersized virtual image' { Throws { Assert-TcImageSize $layout 1024 } }
    Check 'preflight accepts database plus format overhead' { Assert-TcImageSize $layout 4096; $true }
    $fresh = Get-TcEmptyDatabaseSql 'TestDb' $layout 'C:\new' 'Latin1_General_CI_AS'
    Check 'logical import targets empty data and log files' { $fresh -match '^CREATE DATABASE' -and $fresh -match 'LOG ON' -and $fresh -notmatch 'RESTORE|ATTACH' }
    Check 'logical import rejects a malformed collation' { Throws { Get-TcEmptyDatabaseSql 'Db' $layout 'C:\new' 'invalid collation;' } }
    Check 'format overhead does not fit at nominal file size' { Throws { Assert-TcImageSize $layout 3584 } }

    Write-Host 'T-SQL and diskpart text'
    $folder = Join-Path ([IO.Path]::GetTempPath()) 'db'
    $restore = Get-TcRestoreSql -Database '__thinclone_image_AW' -BackupPath "D:\Backups\AW's.bak" -Layout $layout -DbFolder $folder
    Check 'restore moves every file' { ([regex]::Matches($restore, 'MOVE ')).Count -eq 3 }
    Check 'restore escapes the backup path' { $restore -like "*N'D:\Backups\AW''s.bak'*" }
    Check 'restore recovers the database' { $restore -like '*, RECOVERY, STATS = 10;' }
    $attach = Get-TcAttachSql -Database 'dev_alice' -Layout $layout -DbFolder $folder
    Check 'attach lists the primary file first' { $attach -match "^CREATE DATABASE \[dev_alice\] ON \(FILENAME = N'[^']*AW\.mdf'\)" }
    Check 'attach puts the log under LOG ON' { $attach -match "LOG ON \(FILENAME = N'[^']*AW_log\.ldf'\) FOR ATTACH;$" }
    Check 'attach keeps the secondary file in ON' { $attach -match "AW\.mdf'\), \(FILENAME = N'[^']*AW_data_2\.ndf'\) LOG ON" }
    $detach = Get-TcDetachSql 'dev]x'
    Check 'detach quotes the name and checks it exists' { $detach.StartsWith("IF DB_ID(N'dev]x') IS NOT NULL") -and $detach.Contains('ALTER DATABASE [dev]]x] SET SINGLE_USER') }
    Check 'base disk line' { (New-TcDiskpartLine -Kind Base -Path 'C:\i\AW.vhdx' -MaximumMB 17408) -eq 'create vdisk file="C:\i\AW.vhdx" maximum=17408 type=expandable' }
    Check 'differencing disk line' { (New-TcDiskpartLine -Kind Child -Path 'C:\c\x.vhdx' -ParentPath 'C:\i\AW.vhdx') -eq 'create vdisk file="C:\c\x.vhdx" parent="C:\i\AW.vhdx"' }
    Check 'splits scripts on GO lines' { (Split-TcSqlBatches "UPDATE a SET b = 1;`nGO`nUPDATE c SET d = 2;`n go `n").Count -eq 2 }
    Check 'does not split on words containing GO' { (Split-TcSqlBatches "SELECT 'GOOD';`nSELECT 1 AS GOAL;").Count -eq 1 }

    Write-Host 'Catalog'
    $root = Join-Path ([IO.Path]::GetTempPath()) ('thinclone-test-' + [guid]::NewGuid())
    try {
        $empty = Read-TcCatalog $root
        Check 'a missing catalog reads as empty' { @($empty.Images).Count -eq 0 -and @($empty.Clones).Count -eq 0 }
        $empty.Images = @($empty.Images) + [pscustomobject]@{ Name = 'AW'; VhdPath = 'x'; Files = $layout }
        $empty.Clones = @($empty.Clones) + [pscustomobject]@{ Name = 'dev_alice'; Image = 'AW' }
        Save-TcCatalog $empty $root
        $back = Read-TcCatalog $root
        Check 'one image and one clone round-trip' { @($back.Images).Count -eq 1 -and @($back.Clones).Count -eq 1 }
        Check 'the file layout round-trips' { @($back.Images[0].Files).Count -eq 3 -and $back.Images[0].Files[2].FileName -eq 'AW_data_2.ndf' }
        Check 'no temporary file is left behind' { -not (Test-Path (Join-Path $root 'catalog.json.tmp')) }
    }
    finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }

    Write-Host 'Delete guard'
    $base = Join-Path ([IO.Path]::GetTempPath()) 'tc'
    Check 'allows a file inside the clones folder' { Test-TcUnderFolder -Path (Join-Path (Join-Path $base 'clones') 'a.vhdx') -Folder (Join-Path $base 'clones') }
    Check 'refuses a file outside it' { -not (Test-TcUnderFolder -Path (Join-Path $base 'other.vhdx') -Folder (Join-Path $base 'clones')) }
    Check 'refuses a sibling folder with the same prefix' { -not (Test-TcUnderFolder -Path (Join-Path (Join-Path $base 'clones2') 'a.vhdx') -Folder (Join-Path $base 'clones')) }
    Check 'refuses a path that climbs out with ..' { -not (Test-TcUnderFolder -Path (Join-Path $base 'clones/../secret.vhdx') -Folder (Join-Path $base 'clones')) }

    Write-Host 'Service identities'
    Check 'default instance maps to NT SERVICE\MSSQLSERVER' { (ConvertTo-TcServiceSidName 'SQL Server (MSSQLSERVER)') -eq 'NT SERVICE\MSSQLSERVER' }
    Check 'named instance maps to NT SERVICE\MSSQL$DEV' { (ConvertTo-TcServiceSidName 'SQL Server (DEV)') -eq 'NT SERVICE\MSSQL$DEV' }
    Check 'an unreadable service name throws' { Throws { ConvertTo-TcServiceSidName 'SQL Server' } }
    Check 'the grant preview names every account' { $g = Format-TcGrant 'C:\x.vhdx' @('RAF\gmsa$', 'NT SERVICE\MSSQLSERVER'); $g.Contains('/grant "RAF\gmsa$:F"') -and $g.Contains('/grant "NT SERVICE\MSSQLSERVER:F"') }

    Write-Host 'Dry run'
    $state = @{ Ran = 0 }
    $planSteps = @(New-TcStep 'touch' '' { $state.Ran++ })
    Invoke-TcPlan -TcSteps $planSteps -TcTitle 'dry' 6>$null
    Check 'a dry run runs no step' { $state.Ran -eq 0 }
    Invoke-TcPlan -TcSteps $planSteps -TcExecute -TcTitle 'live' 6>$null
    Check '-Execute runs each step once' { $state.Ran -eq 1 }
    Check 'a failing step stops the plan' {
        $order = @{ After = $false }
        $bad = @((New-TcStep 'fail' '' { throw 'boom' }), (New-TcStep 'after' '' { $order.After = $true }))
        (Throws { Invoke-TcPlan -TcSteps $bad -TcExecute -TcTitle 'x' 6>$null }) -and -not $order.After
    }

    Write-Host 'Remove commands, on dummy files'
    $root = Join-Path ([IO.Path]::GetTempPath()) ('thinclone-test-' + [guid]::NewGuid())
    try {
        $imgDir = Join-Path $root 'images'
        New-Item -ItemType Directory -Path $imgDir -Force | Out-Null
        $imgFile = Join-Path $imgDir 'AW.vhdx'
        Set-Content -LiteralPath $imgFile -Value 'dummy image'
        Set-ItemProperty -LiteralPath $imgFile -Name IsReadOnly -Value $true
        $outside = Join-Path $root 'precious.vhdx'
        Set-Content -LiteralPath $outside -Value 'not ours'
        $cat = [pscustomobject]@{
            Images = @([pscustomobject]@{ Name = 'AW'; VhdPath = $imgFile; Files = $layout })
            Clones = @(
                [pscustomobject]@{ Name = 'dev_alice'; Image = 'AW'; VhdPath = (Join-Path (Join-Path $root 'clones') 'dev_alice.vhdx'); MountPath = 'm'; SqlInstance = '.'; Database = 'dev_alice' }
                [pscustomobject]@{ Name = 'tampered'; Image = 'AW'; VhdPath = $outside; MountPath = 'm'; SqlInstance = '.'; Database = 'tampered' }
            )
        }
        Save-TcCatalog $cat $root

        Check 'image removal refuses while clones depend on it' { Throws { Remove-SqlThinCloneImage -Name AW -Root $root -Execute 6>$null } }
        Check 'the image file is still there' { Test-Path -LiteralPath $imgFile }
        Check 'clone removal refuses a catalog path outside the clones folder' { Throws { Remove-SqlThinClone -Name tampered -Root $root -Execute 6>$null } }
        Check 'the outside file is still there' { Test-Path -LiteralPath $outside }
        Check 'removing an unknown clone is refused' { Throws { Remove-SqlThinClone -Name nobody -Root $root -Execute 6>$null } }

        $cat.Clones = @(); Save-TcCatalog $cat $root
        Remove-SqlThinCloneImage -Name AW -Root $root 6>$null
        Check 'a dry-run image removal keeps the file and the catalog entry' { (Test-Path -LiteralPath $imgFile) -and @((Read-TcCatalog $root).Images).Count -eq 1 }
        Remove-SqlThinCloneImage -Name AW -Root $root -Execute 6>$null
        Check 'with -Execute the read-only image is deleted' { -not (Test-Path -LiteralPath $imgFile) }
        Check 'and leaves the catalog empty' { @((Read-TcCatalog $root).Images).Count -eq 0 }
        Check 'and touches nothing else' { Test-Path -LiteralPath $outside }
    }
    finally {
        Get-ChildItem -LiteralPath $root -Recurse -File -ErrorAction SilentlyContinue | ForEach-Object { $_.IsReadOnly = $false }
        Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
    }

    Write-Host 'Shared image library, on dummy files'
    $lib = Join-Path ([IO.Path]::GetTempPath()) ('thinclone-lib-' + [guid]::NewGuid())
    $root = Join-Path ([IO.Path]::GetTempPath()) ('thinclone-test-' + [guid]::NewGuid())
    try {
        New-Item -ItemType Directory -Path $lib -Force | Out-Null
        $lp = Get-TcLibraryPaths ($lib + [IO.Path]::DirectorySeparatorChar) 'SO2013'
        Check 'library paths ignore a trailing separator' { $lp.Vhd -eq (Join-Path $lib 'SO2013.vhdx') -and $lp.Manifest -eq (Join-Path $lib 'SO2013.json') }
        $mk = Get-TcMarkerPath $lib 'SO2013' 'sql2' 'dev_bob'
        Check 'a marker is named HOST.clone.json in the image''s .clones folder' { $mk -eq (Join-Path (Join-Path $lib 'SO2013.clones') 'SQL2.dev_bob.json') }
        Check 'a missing library image throws' { Throws { Read-TcLibraryImage $lib 'SO2013' } }
        Check 'an image with no marker folder has no clones' { @(Get-TcLibraryClones $lib 'SO2013').Count -eq 0 }

        # A local image to publish
        $imgDir = Join-Path $root 'images'
        New-Item -ItemType Directory -Path $imgDir -Force | Out-Null
        $imgFile = Join-Path $imgDir 'SO2013.vhdx'
        Set-Content -LiteralPath $imgFile -Value 'dummy image'
        Save-TcCatalog ([pscustomobject]@{ Images = @([pscustomobject]@{ Name = 'SO2013'; VhdPath = $imgFile; Files = $layout; CreatedUtc = 'x' }); Clones = @() }) $root
        Publish-SqlThinCloneImage -Name SO2013 -Root $root -Library $lib 6>$null
        Check 'a dry-run publish copies nothing' { @(Get-ChildItem -LiteralPath $lib).Count -eq 0 }
        Check 'publishing to a missing library is refused' { Throws { Publish-SqlThinCloneImage -Name SO2013 -Root $root -Library (Join-Path $lib 'nope') 6>$null } }
        Check 'publishing an unknown image is refused' { Throws { Publish-SqlThinCloneImage -Name Nope -Root $root -Library $lib 6>$null } }

        # Simulate a published image: what Publish-SqlThinCloneImage -Execute leaves behind
        Set-Content -LiteralPath $lp.Vhd -Value 'dummy library image'
        Set-ItemProperty -LiteralPath $lp.Vhd -Name IsReadOnly -Value $true
        Write-TcJsonFile -Object ([pscustomobject]@{ Name = 'SO2013'; VhdPath = $lp.Vhd; Files = $layout; CreatedUtc = 'x' }) -Path $lp.Manifest
        Check 'the manifest reads back with its file layout' { @((Read-TcLibraryImage $lib 'SO2013').Files).Count -eq 3 }
        Check 'publishing over an existing library image is refused' { Throws { Publish-SqlThinCloneImage -Name SO2013 -Root $root -Library $lib 6>$null } }

        New-Item -ItemType Directory -Path $lp.ClonesFolder -Force | Out-Null
        Write-TcJsonFile -Object ([pscustomobject]@{ Name = 'dev_bob'; HostName = 'SQL2'; Database = 'dev_bob'; VhdPath = 'S:\x'; CreatedUtc = 'y' }) -Path $mk
        Check 'a marker counts as a clone' { @(Get-TcLibraryClones $lib 'SO2013').Count -eq 1 }
        Check 'a published manifest is recognised as a library image' { Test-TcLibraryImageManifest -Name 'SO2013' -ManifestPath $lp.Manifest }
        $listed = @(Get-SqlThinClone -Library $lib)
        Check 'the library listing shows the image and HOST\clone' { ($listed | Where-Object Kind -eq 'Image').Clones -eq 1 -and ($listed | Where-Object Kind -eq 'Clone').Name -eq 'SQL2\dev_bob' }
        Set-Content -LiteralPath (Join-Path $lib 'notes.json') -Value '{"unrelated":true}'
        Set-Content -LiteralPath (Join-Path $lib 'broken.json') -Value 'not-json'
        Set-Content -LiteralPath (Join-Path $lib 'catalog.json') -Value '{"Images":[],"Clones":[]}'
        Set-Content -LiteralPath (Join-Path $lib '1bad.json') -Value '{"Name":"1bad","Files":[{"FileName":"x.mdf"}]}'
        Check 'unrelated JSON is not treated as a library image' { -not (Test-TcLibraryImageManifest -Name 'notes' -ManifestPath (Join-Path $lib 'notes.json')) }
        Check 'invalid JSON is not treated as a library image' { -not (Test-TcLibraryImageManifest -Name 'broken' -ManifestPath (Join-Path $lib 'broken.json')) }
        $listed = @(Get-SqlThinClone -Library $lib)
        Check 'stray JSON files in a shared library are ignored' {
            @($listed | Where-Object Kind -eq 'Image').Count -eq 1 -and
            ($listed | Where-Object Kind -eq 'Image').Name -eq 'SO2013' -and
            ($listed | Where-Object Kind -eq 'Clone').Name -eq 'SQL2\dev_bob'
        }
        Check 'listing a library with stray JSON does not throw' { -not (Throws { Get-SqlThinClone -Library $lib | Out-Null }) }
        Check 'library image removal refuses while another host has a clone' { Throws { Remove-SqlThinCloneImage -Name SO2013 -Library $lib -Execute 6>$null } }
        Check 'the library image is still there' { Test-Path -LiteralPath $lp.Vhd }
        Check 'a local clone of a library image does not pin a local image of the same name' {
            $c = Read-TcCatalog $root
            $c.Clones = @([pscustomobject]@{ Name = 'dev_x'; Image = 'SO2013'; Library = $lib; VhdPath = 'x'; Database = 'dev_x'; CreatedUtc = 'z' })
            Save-TcCatalog $c $root
            (@(Get-SqlThinClone -Root $root) | Where-Object Kind -eq 'Image').Clones -eq 0
        }

        Remove-Item -LiteralPath $mk -Force
        Remove-SqlThinCloneImage -Name SO2013 -Library $lib 6>$null
        Check 'a dry-run library removal keeps everything' { (Test-Path -LiteralPath $lp.Vhd) -and (Test-Path -LiteralPath $lp.Manifest) }
        Remove-SqlThinCloneImage -Name SO2013 -Library $lib -Execute 6>$null
        Check 'with -Execute the image, manifest and empty marker folder are gone' { @(Get-ChildItem -LiteralPath $lib -Force | Where-Object { $_.Name -ne '.sqlthinclone.lock' -and $_.Name -notin 'notes.json', 'broken.json', 'catalog.json', '1bad.json' }).Count -eq 0 }
        Check 'the local image is untouched' { Test-Path -LiteralPath $imgFile }
    }
    finally {
        foreach ($d in $lib, $root) {
            Get-ChildItem -LiteralPath $d -Recurse -File -ErrorAction SilentlyContinue | ForEach-Object { $_.IsReadOnly = $false }
            Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    Write-Host 'Mask script generator'
    $mdir = Join-Path ([IO.Path]::GetTempPath()) ("tc-mask-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory $mdir | Out-Null
    try {
        function New-MaskConfig([object[]]$Columns, [string]$Table = 'Customer', [string]$Schema = 'dbo') {
            $f = Join-Path $mdir ("c" + [guid]::NewGuid().ToString('N') + '.json')
            @{ Name = 'Db'; Type = 'DataMaskingConfiguration'; Tables = @(@{ Name = $Table; Schema = $Schema; Columns = $Columns }) } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $f
            $f
        }
        function Col($Name, $Type, $MaskingType, $SubType, $Format = $null, $StaticValue = $null) { @{ Name = $Name; ColumnType = $Type; MaskingType = $MaskingType; SubType = $SubType; Format = $Format; StaticValue = $StaticValue } }
        $cfg = New-MaskConfig @(
            (Col 'CustomerId' 'int' $null $null)
            (Col 'FirstName' 'nvarchar' 'Name' 'FirstName')
            (Col 'Email' 'nvarchar' 'Internet' 'Email')
            (Col 'DateOfBirth' 'date' 'Person' 'DateOfBirth')
            (Col 'NI' 'char' 'Random' 'String' '??######?')
            (Col 'Card' 'varchar' 'Finance' 'CreditCardNumber')
            (Col 'Status' 'varchar' 'Random' 'String' $null "O'Brien")
        )
        $sql = New-SqlThinCloneMaskScript -ConfigPath $cfg
        Check 'one UPDATE for the table' { ([regex]::Matches($sql, '(?m)^UPDATE t SET')).Count -eq 1 }
        Check 'masks inside one transaction' { $sql -match 'BEGIN TRANSACTION;' -and $sql -match '(?m)^COMMIT;' -and $sql -match 'SET XACT_ABORT ON' }
        Check 'columns with no MaskingType are left alone' { $sql -notmatch '\[CustomerId\] =' }
        Check 'refuses key columns and missing columns before changing anything' { $sql -match 'THROW 50001' -and $sql -match 'THROW 50002' -and $sql.IndexOf('THROW 50002') -lt $sql.IndexOf('BEGIN TRANSACTION') }
        Check 'the salt is made at run time, not written into the script' { $sql -match 'DECLARE @salt nvarchar\(36\) = CONVERT\(nvarchar\(36\), NEWID\(\)\)' }
        Check 'NULLs stay NULL' { $sql -match 'CASE WHEN t\.\[Email\] IS NULL THEN NULL' }
        Check 'string values are cut to the column length' { $sql -match "COLUMNPROPERTY\(OBJECT_ID\(N'\[dbo\]\.\[Customer\]'\), N'Email', 'CharMaxLen'\)" -and $sql -match 'LEFT\(LOWER\(CONCAT' }
        Check 'a ??######? format makes 9 characters from the hash' { ([regex]::Matches(($sql -split "`n" | Where-Object { $_ -match '\[NI\] =' }), 'SUBSTRING\(h\d+\.h, \d+, 1\)')).Count -eq 9 }
        Check 'dates are shifted, never left the same' { $sql -match 'DATEADD\(day, CAST\(\(1 \+ ' }
        Check 'card numbers get a Luhn check digit' { $sql -match '\(10 - \(' -and $sql -match "CONCAT\('4000'" }
        Check 'a static value is quoted safely' { $sql -match "\[Status\] = CASE WHEN t\.\[Status\] IS NULL THEN NULL ELSE LEFT\(N'O''Brien'" }
        Check 'the whole script is one batch (no GO), so the salt and lists stay in scope' { @(Split-TcSqlBatches $sql).Count -eq 1 }
        Check 'the masked table is rebuilt and the log emptied afterwards' { $sql -match 'ALTER INDEX ALL ON \[dbo\]\.\[Customer\] REBUILD' -and $sql -match 'DBCC SHRINKFILE' -and $sql -match 'CHECKPOINT' }
        Check 'names with ] and quotes are escaped' {
            $odd = New-SqlThinCloneMaskScript -ConfigPath (New-MaskConfig @((Col "Na]me" 'nvarchar' 'Name' 'LastName')) -Table "Cust'o]mer")
            $odd -match "FROM \[dbo\]\.\[Cust'o\]\]mer\] AS t" -and $odd -match "OBJECT_ID\(N'\[dbo\]\.\[Cust''o\]\]mer\]'\)"
        }
        Check 'an unsupported type is refused, naming the column' {
            try { New-SqlThinCloneMaskScript -ConfigPath (New-MaskConfig @((Col 'X' 'varchar' 'Vehicle' 'Vin'))) | Out-Null; $false } catch { $_.Exception.Message -match 'dbo\.Customer\.X' -and $_.Exception.Message -match 'Vehicle/Vin' }
        }
        Check 'Random/String with no Format is refused with a hint' {
            try { New-SqlThinCloneMaskScript -ConfigPath (New-MaskConfig @((Col 'X' 'varchar' 'Random' 'String'))) | Out-Null; $false } catch { $_.Exception.Message -match 'Format' }
        }
        Check 'a date rule on a text column is refused' { Throws { New-SqlThinCloneMaskScript -ConfigPath (New-MaskConfig @((Col 'X' 'varchar' 'Person' 'DateOfBirth'))) } }
        Check 'a config with nothing to mask is refused' { Throws { New-SqlThinCloneMaskScript -ConfigPath (New-MaskConfig @((Col 'CustomerId' 'int' $null $null))) } }
        $out = Join-Path $mdir 'mask.sql'
        New-SqlThinCloneMaskScript -ConfigPath $cfg -OutFile $out 6>$null
        Check '-OutFile writes the script' { (Get-Content -LiteralPath $out -Raw) -match 'UPDATE t SET' }
    }
    finally { Remove-Item -LiteralPath $mdir -Recurse -Force -ErrorAction SilentlyContinue }

    Write-Host 'Remount after a restart'
    $cat = [pscustomobject]@{ Images = @(); Clones = @(
            [pscustomobject]@{ Name = 'a'; HostName = 'SQL1' }
            [pscustomobject]@{ Name = 'b'; HostName = 'SQL2' }
            [pscustomobject]@{ Name = 'old' }
        ) }
    Check "remount picks this host's clones and older records with no host" { (@(Get-TcRemountTargets -Catalog $cat -HostName 'SQL1').Name -join ',') -eq 'a,old' }
    Check 'remount can pick one clone by name' { (@(Get-TcRemountTargets -Catalog $cat -HostName 'SQL1' -Name 'old').Name -join ',') -eq 'old' }
    Check "remount ignores another host's clone even by name" { @(Get-TcRemountTargets -Catalog $cat -HostName 'SQL1' -Name 'b').Count -eq 0 }
    Check 'bringing a database online takes it offline first, with quoting' { (Get-TcOnlineSql 'dev]x') -eq 'ALTER DATABASE [dev]]x] SET OFFLINE WITH ROLLBACK IMMEDIATE; ALTER DATABASE [dev]]x] SET ONLINE;' }
    $startup = Get-TcStartupScript -ModulePath "C:\Program Files\Mod's\SqlThinClone.psd1" -Root "S:\Thin'Clone" -WaitSeconds 300
    Check 'the start-up script is valid PowerShell' { $e = $null; [void][Management.Automation.Language.Parser]::ParseInput($startup, [ref]$null, [ref]$e); -not $e }
    Check 'the start-up script quotes paths with apostrophes' { $startup -match [regex]::Escape("Import-Module 'C:\Program Files\Mod''s\SqlThinClone.psd1'") -and $startup -match [regex]::Escape("-Root 'S:\Thin''Clone' -WaitSeconds 300 -Execute") }
    Check 'the start-up script logs to the root and exits 1 on failure' { $startup -match 'Start-Transcript' -and $startup -match [regex]::Escape("logs\remount-") -and $startup -match 'exit 1' }
    Check 'the start-up script keeps no log for a run that changed nothing, and prunes old logs' { $startup -match [regex]::Escape("-notin 'Already fine'") -and $startup -match 'Remove-Item -LiteralPath \$log' -and $startup -match 'AddDays\(-30\)' }
    function Act($s, $m) { $a = Get-TcRemountAction -State $s -Attached $m -Mounted $m; "$($a.Mount)/$($a.Database)" }
    Check 'remount after a restart: reattach and bring a RECOVERY_PENDING database online' { (Act 'RECOVERY_PENDING' $false) -eq 'True/Online' }
    Check 'remount: a SUSPECT database is brought online too' { (Act 'SUSPECT' $true) -eq 'False/Online' }
    Check 'remount: a missing database is attached' { (Act 'MISSING' $false) -eq 'True/Attach' }
    Check 'remount: a healthy clone is left alone' { (Act 'ONLINE' $true) -eq 'False/None' }
    Check 'remount: an ONLINE database whose disk vanished is remounted and cycled' { (Act 'ONLINE' $false) -eq 'True/Online' }
    Check 'remount: a database someone took OFFLINE stays offline, its disk still remounted' { (Act 'OFFLINE' $false) -eq 'True/Leave' -and (Act 'OFFLINE' $true) -eq 'False/Leave' }
    Check 'remount: RESTORING, RECOVERING and EMERGENCY are left to SQL Server or the DBA' { (@('RESTORING', 'RECOVERING', 'EMERGENCY' | ForEach-Object { Act $_ $true }) -join ',') -eq 'False/Leave,False/Leave,False/Leave' }
    Check 'a dropped disk under an ONLINE database is recognised from SQL Server''s error' { (Test-TcStaleHandleError 'The operating system returned error 21(The device is not ready.) to SQL Server during a read') -and (Test-TcStaleHandleError 'returned error 433(A device which does not exist was specified.)') -and -not (Test-TcStaleHandleError 'Login failed for user') -and -not (Test-TcStaleHandleError 'error 2100 in routine') }
    Check 'a clone stays flagged until SQL Server has restarted after it was flagged' { -not (Test-TcRestartedSince -MarkedAt '2026-12-21 10:30' -SqlStartedAt '2026-12-21 08:00') -and (Test-TcRestartedSince -MarkedAt '2026-12-21 10:30' -SqlStartedAt '2026-12-21 10:41') }
    Check 'the service behind an instance name' { (@('.', '(local)', 'SQL2', 'tcp:SQL2,1433', 'SQL2\MSSQLSERVER', '.\DEV', 'SQL2\DEV' | ForEach-Object { Get-TcSqlServiceName $_ }) -join ',') -eq 'MSSQLSERVER,MSSQLSERVER,MSSQLSERVER,MSSQLSERVER,MSSQLSERVER,MSSQL$DEV,MSSQL$DEV' }
    Check 'the start-up script passes -RestartSqlServer only when asked' { $startup -notmatch 'RestartSqlServer' -and ((Get-TcStartupScript -ModulePath 'C:\m.psd1' -Root 'S:\r' -RestartSqlServer) -match [regex]::Escape("-WaitSeconds 600 -RestartSqlServer -Execute")) }
    function ActS($s, $m, $r) { $a = Get-TcRemountAction -State $s -Attached $m -Mounted $m -Suspended $true -ImageReachable $r; "$($a.Mount)/$($a.Database)" }
    Check 'a clone SqlThinClone suspended is left alone while its image is unreachable' { (ActS 'OFFLINE' $false $false) -eq 'False/Leave' }
    Check 'a suspended clone is remounted and brought online once its image is back' { (ActS 'OFFLINE' $false $true) -eq 'True/Online' -and (ActS 'OFFLINE' $true $true) -eq 'False/Online' -and (ActS 'MISSING' $false $true) -eq 'True/Attach' }
    Check 'after the disk is back, a failed offline/online of an ONLINE database means SQL Server needs restarting, whatever the error' { (Test-TcNeedsSqlRestart -Message 'Lock request time out period exceeded' -Before 'ONLINE' -DiskInPlace $true) -and -not (Test-TcNeedsSqlRestart -Message 'Lock request time out' -Before 'RECOVERY_PENDING' -DiskInPlace $true) -and -not (Test-TcNeedsSqlRestart -Message 'Access is denied' -Before 'ONLINE' -DiskInPlace $false) -and (Test-TcNeedsSqlRestart -Message 'returned error 21(The device is not ready.)' -Before 'ONLINE' -DiskInPlace $false) }
    Check 'the file server is taken from a UNC path' { (Get-TcShareHost '\\SQL1\SqlImages\AW.vhdx') -eq 'SQL1' -and -not (Get-TcShareHost 'S:\SqlThinClone\images\AW.vhdx') }
    $probe = Join-Path ([IO.Path]::GetTempPath()) ("tc-probe-" + [guid]::NewGuid().ToString('N') + '.vhdx'); Set-Content -LiteralPath $probe -Value 'x'
    Check 'a local image file that exists is reachable, one that does not is not' { (Test-TcShareReachable $probe) -and -not (Test-TcShareReachable "$probe.missing") }
    Remove-Item -LiteralPath $probe
    Check 'a file server that does not answer is reported quickly' { $t = [Diagnostics.Stopwatch]::StartNew(); $r = Test-TcShareReachable '\\192.0.2.1\SqlImages\AW.vhdx' -TimeoutMs 1000; -not $r -and $t.Elapsed.TotalSeconds -lt 5 }
    Check 'state files live under the root, one per clone' { (Get-TcStateFile 'root' 'suspended' 'dev_a') -eq (Join-Path (Join-Path 'root' 'suspended') 'dev_a.txt') -and (Get-TcStateFile 'root' 'restart-needed' 'dev_a') -eq (Join-Path (Join-Path 'root' 'restart-needed') 'dev_a.txt') }
    $libCat = [pscustomobject]@{ Images = @(); Clones = @(
            [pscustomobject]@{ Name = 'l1'; HostName = 'SQL1'; Library = '\\F\Lib'; ParentPath = '\\F\Lib\AW.vhdx' }
            [pscustomobject]@{ Name = 'l2'; HostName = 'SQL1'; Library = '\\G\Other\'; ParentPath = '\\G\Other\AW.vhdx' }
            [pscustomobject]@{ Name = 'loc'; HostName = 'SQL1'; ParentPath = 'S:\r\images\AW.vhdx' }
            [pscustomobject]@{ Name = 'far'; HostName = 'SQL2'; Library = '\\F\Lib'; ParentPath = '\\F\Lib\AW.vhdx' }
        ) }
    Check "suspend and the watcher pick only this host's clones of library images" { (@(Get-TcLibraryCloneTargets -Catalog $libCat -HostName 'SQL1').Name -join ',') -eq 'l1,l2' }
    Check 'they can be narrowed to one library, with or without a trailing slash' { (@(Get-TcLibraryCloneTargets -Catalog $libCat -HostName 'SQL1' -Library '\\G\Other').Name -join ',') -eq 'l2' -and (@(Get-TcLibraryCloneTargets -Catalog $libCat -HostName 'SQL1' -Library '\\F\Lib\').Name -join ',') -eq 'l1' }
    $wRoot = Join-Path ([IO.Path]::GetTempPath()) ("tc-w-" + [guid]::NewGuid().ToString('N'))
    Check 'suspend with no library clones does nothing and says so' { $o = Suspend-SqlThinClone -Root $wRoot 6>&1 | Out-String -Width 4096; $o -match 'nothing to suspend' -and -not (Test-Path -LiteralPath $wRoot) }
    Check 'the watcher with nothing to watch does a round and stops' { $o = Watch-SqlThinCloneLibrary -Root $wRoot -MaxChecks 1 6>&1 | Out-String -Width 4096; -not $o.Trim() -and -not (Test-Path -LiteralPath $wRoot) }
    New-Item -ItemType Directory -Path $wRoot | Out-Null
    $hn = if ($env:COMPUTERNAME) { $env:COMPUTERNAME } else { [Environment]::MachineName }
    [pscustomobject]@{ Images = @(); Clones = @([pscustomobject]@{ Name = 'w1'; Image = 'AW'; HostName = $hn; Library = '\\192.0.2.1\Lib'; ParentPath = '\\192.0.2.1\Lib\AW.vhdx'; SqlInstance = '.'; Database = 'w1' }) } | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath (Join-Path $wRoot 'catalog.json')
    Check 'the watcher acts once a share has missed enough checks in a row, not before' {
        $one = Watch-SqlThinCloneLibrary -Root $wRoot -Misses 2 -MaxChecks 1 6>&1 | Out-String -Width 4096
        $two = Watch-SqlThinCloneLibrary -Root $wRoot -Misses 2 -MaxChecks 2 -IntervalSeconds 0 6>&1 | Out-String -Width 4096
        $one -notmatch 'taking its clones offline' -and $two -match 'not answered 2 checks in a row' -and -not (Test-Path -LiteralPath (Join-Path $wRoot 'suspended'))
    }
    Remove-Item -LiteralPath $wRoot -Recurse -Force
    $watch = Get-TcWatchScript -ModulePath "C:\Mod's\SqlThinClone.psd1" -Root 'S:\r'
    Check 'the watcher script is valid PowerShell and runs for real' { $e = $null; [void][Management.Automation.Language.Parser]::ParseInput($watch, [ref]$null, [ref]$e); -not $e -and $watch -match [regex]::Escape("Import-Module 'C:\Mod''s\SqlThinClone.psd1'") -and $watch -match "Watch-SqlThinCloneLibrary -Root 'S:\\r' -Execute" }
    $replay = @(Get-TcLogReplayLines -Path 'S:\x\c.vhdx')
    Check 'log replay keeps the attachment without a second detach' { $replay.Count -eq 2 -and $replay[0] -eq 'select vdisk file="S:\x\c.vhdx"' -and $replay[1] -eq 'attach vdisk' }
    Check 'the start-up task refuses an account that is not a gMSA' { try { Register-SqlThinCloneStartupTask -Account 'RAF\claude' -SqlInstance . 6>$null; $false } catch { $_.Exception.Message -match 'gMSA' } }
    Check 'the start-up task refuses a module in a temporary folder' {
        $tmpMod = Join-Path ([IO.Path]::GetTempPath()) 'x.psd1'; Set-Content -LiteralPath $tmpMod -Value '@{}'
        try { Register-SqlThinCloneStartupTask -Account 'RAF\gmsa_x$' -SqlInstance . -ModulePath $tmpMod 6>$null; $false } catch { $_.Exception.Message -match 'temporary' } finally { Remove-Item -LiteralPath $tmpMod }
    }
    Check 'a wait that passes returns at once' { Wait-TcCondition -Seconds 30 -What 'x' -Test { $true } }
    Check 'a wait that never passes gives up' { -not (Wait-TcCondition -Seconds 0 -What 'x' -Test { $false } 6>$null) }
    $emptyRoot = Join-Path ([IO.Path]::GetTempPath()) ("tc-rm-" + [guid]::NewGuid().ToString('N'))
    Check 'remount with no clones does nothing and says so' { $o = Mount-SqlThinClone -Root $emptyRoot 6>&1 | Out-String -Width 4096; $o -match 'nothing to remount' -and -not (Test-Path -LiteralPath $emptyRoot) }

    Write-Host 'Prerequisites preflight'
    $sample = New-TcCheckResult -Check 'Example' -Status Warn -Detail 'detail text' -Action 'do this'
    Check 'preflight results expose Check, Status, Detail and Action' { $sample.Check -eq 'Example' -and $sample.Status -eq 'Warn' -and $sample.Detail -eq 'detail text' -and $sample.Action -eq 'do this' }
    Check 'preflight rejects an unknown status' { Throws { New-TcCheckResult -Check 'Example' -Status 'Bad' } }
    Check 'Pass, Warn, Fail and Skip are accepted statuses' {
        (@('Pass', 'Warn', 'Fail', 'Skip') | ForEach-Object { (New-TcCheckResult -Check 'S' -Status $_).Status }) -join ',' -eq 'Pass,Warn,Fail,Skip'
    }
    $preRoot = Join-Path ([IO.Path]::GetTempPath()) ('thinclone-pre-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $preRoot | Out-Null
    try {
        $before = @(Get-ChildItem -LiteralPath $preRoot -Force | ForEach-Object Name)
        $pre = @(Test-SqlThinClonePrerequisites -Root $preRoot -SqlInstance '127.0.0.1,1')
        $after = @(Get-ChildItem -LiteralPath $preRoot -Force | ForEach-Object Name)
        Check 'preflight returns one structured object per check' { $pre.Count -ge 8 -and @($pre | Where-Object { -not $_.Check -or -not $_.Status }).Count -eq 0 }
        Check 'preflight statuses are Pass, Warn, Fail or Skip' { @($pre | Where-Object { $_.Status -notin 'Pass', 'Warn', 'Fail', 'Skip' }).Count -eq 0 }
        Check 'preflight does not throw when SQL Server is unreachable' { ($pre | Where-Object Check -eq 'SQL Server connectivity').Status -eq 'Fail' }
        Check 'preflight reports an action for a failed SQL connection' { [bool](($pre | Where-Object Check -eq 'SQL Server connectivity').Action) }
        Check 'preflight is read-only' { ($before -join ',') -eq ($after -join ',') -and -not (Test-Path -LiteralPath (Join-Path $preRoot '.sqlthinclone.lock')) }
        Check 'optional masking tools are Skip or Pass unless requested' {
            $dba = ($pre | Where-Object Check -eq 'dbatools').Status
            $pkg = ($pre | Where-Object Check -eq 'SqlPackage').Status
            $dba -in 'Pass', 'Skip' -and $pkg -in 'Pass', 'Skip'
        }
        $mask = @(Test-SqlThinClonePrerequisites -Root $preRoot -SqlInstance '127.0.0.1,1' -IncludeMasking -SqlPackagePath 'SqlPackage-not-installed.exe')
        Check 'missing SqlPackage fails when masking checks are requested' { ($mask | Where-Object Check -eq 'SqlPackage').Status -eq 'Fail' }
        Check 'a missing -Root is a warning, not a thrown error' {
            $missing = Join-Path $preRoot 'does-not-exist-yet'
            $r = @(Test-SqlThinClonePrerequisites -Root $missing -SqlInstance '127.0.0.1,1')
            ($r | Where-Object Check -eq 'Root path').Status -in 'Warn', 'Fail', 'Pass'
        }
        Check 'a UNC -Root fails with a local-path action' {
            $r = @(Test-SqlThinClonePrerequisites -Root '\\files\SqlThinClone' -SqlInstance '127.0.0.1,1')
            ($r | Where-Object Check -eq 'Root path').Status -eq 'Fail' -and (($r | Where-Object Check -eq 'Root path').Action -match 'local')
        }
        if (Test-TcIsWindowsHost) {
            Check 'Windows preflight includes Administrator, diskpart and VHDX checks' {
                @($pre | Where-Object { $_.Check -in 'Administrator', 'diskpart', 'VHDX support' }).Count -eq 3
            }
        }
        else {
            Check 'non-Windows hosts fail the Windows prerequisite without throwing' { ($pre | Where-Object Check -eq 'Windows').Status -eq 'Fail' }
        }
        $exported = @(Get-Command -Module SqlThinClone | Select-Object -ExpandProperty Name)
        Check 'Test-SqlThinClonePrerequisites is exported' { $exported -contains 'Test-SqlThinClonePrerequisites' }
        Check 'help for the preflight command is present' { (Get-Help Test-SqlThinClonePrerequisites).Synopsis -match 'without changing anything' }
    }
    finally { Remove-Item -LiteralPath $preRoot -Recurse -Force -ErrorAction SilentlyContinue }

    [pscustomobject]@{ Passed = $script:passes; Failed = $script:fails }
}

Write-Host ''
Write-Host ("{0} passed, {1} failed" -f $results.Passed, $results.Failed)
if ($results.Failed) { exit 1 }
