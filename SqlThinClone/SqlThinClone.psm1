#Requires -Version 5.1
<#
    SqlThinClone: thin, writable copies of a SQL Server database in seconds.

    An image is a full copy of a database's files inside a VHDX virtual disk, written once and then
    marked read-only. A clone is a differencing VHDX whose parent is the image: it stores only the
    pages the clone changes, so it starts at a few megabytes. The clone's disk is mounted to a folder
    and its database attached with CREATE DATABASE ... FOR ATTACH.

    Everything that changes something is dry-run by default. Each command prints the steps it would
    take (with the exact T-SQL and diskpart commands) and does nothing until you add -Execute.
#>
Set-StrictMode -Version Latest

$script:DefaultRoot = 'C:\SqlThinClone'

#region Naming, quoting and paths ---------------------------------------------------------------

function Test-TcName {
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Name)
    return ($Name -match '^[A-Za-z][A-Za-z0-9_]{0,99}$')
}

function Assert-TcName {
    param([string]$Name, [string]$What)
    if (-not (Test-TcName $Name)) {
        throw "$What '$Name' is not valid. Use a letter followed by up to 99 letters, digits or underscores."
    }
}

function ConvertTo-TcQuotedName {
    param([Parameter(Mandatory)][string]$Name)
    '[' + $Name.Replace(']', ']]') + ']'
}

function ConvertTo-TcSqlString {
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Value)
    "N'" + $Value.Replace("'", "''") + "'"
}

function Get-TcPaths {
    param(
        [Parameter(Mandatory)][string]$Root,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][ValidateSet('Image', 'Clone')][string]$Kind
    )
    $vhdFolder = if ($Kind -eq 'Image') { 'images' } else { 'clones' }
    $mountName = if ($Kind -eq 'Image') { "_image_$Name" } else { $Name }
    $mount = Join-Path (Join-Path $Root 'mounts') $mountName
    [pscustomobject]@{
        VhdFolder = Join-Path $Root $vhdFolder
        Vhd       = Join-Path (Join-Path $Root $vhdFolder) "$Name.vhdx"
        Mount     = $mount
        DbFolder  = Join-Path $mount 'db'
    }
}

function Test-TcUnderFolder {
    # True when Path sits inside Folder. Guards every delete against a hand-edited catalog.
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Folder)
    $sep = [IO.Path]::DirectorySeparatorChar
    $full = [IO.Path]::GetFullPath($Path)
    $base = [IO.Path]::GetFullPath($Folder).TrimEnd($sep, '\', '/') + $sep
    return $full.StartsWith($base, [StringComparison]::OrdinalIgnoreCase)
}

#endregion

#region Database file layout and T-SQL ----------------------------------------------------------

function ConvertTo-TcFileLayout {
    # Turns RESTORE FILELISTONLY rows into the file names the image and every clone will use.
    param([Parameter(Mandatory)][object[]]$FileList)
    $layout = foreach ($f in ($FileList | Sort-Object { [int]$_.FileId })) {
        $type = [string]$f.Type
        if ($type -notin 'D', 'L') {
            throw "File '$($f.LogicalName)' is type '$type' (FILESTREAM or full-text). This version supports data (D) and log (L) files only."
        }
        $ext = [IO.Path]::GetExtension(([string]$f.PhysicalName).Replace('\', '/'))
        if (-not $ext) {
            $ext = if ($type -eq 'L') { '.ldf' } elseif ([int]$f.FileId -eq 1) { '.mdf' } else { '.ndf' }
        }
        $safe = ([string]$f.LogicalName) -replace '[^A-Za-z0-9_.-]', '_'
        [pscustomobject]@{
            FileId      = [int]$f.FileId
            LogicalName = [string]$f.LogicalName
            Type        = $type
            SizeBytes   = [int64]$f.Size
            FileName    = "$safe$ext"
        }
    }
    $layout = @($layout)
    $clash = @($layout | Group-Object FileName | Where-Object Count -gt 1)
    if ($clash.Count) {
        throw "Two or more logical file names map to the same file name: $(($clash.Name) -join ', ')."
    }
    if (-not @($layout | Where-Object Type -eq 'L').Count) { throw 'The backup lists no log file.' }
    $layout
}

function Get-TcImageMaximumMB {
    # A differencing disk can never grow past its parent's maximum size, so the image is created
    # with room for clones to write: twice the database size plus 10 GB. The disk is expandable,
    # so the unused space costs nothing.
    param([Parameter(Mandatory)][object[]]$Layout, [int]$MaximumSizeGB = 0)
    if ($MaximumSizeGB -gt 0) { return [int64]$MaximumSizeGB * 1024 }
    $bytes = [int64](($Layout | Measure-Object -Property SizeBytes -Sum).Sum)
    $mb = [int64][math]::Ceiling($bytes / 1MB)
    [int64][math]::Max(10240, $mb * 2 + 10240)
}

function Get-TcRestoreSql {
    param([string]$Database, [string]$BackupPath, [object[]]$Layout, [string]$DbFolder)
    $moves = foreach ($f in $Layout) {
        'MOVE {0} TO {1}' -f (ConvertTo-TcSqlString $f.LogicalName), (ConvertTo-TcSqlString (Join-Path $DbFolder $f.FileName))
    }
    'RESTORE DATABASE {0} FROM DISK = {1} WITH {2}, RECOVERY, STATS = 10;' -f `
        (ConvertTo-TcQuotedName $Database), (ConvertTo-TcSqlString $BackupPath), ($moves -join ', ')
}

function Get-TcAttachSql {
    param([string]$Database, [object[]]$Layout, [string]$DbFolder)
    $spec = { param($f) '(FILENAME = {0})' -f (ConvertTo-TcSqlString (Join-Path $DbFolder $f.FileName)) }
    $data = foreach ($f in ($Layout | Where-Object Type -eq 'D' | Sort-Object FileId)) { & $spec $f }
    $log = foreach ($f in ($Layout | Where-Object Type -eq 'L' | Sort-Object FileId)) { & $spec $f }
    'CREATE DATABASE {0} ON {1} LOG ON {2} FOR ATTACH;' -f (ConvertTo-TcQuotedName $Database), (@($data) -join ', '), (@($log) -join ', ')
}

function Get-TcDetachSql {
    param([string]$Database)
    $q = ConvertTo-TcQuotedName $Database
    $s = ConvertTo-TcSqlString $Database
    "IF DB_ID($s) IS NOT NULL BEGIN ALTER DATABASE $q SET SINGLE_USER WITH ROLLBACK IMMEDIATE; EXEC sp_detach_db @dbname = $s, @skipchecks = 'true'; END;"
}

function Split-TcSqlBatches {
    # Splits a script on GO lines, as sqlcmd does, because SqlClient cannot run GO.
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Script)
    # The leading comma stops PowerShell unrolling a one-batch result into a bare string.
    , @($Script -split '(?im)^[ \t]*GO[ \t]*$' | Where-Object { $_.Trim() })
}

#endregion

#region diskpart, disks and folders (Windows only) ---------------------------------------------

function New-TcDiskpartLine {
    param(
        [Parameter(Mandatory)][ValidateSet('Base', 'Child')][string]$Kind,
        [Parameter(Mandatory)][string]$Path,
        [string]$ParentPath,
        [int64]$MaximumMB
    )
    if ($Kind -eq 'Base') { "create vdisk file=`"$Path`" maximum=$MaximumMB type=expandable" }
    else { "create vdisk file=`"$Path`" parent=`"$ParentPath`"" }
}

function Get-TcLogReplayLines {
    # After a power cut a VHDX has an unreplayed log, and Windows' storage cmdlets (Get-DiskImage,
    # Mount-DiskImage) can fail with access denied. Keep diskpart's attachment
    # instead of tearing it down while the storage stack is discovering it.
    param([Parameter(Mandatory)][string]$Path)
    "select vdisk file=`"$Path`""
    'attach vdisk'
}

function Invoke-TcDiskpart {
    param([Parameter(Mandatory)][string[]]$Lines)
    $file = [IO.Path]::GetTempFileName()
    try {
        Set-Content -LiteralPath $file -Value $Lines -Encoding ASCII
        $out = & diskpart.exe /s $file 2>&1
        if ($LASTEXITCODE -ne 0) { throw "diskpart failed (exit $LASTEXITCODE):`n$($out -join "`n")" }
    }
    finally { Remove-Item -LiteralPath $file -ErrorAction SilentlyContinue }
}

function Get-TcFreeBytes {
    param([string]$Path)
    $directory = [IO.Path]::GetFullPath($Path)
    while (!(Test-Path -LiteralPath $directory)) {
        $directory = Split-Path -Parent $directory
        if (!$directory) { throw "Cannot locate storage for $Path." }
    }
    if ($env:OS -eq 'Windows_NT') {
        $volume = Get-Volume -FilePath $directory -ErrorAction Stop
        if ($null -eq $volume -or $null -eq $volume.SizeRemaining) { throw "Cannot determine free space for $Path." }
        return [long]$volume.SizeRemaining
    }
    ([IO.DriveInfo]::new([IO.Path]::GetPathRoot($directory))).AvailableFreeSpace
}

function Assert-TcCapacity {
    param([string]$Path, [long]$Required = 64MB)
    $free = Get-TcFreeBytes $Path
    if ($free -lt $Required) {
        throw "Insufficient free space for $Path. Available $free bytes, required $Required bytes. Free space and retry."
    }
}

function Assert-TcImageSize {
    param([object[]]$Layout, [long]$MaximumMB)
    $size = [long](($Layout | Measure-Object -Property SizeBytes -Sum).Sum)
    if (($MaximumMB * 1MB) -lt ($size + 64MB)) {
        throw "Insufficient image capacity. Database files require $size bytes plus 64 MiB for formatting. Increase -MaximumSizeGB or omit it."
    }
}

function Mount-TcVhd {
    param([Parameter(Mandatory)][string]$VhdPath, [Parameter(Mandatory)][string]$MountPath, [switch]$Initialize)
    # Already attached (a remount after the mount folder was lost) is fine: only the mount point is redone.
    $replayed = $false
    $existing = Get-DiskImage -ImagePath $VhdPath -ErrorAction SilentlyContinue
    if (-not ($existing -and $existing.Attached)) {
        try { Mount-DiskImage -ImagePath $VhdPath -StorageType VHDX -NoDriveLetter -Access ReadWrite -ErrorAction Stop | Out-Null }
        catch {
            Write-Host "      Mount-DiskImage failed ($($_.Exception.Message.Trim())); replaying the disk's log with diskpart."
            Invoke-TcDiskpart @(Get-TcLogReplayLines -Path $VhdPath)
            $replayed = $true
        }
    }
    $number = $null
    for ($attempt = 0; $attempt -lt 6; $attempt++) {
        $device = @(Get-DiskImage -ImagePath $VhdPath -ErrorAction Stop | Get-Disk -ErrorAction Stop)
        if ($device.Count -eq 1 -and $null -ne $device[0].Number) { $number = $device[0].Number; break }
        Start-Sleep -Milliseconds 500
    }
    if ($null -eq $number) {
        $free = Get-TcFreeBytes $VhdPath
        throw "No unique disk number after mounting $VhdPath. Host volume has $free free bytes. Check free space and storage events before retrying."
    }

    # Every clone of an image starts with the same MBR disk signature. Windows takes a second disk
    # with a duplicate signature offline ("signature collision"); bringing it online makes Windows
    # write a new signature, and that write lands in the clone's own differencing file. The image is
    # never written. MBR is used rather than GPT because GPT partition IDs would also collide, and
    # Windows has no supported way to change them.
    $disk = Get-Disk -Number $number
    if ($disk.IsOffline) { Set-Disk -Number $number -IsOffline $false -ErrorAction Stop }
    $disk = Get-Disk -Number $number
    if (-not $Initialize -and $disk.PartitionStyle -eq 'MBR') {
        $twin = @(Get-Disk | Where-Object { $_.Number -ne $number -and $_.PartitionStyle -eq 'MBR' -and $_.Signature -eq $disk.Signature })
        if ($twin.Count) { Set-Disk -Number $number -Signature (Get-Random -Minimum 1 -Maximum ([int]::MaxValue)) -ErrorAction Stop }
    }
    if ((Get-Disk -Number $number).IsReadOnly) { Set-Disk -Number $number -IsReadOnly $false -ErrorAction Stop }

    if ($Initialize) {
        Initialize-Disk -Number $number -PartitionStyle MBR -ErrorAction Stop
        $new = New-Partition -DiskNumber $number -UseMaximumSize -ErrorAction Stop
        Format-Volume -Partition $new -FileSystem NTFS -AllocationUnitSize 65536 -NewFileSystemLabel 'SqlThinClone' -Confirm:$false -ErrorAction Stop | Out-Null
    }

    # The one data partition is the largest on the disk (MBR reports it as type IFS).
    $part = @(Get-Partition -DiskNumber $number | Sort-Object Size -Descending) | Select-Object -First 1
    if (-not $part) { throw "No data partition found on $VhdPath." }
    if ($replayed -and [string]$part.DriveLetter -match '^[A-Z]$') {
        # Diskpart, unlike -NoDriveLetter, can assign a temporary drive letter.
        $letterPath = [string]$part.DriveLetter + ':\'
        Remove-PartitionAccessPath -DiskNumber $number -PartitionNumber $part.PartitionNumber -AccessPath $letterPath -ErrorAction Stop
    }
    New-Item -ItemType Directory -Path $MountPath -Force | Out-Null
    $wanted = $MountPath.TrimEnd('\') + '\'
    if (@($part.AccessPaths) -notcontains $wanted) {
        Add-PartitionAccessPath -DiskNumber $number -PartitionNumber $part.PartitionNumber -AccessPath $MountPath -ErrorAction Stop
    }
}

function Dismount-TcVhd {
    param([Parameter(Mandatory)][string]$VhdPath, [Parameter(Mandatory)][string]$MountPath)
    $image = if (Test-Path -LiteralPath $VhdPath) { Get-DiskImage -ImagePath $VhdPath -ErrorAction Stop }
    if ($image -and $image.Attached) {
        $number = ($image | Get-Disk).Number
        $wanted = $MountPath.TrimEnd('\') + '\'
        $parts = @(Get-Partition -DiskNumber $number -ErrorAction Stop | Where-Object { @($_.AccessPaths) -contains $wanted })
        foreach ($p in $parts) {
            Remove-PartitionAccessPath -DiskNumber $number -PartitionNumber $p.PartitionNumber -AccessPath $MountPath -ErrorAction Stop
        }
        Dismount-DiskImage -ImagePath $VhdPath -ErrorAction Stop | Out-Null
    }
    if (Test-Path -LiteralPath $MountPath) {
        if (@(Get-ChildItem -LiteralPath $MountPath -Force).Count -eq 0) { Remove-Item -LiteralPath $MountPath -Force }
        else { Write-Warning "Left $MountPath in place because it is not empty." }
    }
}

function Grant-TcAccess {
    # Grants each account full control of a file, or of a folder and everything in it.
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string[]]$Accounts)
    $icaclsArgs = [Collections.Generic.List[string]]::new()
    $icaclsArgs.Add($Path)
    $isFolder = Test-Path -LiteralPath $Path -PathType Container
    foreach ($a in $Accounts) {
        $icaclsArgs.Add('/grant')
        $icaclsArgs.Add($(if ($isFolder) { "${a}:(OI)(CI)F" } else { "${a}:F" }))
    }
    # /T also reaches existing files: SQL Server resets a database file's permissions to the
    # detaching login on detach, so inherited folder permissions alone would not reach them.
    if ($isFolder) { $icaclsArgs.Add('/T') }
    $out = & icacls.exe $icaclsArgs.ToArray() 2>&1
    if ($LASTEXITCODE -ne 0) { throw "icacls failed (exit $LASTEXITCODE): $($out -join ' ')" }
}

function Format-TcGrant {
    param([string]$Path, [string[]]$Accounts)
    'icacls "{0}" {1}' -f $Path, (($Accounts | ForEach-Object { "/grant `"${_}:F`"" }) -join ' ')
}

#endregion

#region SQL Server ------------------------------------------------------------------------------

function Invoke-TcSql {
    param(
        [Parameter(Mandatory)][string]$SqlInstance,
        [Parameter(Mandatory)][string]$Query,
        [string]$Database = 'master',
        [switch]$NonQuery
    )
    $builder = New-Object System.Data.SqlClient.SqlConnectionStringBuilder
    $builder['Data Source'] = $SqlInstance
    $builder['Initial Catalog'] = $Database
    $builder['Integrated Security'] = $true
    $builder['Application Name'] = 'SqlThinClone'
    $conn = New-Object System.Data.SqlClient.SqlConnection $builder.ConnectionString
    try {
        $conn.Open()
        $cmd = $conn.CreateCommand()
        $cmd.CommandText = $Query
        $cmd.CommandTimeout = 0
        if ($NonQuery) { [void]$cmd.ExecuteNonQuery(); return }
        $table = New-Object System.Data.DataTable
        $reader = $cmd.ExecuteReader()
        try { $table.Load($reader) } finally { $reader.Dispose() }
        foreach ($row in $table.Rows) { $row }
    }
    finally { $conn.Dispose() }
}

function Invoke-TcSqlScript {
    param([string]$SqlInstance, [string]$Database, [string]$Path)
    foreach ($batch in (Split-TcSqlBatches (Get-Content -LiteralPath $Path -Raw))) {
        Invoke-TcSql -SqlInstance $SqlInstance -Database $Database -Query $batch -NonQuery
    }
}

function Assert-TcLocalInstance {
    # Disks are mounted on this machine, so the instance must run here too.
    param([Parameter(Mandatory)][string]$SqlInstance)
    $row = @(Invoke-TcSql -SqlInstance $SqlInstance -Query "SELECT CAST(SERVERPROPERTY('ComputerNamePhysicalNetBIOS') AS nvarchar(128)) AS HostName;")[0]
    if ([string]$row.HostName -ne $env:COMPUTERNAME) {
        throw "$SqlInstance runs on $($row.HostName), not on this machine ($env:COMPUTERNAME). Run SqlThinClone on the SQL Server host."
    }
}

function Test-TcDatabaseExists {
    param([string]$SqlInstance, [string]$Database)
    $row = @(Invoke-TcSql -SqlInstance $SqlInstance -Query "SELECT DB_ID($(ConvertTo-TcSqlString $Database)) AS Id;")[0]
    return ($row.Id -isnot [DBNull])
}

function ConvertTo-TcServiceSidName {
    # 'SQL Server (MSSQLSERVER)' -> 'NT SERVICE\MSSQLSERVER'; 'SQL Server (DEV)' -> 'NT SERVICE\MSSQL$DEV'.
    param([Parameter(Mandatory)][string]$ServiceName)
    if ($ServiceName -notmatch '\(([^)]+)\)\s*$') { throw "Cannot read the instance name from service '$ServiceName'." }
    $instance = $Matches[1]
    if ($instance -eq 'MSSQLSERVER') { 'NT SERVICE\MSSQLSERVER' } else { 'NT SERVICE\MSSQL$' + $instance }
}

function Get-TcServiceIdentities {
    # The accounts that must reach the database files: the service's logon account and its
    # per-service SID. SQL Server setup grants the data folders to the SID, and a virtual disk
    # takes its device permissions from the .vhdx file, so both are granted on the file and folder.
    param([Parameter(Mandatory)][string]$SqlInstance)
    $row = @(Invoke-TcSql -SqlInstance $SqlInstance -Query "SELECT TOP (1) servicename, service_account FROM sys.dm_server_services WHERE servicename LIKE N'SQL Server (%';")[0]
    @([string]$row.service_account, (ConvertTo-TcServiceSidName ([string]$row.servicename))) | Select-Object -Unique
}

function Get-TcOrphanedUsers {
    param([string]$SqlInstance, [string]$Database)
    $query = @'
SELECT dp.name
FROM sys.database_principals AS dp
LEFT JOIN sys.server_principals AS sp ON sp.sid = dp.sid
WHERE dp.type IN ('S', 'U', 'G')
  AND dp.authentication_type_desc IN ('INSTANCE', 'WINDOWS')
  AND dp.principal_id > 4
  AND sp.sid IS NULL;
'@
    @(Invoke-TcSql -SqlInstance $SqlInstance -Database $Database -Query $query) | ForEach-Object { [string]$_.name }
}

#endregion

#region Catalog ---------------------------------------------------------------------------------

# Always acquire the host lock before the library lock. The open handle is
# the lock, so an interrupted process never leaves a stale lock to delete.
function Enter-TcLock {
    param([string]$Folder, [int]$TimeoutMs = 30000)
    $path = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath((Join-Path $Folder '.sqlthinclone.lock'))
    if (-not (Test-Path -LiteralPath $Folder -PathType Container -ErrorAction Stop)) { throw "Lock folder unavailable: $Folder" }
    $timer = [Diagnostics.Stopwatch]::StartNew()
    while ($true) {
        try { return [IO.File]::Open($path, 'OpenOrCreate', 'ReadWrite', 'None') }
        catch [IO.IOException] {
            if ($timer.ElapsedMilliseconds -ge $TimeoutMs) { throw "Cannot acquire $path. $($_.Exception.Message)" }
            Start-Sleep -Milliseconds 100
        }
    }
}

function Read-TcCatalog {
    param([Parameter(Mandatory)][string]$Root)
    $ErrorActionPreference = 'Stop'
    $path = Join-Path $Root 'catalog.json'
    if (-not (Test-Path -LiteralPath $path)) {
        if (Test-Path -LiteralPath "$path.bak") { throw "Missing $path. Reconcile the backup before continuing." }
        return [pscustomobject]@{ Images = @(); Clones = @() }
    }
    $raw = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
    if (-not $raw -or $raw.Images -isnot [array] -or $raw.Clones -isnot [array] -or
        ($raw.PSObject.Properties['SchemaVersion'] -and $raw.SchemaVersion -ne 1)) {
        throw "Invalid or unsupported catalog: $path"
    }
    foreach ($section in 'Images','Clones') {
        $seen = @{}
        foreach ($row in $raw.$section) {
            Assert-TcName $row.Name 'Catalog name'
            if ($seen.ContainsKey($row.Name)) { throw "Duplicate $section entry in $path" }
            $seen[$row.Name] = $true
            if ($section -eq 'Clones') {
                Assert-TcName $row.Image 'Parent name'
                $state = Get-TcProp $row 'State'
                if ($state -and $state -notin 'Reserved','Ready','Removing') { throw "Unknown clone state in $path" }
                $parent = Get-TcProp $row 'ParentPath'
                $lib = Get-TcProp $row 'Library'
                if ($parent) {
                    # Never probe a lost UNC share while the watcher reads its catalog.
                    $expected = if ($lib) { "$($lib.TrimEnd('\','/'))\$($row.Image).vhdx" } else { (Get-TcPaths $Root $row.Image Image).Vhd }
                    if ($expected.Replace('\','/') -ne $parent.Replace('\','/')) { throw "Parent path mismatch in $path" }
                }
            }
        }
    }
    $raw
}

function Save-TcCatalog {
    param([Parameter(Mandatory)]$Catalog, [Parameter(Mandatory)][string]$Root)
    $ErrorActionPreference = 'Stop'
    if (-not (Test-Path -LiteralPath $Root)) { New-Item -ItemType Directory -Path $Root | Out-Null }
    $data = [pscustomobject]@{ SchemaVersion = 1; Images = @($Catalog.Images); Clones = @($Catalog.Clones) }
    Write-TcJsonFile $data (Join-Path $Root 'catalog.json') -Backup
}

function Assert-TcClonePaths {
    param($Clone, $Root)
    Assert-TcName $Clone.Name 'Clone name'
    $paths = Get-TcPaths $Root $Clone.Name Clone
    $owner = Get-TcProp $Clone 'HostName'
    if (($owner -and $owner -ne $env:COMPUTERNAME) -or $Clone.Database -ne $Clone.Name -or
        $Clone.VhdPath -ne $paths.Vhd -or $Clone.MountPath -ne $paths.Mount) {
        throw "Clone $($Clone.Name) does not match the host, database or expected disk paths."
    }
}

function Assert-TcDatabaseFiles {
    param($Clone, [switch]$AllowMissing, [string]$Folder)
    $db = ConvertTo-TcSqlString $Clone.Database
    $rows = @(Invoke-TcSql -SqlInstance $Clone.SqlInstance -Query "SELECT f.physical_name FROM sys.databases d LEFT JOIN sys.master_files f ON d.database_id=f.database_id WHERE d.name=$db;")
    if (-not $rows.Count) {
        if ($AllowMissing) { return }
        throw "Cannot verify database $($Clone.Database)."
    }
    if (-not $Folder) { $Folder = Join-Path $Clone.MountPath 'db' }
    $names = @(Get-TcProp $Clone 'FileNames' | Where-Object { $_ })
    foreach ($row in $rows) {
        $path = [string]$row.physical_name
        if ([IO.Path]::GetDirectoryName($path) -ne $folder -or
            ($names.Count -and $names -notcontains [IO.Path]::GetFileName($path))) {
            throw "Refusing to change $($Clone.Database). Unexpected database file '$path'."
        }
    }
    if ($names.Count -and $rows.Count -ne $names.Count) { throw 'Unexpected database file count.' }
}

function Assert-TcMount {
    param($Clone)
    $disk = Get-DiskImage -ImagePath $Clone.VhdPath -ErrorAction Stop | Get-Disk -ErrorAction Stop
    $wanted = $Clone.MountPath.TrimEnd('\') + '\'
    $parts = @(Get-Partition -DiskNumber $disk.Number -ErrorAction Stop | Where-Object { @($_.AccessPaths) -contains $wanted })
    if ($parts.Count -ne 1) { throw "Cannot verify the mount for $($Clone.VhdPath)." }
}

function Write-TcJsonFile {
    param([Parameter(Mandatory)]$Object, [Parameter(Mandatory)][string]$Path, [switch]$Backup)
    $ErrorActionPreference = 'Stop'
    $dest = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    $tmp = "$dest.$([guid]::NewGuid()).tmp"
    try {
        $Object | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $tmp -Encoding UTF8
        if ($Backup -and [IO.File]::Exists($dest)) {
            [IO.File]::Replace($tmp, $dest, "$dest.bak")
        }
        else { [IO.File]::Move($tmp, $dest) }
    }
    finally { if ([IO.File]::Exists($tmp)) { [IO.File]::Delete($tmp) } }
}

function Get-TcProp {
    # Reads a property that older catalog records may not have (StrictMode would throw).
    param($Object, [string]$Name)
    if ($null -ne $Object -and $Object.PSObject.Properties[$Name]) { $Object.$Name } else { $null }
}

#endregion

#region Shared image library --------------------------------------------------------------------
# A library is a folder, normally on a file share, that clone hosts read images from:
#   <Library>\<Image>.vhdx          read-only image, the parent of every clone on every host
#   <Library>\<Image>.json          manifest: the image record (file layout, where it was built)
#   <Library>\<Image>.clones\       one marker per clone, <HOST>.<clone>.json, so any host can
#                                   see every dependant and an image in use is never deleted

function Get-TcLibraryPaths {
    param([Parameter(Mandatory)][string]$Library, [Parameter(Mandatory)][string]$Name)
    $lib = $Library.TrimEnd('\', '/')
    [pscustomobject]@{
        Library      = $lib
        Vhd          = Join-Path $lib "$Name.vhdx"
        Manifest     = Join-Path $lib "$Name.json"
        ClonesFolder = Join-Path $lib "$Name.clones"
    }
}

function Get-TcMarkerPath {
    param([string]$Library, [string]$ImageName, [string]$HostName, [string]$CloneName)
    Join-Path (Get-TcLibraryPaths $Library $ImageName).ClonesFolder ('{0}.{1}.json' -f $HostName.ToUpperInvariant(), $CloneName)
}

function Read-TcLibraryImage {
    param([Parameter(Mandatory)][string]$Library, [Parameter(Mandatory)][string]$Name)
    $p = Get-TcLibraryPaths $Library $Name
    if (-not (Test-Path -LiteralPath $p.Manifest)) { throw "No image named '$Name' in library $($p.Library) (expected $($p.Manifest))." }
    Get-Content -LiteralPath $p.Manifest -Raw | ConvertFrom-Json
}

function Test-TcLibraryImageManifest {
    # True when a library *.json file is a SqlThinClone image manifest. Shared folders often
    # contain unrelated JSON; listing must skip those without throwing. A valid manifest has
    # a matching image Name and a Files layout, which is what Publish-SqlThinCloneImage writes.
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$ManifestPath
    )
    if (-not (Test-TcName $Name)) { return $false }
    if (-not (Test-Path -LiteralPath $ManifestPath -PathType Leaf)) { return $false }
    try {
        $raw = Get-Content -LiteralPath $ManifestPath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
    }
    catch { return $false }
    if (-not $raw) { return $false }
    $manifestName = [string](Get-TcProp $raw 'Name')
    if (-not $manifestName -or $manifestName -ne $Name) { return $false }
    $filesProp = Get-TcProp $raw 'Files'
    if ($null -eq $filesProp) { return $false }
    $files = @($filesProp)
    if (-not $files.Count) { return $false }
    foreach ($f in $files) {
        if (-not $f -or -not (Get-TcProp $f 'FileName')) { return $false }
    }
    return $true
}

function Get-TcLibraryClones {
    param([Parameter(Mandatory)][string]$Library, [Parameter(Mandatory)][string]$Name)
    $folder = (Get-TcLibraryPaths $Library $Name).ClonesFolder
    if (-not (Test-Path -LiteralPath $folder)) { return }
    foreach ($f in @(Get-ChildItem -LiteralPath $folder -Filter '*.json' -File -Force -ErrorAction Stop)) {
        $record = Get-Content -LiteralPath $f.FullName -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        if (-not $record -or -not $record.Name -or -not $record.HostName) { throw "Invalid marker: $($f.FullName)" }
        $record
    }
}

function Copy-TcLargeFile {
    # robocopy /J uses unbuffered I/O, which suits a multi-gigabyte file going to a share.
    param([Parameter(Mandatory)][string]$Source, [Parameter(Mandatory)][string]$DestinationFolder)
    $out = & robocopy.exe (Split-Path -Parent $Source) $DestinationFolder (Split-Path -Leaf $Source) /J /NP /NJH /NJS /R:2 /W:5 2>&1
    if ($LASTEXITCODE -ge 8) { throw "robocopy failed (exit $LASTEXITCODE): $($out -join ' ')" }
}

#endregion

#region Plan runner -----------------------------------------------------------------------------

function New-TcStep {
    param([string]$Action, [string]$Detail, [scriptblock]$Run)
    [pscustomobject]@{ Action = $Action; Detail = $Detail; Run = $Run }
}

function Invoke-TcPlan {
    # Steps run in the caller's scope, so their script blocks see the caller's variables.
    # Local names are prefixed to avoid hiding them.
    param([object[]]$TcSteps, [switch]$TcExecute, [string]$TcTitle)
    $ErrorActionPreference = 'Stop'
    Write-Host ''
    Write-Host $TcTitle -ForegroundColor Cyan
    if (-not $TcExecute) {
        Write-Host 'DRY RUN: nothing will be changed. Review the steps, then run again with -Execute.' -ForegroundColor Yellow
    }
    $tcIndex = 0
    foreach ($tcStep in $TcSteps) {
        $tcIndex++
        Write-Host ('[{0}/{1}] {2}' -f $tcIndex, $TcSteps.Count, $tcStep.Action)
        if ($tcStep.Detail) { Write-Host ('      ' + $tcStep.Detail) -ForegroundColor DarkGray }
        if ($TcExecute) {
            try { & $tcStep.Run }
            catch {
                throw "Step $tcIndex ($($tcStep.Action)) failed: $($_.Exception.Message) Steps before it completed; see 'Recovering from a failed run' in the README."
            }
        }
    }
    if ($TcExecute) { Write-Host 'Done.' -ForegroundColor Green }
}

#endregion

#region Public commands -------------------------------------------------------------------------

function Get-TcEmptyDatabaseSql {
    # Only new files can enter the masked image. Preserve the names expected by attach.
    param([string]$Database, [object[]]$Layout, [string]$DbFolder, [string]$Collation)
    if ($Collation -notmatch '^[A-Za-z0-9_]+$') { throw 'Invalid staging collation.' }
    $file = { param($f)
        '(NAME = {0}, FILENAME = {1})' -f (ConvertTo-TcSqlString $f.LogicalName), (ConvertTo-TcSqlString (Join-Path $DbFolder $f.FileName))
    }
    $data = @($Layout | Where-Object Type -eq D | Sort-Object FileId | ForEach-Object { & $file $_ })
    $logs = @($Layout | Where-Object Type -eq L | Sort-Object FileId | ForEach-Object { & $file $_ })
    if (!$data.Count -or !$logs.Count) { throw 'Missing data or log file in the backup.' }
    'CREATE DATABASE {0} ON PRIMARY {1} LOG ON {2} COLLATE {3};' -f (ConvertTo-TcQuotedName $Database), ($data -join ', '), ($logs -join ', '), $Collation
}

function Invoke-TcPackage {
    param([string]$Tool, [ValidateSet('Export','Import')][string]$Action, [string]$Instance, [string]$Database, [string]$File)
    # Integrated authentication to the instance checked by Assert-TcLocalInstance.
    $builder = New-Object System.Data.SqlClient.SqlConnectionStringBuilder
    $builder['Data Source'] = $Instance
    $builder['Initial Catalog'] = $Database
    $builder['Integrated Security'] = $true
    $builder['Encrypt'] = $true
    $builder['TrustServerCertificate'] = $true
    $options = if ($Action -eq 'Export') {
        "/SourceConnectionString:$($builder.ConnectionString)", "/TargetFile:$File", '/p:VerifyExtraction=True'
    } else {
        "/TargetConnectionString:$($builder.ConnectionString)", "/SourceFile:$File"
    }
    $output = & $Tool "/Action:$Action" @options 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "SqlPackage $Action failed (exit $LASTEXITCODE). No physical fallback. $($output | Select-Object -Last 4)"
    }
}

function Get-TcTableCounts {
    param([string]$Instance, [string]$Database)
    $sql = 'SELECT QUOTENAME(SCHEMA_NAME(t.schema_id))+N''.''+QUOTENAME(t.name) AS TableName, SUM(p.rows) AS N
            FROM sys.tables t JOIN sys.partitions p ON p.object_id=t.object_id
            WHERE t.is_ms_shipped=0 AND p.index_id IN (0,1) GROUP BY t.schema_id,t.name;'
    foreach ($row in (Invoke-TcSql -SqlInstance $Instance -Database $Database -Query $sql)) {
        "$($row.TableName)=$($row.N)"
    }
}

function New-SqlThinCloneImage {
    <#
    .SYNOPSIS
        Builds a read-only image from a full backup. Clones are created from the image.
    .DESCRIPTION
        With -PostRestoreScript (for example a masking script from New-SqlThinCloneMaskScript), the backup is
        restored outside the image. SqlPackage transfers the resulting schema and rows into fresh files.
        Review rules and validate BACPAC compatibility before distribution.
    .PARAMETER SqlPackagePath
        Trusted SqlPackage executable for builds with -PostRestoreScript. Defaults to SqlPackage.exe on PATH.
    .PARAMETER CloneOperator
        Optional trusted DOMAIN\account with an existing Windows login on the builder and clone instance.
        Make it owner of the restored image database before detach. After detach, grant it permission
        to modify each database file and its ACL inside the new image. Rebuild existing images
        to use this option. This does not change share permissions or permissions on the parent VHDX.
    .EXAMPLE
        New-SqlThinCloneImage -Name AW -SqlInstance . -BackupPath D:\Backups\AdventureWorks.bak
        Dry run: prints every step, the T-SQL and the diskpart command. Add -Execute to run them.
    .EXAMPLE
        New-SqlThinCloneImage -Name AWMasked -SqlInstance . -BackupPath D:\Backups\AdventureWorks.bak -PostRestoreScript .\mask-aw.sql -Execute
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$SqlInstance,
        [Parameter(Mandatory)][string]$BackupPath,
        [string]$Root = $script:DefaultRoot,
        [int]$MaximumSizeGB = 0,
        [string]$PostRestoreScript,
        [switch]$Execute,
        [ValidatePattern('^[^\\/]+\\[^\\/]+$')][string]$CloneOperator,
        [string]$SqlPackagePath = 'SqlPackage.exe'
    )
    $ErrorActionPreference = 'Stop'
    # Image creation writes only to the local root catalog. Publishing to a shared library is a
    # separate command and takes the library lock there, so this function never needs $libraryLock.
    $rootLock = $null
    try {
        if ($Execute) {
            if (-not (Test-Path -LiteralPath $Root)) { [void](New-Item -ItemType Directory -Path $Root -Force) }
            $rootLock = Enter-TcLock $Root
        }
        Assert-TcName $Name 'Image name'
        $catalog = Read-TcCatalog $Root
        if (@($catalog.Images | Where-Object Name -eq $Name).Count) { throw "An image named '$Name' is already in $Root." }
        $paths = Get-TcPaths -Root $Root -Name $Name -Kind Image
        if (Test-Path -LiteralPath $paths.Vhd) { throw "$($paths.Vhd) already exists." }
        if ($PostRestoreScript -and -not (Test-Path -LiteralPath $PostRestoreScript)) { throw "Post-restore script not found: $PostRestoreScript" }

        Assert-TcLocalInstance $SqlInstance
        if ($CloneOperator) {
            $sid = ([Security.Principal.NTAccount]::new($CloneOperator)).Translate([Security.Principal.SecurityIdentifier])
            $operatorSid = $sid.Value
            $bytes = [byte[]]::new($sid.BinaryLength)
            $sid.GetBinaryForm($bytes, 0)
            $hex = [BitConverter]::ToString($bytes).Replace('-', '')
            $loginSql = "SELECT 1 FROM sys.server_principals WHERE type = 'U' AND sid = 0x$hex AND name = $(ConvertTo-TcSqlString $CloneOperator);"
            if (-not (Invoke-TcSql -SqlInstance $SqlInstance -Query $loginSql)) {
                throw "Clone operator $CloneOperator needs a matching Windows login on $SqlInstance."
            }
        }
        $imageDb = "__thinclone_image_$Name"
        if (Test-TcDatabaseExists $SqlInstance $imageDb) { throw "Database $imageDb already exists on $SqlInstance." }
        $stageDb = "__thinclone_stage_$Name"
        $stageFolder = Join-Path (Join-Path $Root 'staging') $Name
        $package = Join-Path $stageFolder "$Name.bacpac"
        $stageInfo = @{}
        if ($PostRestoreScript) {
            if ($Execute) {
                $tool = Get-Command -Name $SqlPackagePath -CommandType Application -ErrorAction SilentlyContinue
                if (@($tool | Where-Object { $_ }).Count -ne 1) { throw 'Specify the full path of one trusted SqlPackage executable with -SqlPackagePath.' }
                $SqlPackagePath = $tool.Source
            }
            if (Test-TcDatabaseExists $SqlInstance $stageDb) { throw "Database $stageDb already exists on $SqlInstance (left by an earlier failed run?). Drop it first." }
            if (Test-Path -LiteralPath $stageFolder) { throw "$stageFolder already exists (left by an earlier failed run?). Delete it first." }
        }

        $layout = @(ConvertTo-TcFileLayout @(Invoke-TcSql -SqlInstance $SqlInstance -Query "RESTORE FILELISTONLY FROM DISK = $(ConvertTo-TcSqlString $BackupPath);"))
        $maxMB = Get-TcImageMaximumMB -Layout $layout -MaximumSizeGB $MaximumSizeGB
        Assert-TcImageSize $layout $maxMB
        if ($Execute) {
            $budget = [long](($layout | Measure-Object -Property SizeBytes -Sum).Sum) + 64MB
            Assert-TcCapacity $paths.VhdFolder $budget
            if ($PostRestoreScript) { Assert-TcCapacity $stageFolder $budget }
        }
        if ($maxMB -gt 2096128) { throw "The image would need $maxMB MB, over the 2 TB limit of an MBR disk. Pass a smaller -MaximumSizeGB, or use a smaller database for this version." }
        $diskpart = New-TcDiskpartLine -Kind Base -Path $paths.Vhd -MaximumMB $maxMB
        $restoreSql = Get-TcRestoreSql -Database $imageDb -BackupPath $BackupPath -Layout $layout -DbFolder $paths.DbFolder
        $detachSql = Get-TcDetachSql $imageDb
        $accounts = @(Get-TcServiceIdentities $SqlInstance)
        $record = [pscustomobject]@{
            Name              = $Name
            VhdPath           = $paths.Vhd
            SourceBackup      = $BackupPath
            BuiltOn           = $SqlInstance
            MaximumMB         = $maxMB
            PostRestoreScript = $PostRestoreScript
            CreatedUtc        = (Get-Date).ToUniversalTime().ToString('o')
            Files             = $layout
        }

        $steps = @()
        if ($PostRestoreScript) {
            $stageRestoreSql = Get-TcRestoreSql -Database $stageDb -BackupPath $BackupPath -Layout $layout -DbFolder $stageFolder
            $stageDropSql = 'IF DB_ID({0}) IS NOT NULL BEGIN ALTER DATABASE {1} SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE {1}; END;' -f (ConvertTo-TcSqlString $stageDb), (ConvertTo-TcQuotedName $stageDb)
            $steps += @(
                New-TcStep "Create a staging folder outside the image and grant $($accounts -join ' and ') full control" (Format-TcGrant $stageFolder $accounts) {
                    New-Item -ItemType Directory -Path $stageFolder -Force | Out-Null
                    Grant-TcAccess -Path $stageFolder -Accounts $accounts
                }
                New-TcStep 'Restore the backup to a staging database' $stageRestoreSql {
                    Invoke-TcSql -SqlInstance $SqlInstance -Query $stageRestoreSql -NonQuery
                }
                New-TcStep 'Run the post-restore script on the staging database (masking or clean-up)' "Script: $PostRestoreScript" {
                    Invoke-TcSqlScript -SqlInstance $SqlInstance -Database $stageDb -Path $PostRestoreScript
                }
                New-TcStep 'Export only schema and current rows using SqlPackage' "$stageDb -> $package" {
                    $stageInfo.Collation = (Invoke-TcSql -SqlInstance $SqlInstance -Database $stageDb -Query "SELECT DATABASEPROPERTYEX(DB_NAME(), 'Collation') AS Collation").Collation
                    $stageInfo.Counts = @(Get-TcTableCounts $SqlInstance $stageDb)
                    Invoke-TcPackage $SqlPackagePath Export $SqlInstance $stageDb $package
                }
                New-TcStep 'Drop the staging database' $stageDropSql {
                    Assert-TcDatabaseFiles ([pscustomobject]@{ Database=$stageDb; SqlInstance=$SqlInstance; FileNames=@($layout.FileName) }) -Folder $stageFolder
                    Invoke-TcSql -SqlInstance $SqlInstance -Query $stageDropSql -NonQuery
                }
            )
        }
        $steps += @(
            New-TcStep "Create the image disk ($maxMB MB maximum, expandable)" "diskpart: $diskpart" {
                New-Item -ItemType Directory -Path $paths.VhdFolder -Force | Out-Null
                Invoke-TcDiskpart @($diskpart)
            }
            New-TcStep "Grant $($accounts -join ' and ') access to the disk file (a mounted disk takes its permissions from it)" (Format-TcGrant $paths.Vhd $accounts) {
                Grant-TcAccess -Path $paths.Vhd -Accounts $accounts
            }
            New-TcStep 'Mount, partition and format it (MBR, NTFS, 64 KB clusters)' "Mount point: $($paths.Mount)" {
                Mount-TcVhd -VhdPath $paths.Vhd -MountPath $paths.Mount -Initialize
            }
            New-TcStep "Create the database folder and grant $($accounts -join ' and ') full control" (Format-TcGrant $paths.DbFolder $accounts) {
                New-Item -ItemType Directory -Path $paths.DbFolder -Force | Out-Null
                Grant-TcAccess -Path $paths.DbFolder -Accounts $accounts
            }
        )
        if ($PostRestoreScript) {
            $steps += New-TcStep 'Import logical data into an empty image and verify table counts' "$package -> $imageDb" {
                $create = Get-TcEmptyDatabaseSql $imageDb $layout $paths.DbFolder $stageInfo.Collation
                Invoke-TcSql -SqlInstance $SqlInstance -Query $create -NonQuery
                Invoke-TcPackage $SqlPackagePath Import $SqlInstance $imageDb $package
                $actual = @(Get-TcTableCounts $SqlInstance $imageDb)
                if ($actual.Count -ne $stageInfo.Counts.Count -or ($actual.Count -and (Compare-Object $stageInfo.Counts $actual -CaseSensitive))) {
                    throw 'Table or row count mismatch after logical import.'
                }
            }
            $steps += New-TcStep 'Delete the staging folder and its package' $stageFolder {
                Remove-Item -LiteralPath $stageFolder -Recurse -Force
            }
        } else {
            $steps += New-TcStep 'Restore the backup into the image' $restoreSql {
                Invoke-TcSql -SqlInstance $SqlInstance -Query $restoreSql -NonQuery
            }
        }
        if ($CloneOperator) {
            # Attach can set master.owner_sid without changing the restored database's dbo SID.
            $ownerSql = 'ALTER AUTHORIZATION ON DATABASE::{0} TO {1};' -f (ConvertTo-TcQuotedName $imageDb), (ConvertTo-TcQuotedName $CloneOperator)
            $steps += New-TcStep "Set the restored image database owner to $CloneOperator" $ownerSql {
                Assert-TcMount ([pscustomobject]@{ VhdPath=$paths.Vhd; MountPath=$paths.Mount })
                Assert-TcDatabaseFiles ([pscustomobject]@{ Database=$imageDb; SqlInstance=$SqlInstance; MountPath=$paths.Mount; FileNames=@($layout.FileName) })
                Invoke-TcSql -SqlInstance $SqlInstance -Query $ownerSql -NonQuery
            }
        }
        $steps += @(
            New-TcStep 'Detach the image database' $detachSql {
                Assert-TcMount ([pscustomobject]@{ VhdPath=$paths.Vhd; MountPath=$paths.Mount })
                Assert-TcDatabaseFiles ([pscustomobject]@{ Database=$imageDb; SqlInstance=$SqlInstance; MountPath=$paths.Mount; FileNames=@($layout.FileName) })
                Invoke-TcSql -SqlInstance $SqlInstance -Query $detachSql -NonQuery
            }
        )
        if ($CloneOperator) {
            $steps += New-TcStep "Allow $CloneOperator to set access on detached database files" "Grant Modify and WRITE_DAC to $operatorSid inside the image" {
                Assert-TcMount ([pscustomobject]@{ VhdPath=$paths.Vhd; MountPath=$paths.Mount })
                foreach ($file in $layout) {
                    $target = Join-Path $paths.DbFolder $file.FileName
                    $out = & icacls.exe $target /grant "*${operatorSid}:(M,WDAC)" 2>&1
                    if ($LASTEXITCODE -ne 0) { throw "Could not grant clone operator access to $target. $out" }
                }
            }
        }
        $steps += @(
            New-TcStep 'Dismount the image disk' $paths.Vhd {
                Dismount-TcVhd -VhdPath $paths.Vhd -MountPath $paths.Mount
            }
            New-TcStep 'Mark the image file read-only, so nothing can change it under its clones' $paths.Vhd {
                Set-ItemProperty -LiteralPath $paths.Vhd -Name IsReadOnly -Value $true
            }
            New-TcStep 'Record the image in the catalog' (Join-Path $Root 'catalog.json') {
                $c = Read-TcCatalog $Root
                $c.Images = @($c.Images) + $record
                Save-TcCatalog $c $Root
            }
        )
        Invoke-TcPlan -TcSteps $steps -TcExecute:$Execute -TcTitle "New image '$Name' from $BackupPath"
    }
    finally {
        if ($rootLock) { $rootLock.Dispose() }
    }
}

function New-SqlThinClone {
    <#
    .SYNOPSIS
        Creates a writable clone of an image and attaches it as a database.
    .EXAMPLE
        New-SqlThinClone -Name dev_alice -ImageName AW -SqlInstance . -Execute
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$ImageName,
        [Parameter(Mandatory)][string]$SqlInstance,
        [string]$Root = $script:DefaultRoot,
        [string]$Library,
        [switch]$Execute
    )
    $ErrorActionPreference = 'Stop'
    $rootLock = $libraryLock = $null
    try {
        if ($Execute) {
            if (-not (Test-Path -LiteralPath $Root)) { [void](New-Item -ItemType Directory -Path $Root -Force) }
            $rootLock = Enter-TcLock $Root
            if ($Library) { $libraryLock = Enter-TcLock $Library }
        }
        Assert-TcName $Name 'Clone name'
        Assert-TcName $ImageName 'Image name'
        $catalog = Read-TcCatalog $Root
        if ($Library) {
            $image = Read-TcLibraryImage $Library $ImageName
            $parentPath = (Get-TcLibraryPaths $Library $ImageName).Vhd
            $marker = Get-TcMarkerPath $Library $ImageName $env:COMPUTERNAME $Name
            if (Test-Path -LiteralPath $marker) { throw "The library already has a marker for $Name on this host: $marker" }
        }
        else {
            $image = @($catalog.Images | Where-Object Name -eq $ImageName) | Select-Object -First 1
            if (-not $image) { throw "No image named '$ImageName' in $Root. Run Get-SqlThinClone to list images, or pass -Library for a shared image." }
            $parentPath = $image.VhdPath
        }
        if (@($catalog.Clones | Where-Object Name -eq $Name).Count) { throw "A clone named '$Name' is already in $Root." }
        if (-not (Test-Path -LiteralPath $parentPath)) { throw "The image file is missing or unreachable: $parentPath" }
        $paths = Get-TcPaths -Root $Root -Name $Name -Kind Clone
        if (Test-Path -LiteralPath $paths.Vhd) { throw "$($paths.Vhd) already exists." }

        Assert-TcLocalInstance $SqlInstance
        if (Test-TcDatabaseExists $SqlInstance $Name) { throw "Database $Name already exists on $SqlInstance." }

        $layout = @($image.Files)
        # Reject a full volume before creating a reservation or shared marker.
        if ($Execute) { Assert-TcCapacity $paths.VhdFolder }
        $diskpart = New-TcDiskpartLine -Kind Child -Path $paths.Vhd -ParentPath $parentPath
        $attachSql = Get-TcAttachSql -Database $Name -Layout $layout -DbFolder $paths.DbFolder
        $accounts = @(Get-TcServiceIdentities $SqlInstance)
        $record = [pscustomobject]@{
            State       = 'Reserved'
            Reservation = [guid]::NewGuid().ToString()
            FileNames   = @($layout.FileName)
            Name        = $Name
            Image       = $ImageName
            Library     = $(if ($Library) { (Get-TcLibraryPaths $Library $ImageName).Library } else { $null })
            ParentPath  = $parentPath
            VhdPath     = $paths.Vhd
            MountPath   = $paths.Mount
            SqlInstance = $SqlInstance
            Database    = $Name
            HostName    = $env:COMPUTERNAME
            CreatedBy   = "$env:USERDOMAIN\$env:USERNAME"
            CreatedUtc  = (Get-Date).ToUniversalTime().ToString('o')
        }

        $steps = @(
            New-TcStep 'Reserve the clone in the catalog' (Join-Path $Root 'catalog.json') {
                $catalog.Clones = @($catalog.Clones) + $record
                Save-TcCatalog $catalog $Root
            }
        )
        if ($Library) {
            $steps += New-TcStep 'Reserve the shared parent before creating the disk' $marker {
                New-Item -ItemType Directory -Path (Split-Path -Parent $marker) -Force | Out-Null
                Write-TcJsonFile -Object $record -Path $marker
            }
        }
        $steps += @(
            New-TcStep 'Create the differencing disk (stores only what this clone changes)' "diskpart: $diskpart" {
                New-Item -ItemType Directory -Path $paths.VhdFolder -Force | Out-Null
                Invoke-TcDiskpart @($diskpart)
            }
            New-TcStep "Grant $($accounts -join ' and ') access to the disk file (a mounted disk takes its permissions from it)" (Format-TcGrant $paths.Vhd $accounts) {
                Grant-TcAccess -Path $paths.Vhd -Accounts $accounts
            }
            New-TcStep 'Mount it' "Mount point: $($paths.Mount)" {
                Mount-TcVhd -VhdPath $paths.Vhd -MountPath $paths.Mount
            }
            New-TcStep "Grant $($accounts -join ' and ') full control of the database folder" (Format-TcGrant $paths.DbFolder $accounts) {
                Grant-TcAccess -Path $paths.DbFolder -Accounts $accounts
            }
            New-TcStep 'Attach the database' $attachSql {
                Assert-TcMount $record
                Invoke-TcSql -SqlInstance $SqlInstance -Query $attachSql -NonQuery
            }
            New-TcStep 'Check for users with no matching login' '' {
                $orphans = @(Get-TcOrphanedUsers -SqlInstance $SqlInstance -Database $Name)
                if ($orphans.Count) { Write-Warning "Users with no matching login on ${SqlInstance}: $($orphans -join ', ')" }
            }
        )
        $steps += New-TcStep 'Mark the clone ready' (Join-Path $Root 'catalog.json') {
            Assert-TcDatabaseFiles $record
            $record.State = 'Ready'
            Save-TcCatalog $catalog $Root
        }
        $from = if ($Library) { "library image $parentPath" } else { "image '$ImageName'" }
        Invoke-TcPlan -TcSteps $steps -TcExecute:$Execute -TcTitle "New clone '$Name' of $from on $SqlInstance"
    }
    finally {
        if ($libraryLock) { $libraryLock.Dispose() }
        if ($rootLock) { $rootLock.Dispose() }
    }
}

function Get-SqlThinClone {
    <#
    .SYNOPSIS
        Lists images and clones, with each file's current size on disk.
    #>
    [CmdletBinding()]
    param([string]$Root = $script:DefaultRoot, [string]$Library)
    $size = { param($p) if (Test-Path -LiteralPath $p) { [math]::Round((Get-Item -LiteralPath $p).Length / 1MB, 1) } else { $null } }
    if ($Library) {
        # Images in a shared library, with every host's clones of each.
        foreach ($m in @(Get-ChildItem -LiteralPath $Library -Filter '*.json' -File -ErrorAction Stop)) {
            $name = [IO.Path]::GetFileNameWithoutExtension($m.Name)
            if (-not (Test-TcLibraryImageManifest -Name $name -ManifestPath $m.FullName)) { continue }
            $p = Get-TcLibraryPaths $Library $name
            $clones = @(Get-TcLibraryClones $Library $name)
            [pscustomobject]@{ Kind = 'Image'; Name = $name; Image = $null; Database = $null; SizeMB = (& $size $p.Vhd); Clones = $clones.Count; CreatedUtc = (Get-TcProp (Read-TcLibraryImage $Library $name) 'CreatedUtc'); Path = $p.Vhd }
            foreach ($c in $clones) {
                [pscustomobject]@{ Kind = 'Clone'; Name = "$($c.HostName)\$($c.Name)"; Image = $name; Database = $c.Database; SizeMB = $null; Clones = $null; CreatedUtc = $c.CreatedUtc; Path = $c.VhdPath }
            }
        }
        return
    }
    $catalog = Read-TcCatalog $Root
    foreach ($i in $catalog.Images) {
        $clones = @($catalog.Clones | Where-Object { $_.Image -eq $i.Name -and -not (Get-TcProp $_ 'Library') })
        [pscustomobject]@{ Kind = 'Image'; Name = $i.Name; Image = $null; Database = $null; SizeMB = (& $size $i.VhdPath); Clones = $clones.Count; CreatedUtc = $i.CreatedUtc; Path = $i.VhdPath }
    }
    foreach ($c in $catalog.Clones) {
        [pscustomobject]@{ Kind = 'Clone'; State = $(if (Get-TcProp $c 'State') { $c.State } else { 'Ready' }); Name = $c.Name; Image = $c.Image; Database = $c.Database; SizeMB = (& $size $c.VhdPath); Clones = $null; CreatedUtc = $c.CreatedUtc; Path = $c.VhdPath }
    }
}

function Repair-SqlThinClone {
    <#
    .SYNOPSIS
        Finish a reserved clone after a failure following successful attachment.
        Never creates or deletes a disk, or changes the SQL database.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Name, [string]$Root = $script:DefaultRoot, [switch]$Execute)
    $ErrorActionPreference = 'Stop'
    $rootLock = $libraryLock = $null
    try {
        if ($Execute) { $rootLock = Enter-TcLock $Root }
        $catalog = Read-TcCatalog $Root
        $clone = $catalog.Clones | Where-Object Name -eq $Name
        if ((Get-TcProp $clone 'State') -ne 'Reserved') { throw "No reserved clone named '$Name'." }
        Assert-TcClonePaths $clone $Root
        if ($clone.Library) {
            if ($Execute) { $libraryLock = Enter-TcLock $clone.Library }
            $marker = Get-TcMarkerPath $clone.Library $clone.Image $clone.HostName $Name
            $saved = Get-Content -LiteralPath $marker -Raw | ConvertFrom-Json
            if (-not $clone.Reservation -or $saved.Reservation -ne $clone.Reservation -or $saved.VhdPath -ne $clone.VhdPath) {
                throw "Cannot verify the library reservation for $Name."
            }
        }
        $layout = @(Get-TcCloneLayout $clone $catalog)
        if (-not (Test-Path -LiteralPath $clone.ParentPath -PathType Leaf) -or
            (Compare-Object $layout.FileName $clone.FileNames)) { throw 'Cannot verify the parent image.' }
        Assert-TcLocalInstance $clone.SqlInstance
        Assert-TcMount $clone
        Assert-TcDatabaseFiles $clone
        if ((Get-TcDatabaseState $clone.SqlInstance $Name) -ne 'ONLINE') { throw 'The database must be ONLINE.' }
        $step = New-TcStep 'Mark the verified clone ready in the local catalog' $Name {
            $clone.State = 'Ready'
            Save-TcCatalog $catalog $Root
        }
        Invoke-TcPlan -TcSteps @($step) -TcExecute:$Execute -TcTitle "Recover clone '$Name'"
    }
    finally {
        if ($libraryLock) { $libraryLock.Dispose() }
        if ($rootLock) { $rootLock.Dispose() }
    }
}

function Remove-SqlThinClone {
    <#
    .SYNOPSIS
        Detaches a clone's database, dismounts its disk and deletes its differencing file.
        The image and other clones are not touched.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Name,
        [string]$Root = $script:DefaultRoot,
        [switch]$Execute
    )
    $ErrorActionPreference = 'Stop'
    $rootLock = $libraryLock = $null
    try {
        if ($Execute) {
            if (-not (Test-Path -LiteralPath $Root)) { [void](New-Item -ItemType Directory -Path $Root -Force) }
            $rootLock = Enter-TcLock $Root
        }
        $catalog = Read-TcCatalog $Root
        $clone = @($catalog.Clones | Where-Object Name -eq $Name) | Select-Object -First 1
        if (-not $clone) { throw "No clone named '$Name' in $Root. Only clones in the catalog can be removed." }
        $clonesFolder = (Get-TcPaths -Root $Root -Name $Name -Kind Clone).VhdFolder
        if (-not (Test-TcUnderFolder -Path $clone.VhdPath -Folder $clonesFolder)) {
            throw "Refusing to delete $($clone.VhdPath): it is outside $clonesFolder."
        }
        Assert-TcClonePaths $clone $Root
        $library = Get-TcProp $clone 'Library'
        if ($Execute -and $library) { $libraryLock = Enter-TcLock $library }
        Assert-TcLocalInstance $clone.SqlInstance
        $detachSql = Get-TcDetachSql $clone.Database

        $steps = @(
            New-TcStep 'Verify database ownership and mark removal in progress' $clone.VhdPath {
                if (Test-TcDatabaseExists $clone.SqlInstance $clone.Database) {
                    Assert-TcDatabaseFiles $clone
                    Assert-TcMount $clone
                }
                $clone | Add-Member -NotePropertyName State -NotePropertyValue Removing -Force
                Save-TcCatalog $catalog $Root
            }
            New-TcStep "Detach database $($clone.Database) (open connections are rolled back)" $detachSql {
                Assert-TcDatabaseFiles $clone -AllowMissing
                Invoke-TcSql -SqlInstance $clone.SqlInstance -Query $detachSql -NonQuery
            }
            New-TcStep 'Dismount the clone disk' $clone.VhdPath {
                Dismount-TcVhd -VhdPath $clone.VhdPath -MountPath $clone.MountPath
            }
            New-TcStep 'Delete the differencing file' $clone.VhdPath {
                if (Test-Path -LiteralPath $clone.VhdPath) { Remove-Item -LiteralPath $clone.VhdPath -Force }
            }
        )
        if ($library) {
            $marker = Get-TcMarkerPath $library $clone.Image (Get-TcProp $clone 'HostName') $clone.Name
            $steps += New-TcStep 'Remove the clone''s marker from the library' $marker {
                if (Test-Path -LiteralPath $marker) {
                    $saved = Get-Content -LiteralPath $marker -Raw | ConvertFrom-Json
                    if ((Get-TcProp $saved 'Reservation') -ne (Get-TcProp $clone 'Reservation') -or $saved.VhdPath -ne $clone.VhdPath) {
                        throw "Marker belongs to another reservation: $marker"
                    }
                    Remove-Item -LiteralPath $marker -Force -ErrorAction Stop
                }
            }
        }
        $steps += @(
            New-TcStep 'Clear obsolete recovery flags' $Name {
                foreach ($kind in 'restart-needed','suspended') {
                    $flag = Get-TcStateFile $Root $kind $Name
                    if (Test-Path -LiteralPath $flag) { Remove-Item -LiteralPath $flag -Force }
                }
            }
            New-TcStep 'Remove the clone from the catalog' (Join-Path $Root 'catalog.json') {
                $c = Read-TcCatalog $Root
                $c.Clones = @($c.Clones | Where-Object Name -ne $Name)
                Save-TcCatalog $c $Root
            }
        )
        Invoke-TcPlan -TcSteps $steps -TcExecute:$Execute -TcTitle "Remove clone '$Name'"
    }
    finally {
        if ($libraryLock) { $libraryLock.Dispose() }
        if ($rootLock) { $rootLock.Dispose() }
    }
}

function Remove-SqlThinCloneImage {
    <#
    .SYNOPSIS
        Deletes an image. Refuses while any clone still depends on it.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Name,
        [string]$Root = $script:DefaultRoot,
        [string]$Library,
        [switch]$Execute
    )
    $ErrorActionPreference = 'Stop'
    $rootLock = $libraryLock = $null
    try {
        if ($Execute) {
            if ($Library) { $libraryLock = Enter-TcLock $Library }
            else { $rootLock = Enter-TcLock $Root }
        }
        if ($Library) {
            Assert-TcName $Name 'Image name'
            $p = Get-TcLibraryPaths $Library $Name
            [void](Read-TcLibraryImage $Library $Name)
            $dependants = @(Get-TcLibraryClones $Library $Name)
            if ($dependants.Count) {
                throw "Library image '$Name' still has $($dependants.Count) clone(s): $(($dependants | ForEach-Object { "$($_.HostName)\$($_.Name)" }) -join ', '). Remove them first; deleting the image would break them."
            }
            $steps = @(
                New-TcStep 'Clear the read-only flag and delete the library image file' $p.Vhd {
                    if (Test-Path -LiteralPath $p.Vhd) {
                        Set-ItemProperty -LiteralPath $p.Vhd -Name IsReadOnly -Value $false
                        Remove-Item -LiteralPath $p.Vhd -Force
                    }
                }
                New-TcStep 'Delete its manifest and empty marker folder' $p.Manifest {
                    Remove-Item -LiteralPath $p.Manifest -Force
                    if ((Test-Path -LiteralPath $p.ClonesFolder) -and @(Get-ChildItem -LiteralPath $p.ClonesFolder -Force).Count -eq 0) {
                        Remove-Item -LiteralPath $p.ClonesFolder -Force
                    }
                }
            )
            Invoke-TcPlan -TcSteps $steps -TcExecute:$Execute -TcTitle "Remove image '$Name' from library $($p.Library)"
            return
        }
        $catalog = Read-TcCatalog $Root
        $image = @($catalog.Images | Where-Object Name -eq $Name) | Select-Object -First 1
        if (-not $image) { throw "No image named '$Name' in $Root." }
        if ($image.VhdPath -ne (Get-TcPaths $Root $Name Image).Vhd) { throw 'Unexpected image path.' }
        $dependants = @($catalog.Clones | Where-Object { $_.Image -eq $Name -and -not (Get-TcProp $_ 'Library') })
        if ($dependants.Count) {
            throw "Image '$Name' still has $($dependants.Count) clone(s): $(($dependants.Name) -join ', '). Remove them first; deleting the image would break them."
        }
        $imagesFolder = (Get-TcPaths -Root $Root -Name $Name -Kind Image).VhdFolder
        if (-not (Test-TcUnderFolder -Path $image.VhdPath -Folder $imagesFolder)) {
            throw "Refusing to delete $($image.VhdPath): it is outside $imagesFolder."
        }

        $steps = @(
            New-TcStep 'Clear the read-only flag and delete the image file' $image.VhdPath {
                if (Test-Path -LiteralPath $image.VhdPath) {
                    Set-ItemProperty -LiteralPath $image.VhdPath -Name IsReadOnly -Value $false
                    Remove-Item -LiteralPath $image.VhdPath -Force
                }
            }
            New-TcStep 'Remove the image from the catalog' (Join-Path $Root 'catalog.json') {
                $c = Read-TcCatalog $Root
                $c.Images = @($c.Images | Where-Object Name -ne $Name)
                Save-TcCatalog $c $Root
            }
        )
        Invoke-TcPlan -TcSteps $steps -TcExecute:$Execute -TcTitle "Remove image '$Name'"
    }
    finally {
        if ($libraryLock) { $libraryLock.Dispose() }
        if ($rootLock) { $rootLock.Dispose() }
    }
}

function Publish-SqlThinCloneImage {
    <#
    .SYNOPSIS
        Copies a local image to a shared library, so SQL Server hosts anywhere can clone it.
    .DESCRIPTION
        Clone hosts read unchanged pages from the library over the network and write changes to
        their own local differencing disk. The local image is left in place; remove it with
        Remove-SqlThinCloneImage once the library copy is in use.
    .EXAMPLE
        Publish-SqlThinCloneImage -Name SO2013 -Root D:\SqlThinClone -Library \\files\SqlImages -Execute
        New-SqlThinClone -Name dev_bob -ImageName SO2013 -Library \\files\SqlImages -SqlInstance . -Execute
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$Library,
        [string]$Root = $script:DefaultRoot,
        [switch]$Execute
    )
    $ErrorActionPreference = 'Stop'
    $rootLock = $libraryLock = $null
    try {
        if ($Execute) {
            if (-not (Test-Path -LiteralPath $Root)) { [void](New-Item -ItemType Directory -Path $Root -Force) }
            $rootLock = Enter-TcLock $Root
            if ($Library) { $libraryLock = Enter-TcLock $Library }
        }
        Assert-TcName $Name 'Image name'
        $catalog = Read-TcCatalog $Root
        $image = @($catalog.Images | Where-Object Name -eq $Name) | Select-Object -First 1
        if (-not $image) { throw "No image named '$Name' in $Root." }
        if (-not (Test-Path -LiteralPath $image.VhdPath)) { throw "The image file is missing: $($image.VhdPath)" }
        if (-not (Test-Path -LiteralPath $Library -PathType Container)) { throw "Library folder not found or not reachable: $Library" }
        $p = Get-TcLibraryPaths $Library $Name
        if ((Test-Path -LiteralPath $p.Vhd) -or (Test-Path -LiteralPath $p.Manifest)) { throw "Library $($p.Library) already has an image named '$Name'." }
        if ([IO.Path]::GetFileName($image.VhdPath) -ne "$Name.vhdx") { throw "Expected the image file to be named $Name.vhdx, found $($image.VhdPath)." }

        $manifest = [pscustomobject]@{}
        foreach ($prop in $image.PSObject.Properties) { $manifest | Add-Member -NotePropertyName $prop.Name -NotePropertyValue $prop.Value }
        $manifest.VhdPath = $p.Vhd
        $manifest | Add-Member -NotePropertyName PublishedFrom -NotePropertyValue $env:COMPUTERNAME
        $manifest | Add-Member -NotePropertyName PublishedUtc -NotePropertyValue ((Get-Date).ToUniversalTime().ToString('o'))
        $sizeMB = [math]::Round((Get-Item -LiteralPath $image.VhdPath).Length / 1MB)

        $steps = @(
            New-TcStep "Copy the image to the library ($sizeMB MB)" "robocopy `"$(Split-Path -Parent $image.VhdPath)`" `"$($p.Library)`" $Name.vhdx /J" {
                Copy-TcLargeFile -Source $image.VhdPath -DestinationFolder $p.Library
            }
            New-TcStep 'Mark the library copy read-only' $p.Vhd {
                Set-ItemProperty -LiteralPath $p.Vhd -Name IsReadOnly -Value $true
            }
            New-TcStep 'Write the manifest (written last, so a half-copied image is never offered)' $p.Manifest {
                Write-TcJsonFile -Object $manifest -Path $p.Manifest
            }
        )
        Invoke-TcPlan -TcSteps $steps -TcExecute:$Execute -TcTitle "Publish image '$Name' to $($p.Library)"
    }
    finally {
        if ($libraryLock) { $libraryLock.Dispose() }
        if ($rootLock) { $rootLock.Dispose() }
    }
}

#endregion

#region Data masking: a reviewed dbatools masking config, turned into one set-based T-SQL script ----

# Word lists for realistic fake values. Every value is picked by a salted hash of the original, so the
# same original always becomes the same fake within one run (joins on masked values still work), and
# the salt is new each run and never stored, so fakes can't be traced back.
$script:TcMaskLists = [ordered]@{
    first  = 'Aaron Abigail Adam Aisha Alan Alice Amir Anna Ben Bethany Caleb Chloe Daniel Daisy Dylan Eleanor Elliot Erin Felix Fiona Gabriel Hannah Ibrahim Imogen Isaac Jasmine Joel Julia Kai Katie Liam Lucy Luke Maya Max Megan Nathan Niamh Owen Phoebe Reuben Rosie Ryan Sara Seth Tara Toby Zara'.Split(' ')
    last   = 'Abbott Archer Bailey Barker Bennett Black Carter Chapman Cole Cooper Dixon Ellis Fisher Fletcher Foster Gibson Graham Grant Harper Hayes Holmes Hunt Kelly Kennedy Lawrence Lloyd Marsh Mason Mills Moore Morgan Palmer Parker Pearce Porter Price Reid Riley Russell Shaw Simpson Spencer Stevens Turner Ward Webb Wells West'.Split(' ')
    street = 'Acacia Beech Birch Cedar Chestnut Elm Hawthorn Hazel Holly Juniper Larch Linden Maple Oak Poplar Rowan Spruce Sycamore Willow Yew'.Split(' ')
    suffix = 'Road Street Lane Avenue Close Drive Grove Way Gardens Crescent'.Split(' ')
    city   = 'Ashford Bedford Carlisle Chester Derby Durham Gloucester Harrogate Ipswich Kendal Lancaster Lincoln Luton Oxford Preston Reading Salisbury Stafford Swindon Taunton Truro Warwick Watford Worcester'.Split(' ')
    area   = 'AB AL BA BH CB CM CT DE DT GL GU HP HR IP LN LU ME MK NN OX PE RG SG SN SO SP ST TA TN TR WR'.Split(' ')
    note   = @('Customer contacted support about an order.', 'Delivery query resolved.', 'Refund processed.', 'Account details updated at customer request.', 'Follow-up call scheduled.', 'Complaint closed with no further action.', 'Item returned in good condition.', 'Customer asked about delivery times.')
}
$script:TcStringTypes = 'char', 'varchar', 'nchar', 'nvarchar'
$script:TcDateTypes = 'date', 'datetime', 'datetime2', 'smalldatetime', 'datetimeoffset'

function Get-TcMaskGenerator {
    # Returns @{ Kind = 'string' | 'date'; Expr = <T-SQL>; Apply = <extra CROSS APPLY clauses> } for one column.
    # $H is the alias whose column h holds the 32-byte SHA2_256 hash of the salted original value.
    param([string]$MaskingType, [string]$SubType, [string]$Format, $StaticValue, [string]$H)
    $num = { param([int]$k) "CAST(SUBSTRING($H.h, $k, 4) AS bigint)" }                 # 0 .. 4,294,967,295
    $byte = { param([int]$k) "CAST(SUBSTRING($H.h, $k, 1) AS int)" }                   # 0 .. 255
    $pick = { param([string]$list, [int]$k) "(SELECT v FROM #tc_$list WHERE i = $(& $num $k) % $($script:TcMaskLists[$list].Count))" }

    if ($null -ne $StaticValue -and "$StaticValue" -ne '') {
        return @{ Kind = 'string'; Expr = (ConvertTo-TcSqlString "$StaticValue"); Apply = @() }
    }
    if ($Format) {
        # ? = a letter, # = a digit, anything else is kept as it is, e.g. ??######? for a UK NI number.
        $parts = [Collections.Generic.List[string]]::new(); $k = 1
        foreach ($ch in $Format.ToCharArray()) {
            if ($ch -eq '?' -or $ch -eq '#') {
                if ($k -gt 32) { throw "Format '$Format' has more than 32 ? and # placeholders." }
                if ($ch -eq '?') { $parts.Add("SUBSTRING('ABCEGHJKLMNPRSTWXYZ', 1 + $(& $byte $k) % 19, 1)") } else { $parts.Add("CHAR(48 + $(& $byte $k) % 10)") }
                $k++
            }
            else { $parts.Add((ConvertTo-TcSqlString ([string]$ch))) }
        }
        return @{ Kind = 'string'; Expr = "CONCAT($($parts -join ', '))"; Apply = @() }
    }
    $first = & $pick first 1; $last = & $pick last 5
    $hex6 = "LOWER(LEFT(CONVERT(varchar(64), $H.h, 2), 6))"
    switch ("$MaskingType/$SubType") {
        { $_ -in 'Name/FirstName', 'Person/FirstName' } { return @{ Kind = 'string'; Expr = $first; Apply = @() } }
        { $_ -in 'Name/LastName', 'Person/LastName' } { return @{ Kind = 'string'; Expr = $last; Apply = @() } }
        { $_ -in 'Name/FullName', 'Person/FullName' } { return @{ Kind = 'string'; Expr = "CONCAT($first, N' ', $last)"; Apply = @() } }
        { $_ -in 'Internet/Email', 'Person/Email' } { return @{ Kind = 'string'; Expr = "LOWER(CONCAT($first, N'.', $last, N'.', $hex6, N'@example.com'))"; Apply = @() } }
        'Internet/UserName' { return @{ Kind = 'string'; Expr = "LOWER(CONCAT($first, $hex6))"; Apply = @() } }
        { $_ -in 'Phone/PhoneNumber', 'Person/Phone' } {
            # 07700 900000 to 07700 900999 is Ofcom's range reserved for drama: never a real number.
            return @{ Kind = 'string'; Expr = "CONCAT('07700 900', RIGHT(CONCAT('00', $(& $num 9) % 1000), 3))"; Apply = @() }
        }
        { $_ -in 'Person/DateOfBirth', 'Date/Past', 'Date/Recent', 'Date/Between', 'Date/Future', 'Date/Soon' } {
            # Moved by 1 to 365 days either way: never the original date, and ages stay roughly right.
            return @{ Kind = 'date'; Expr = "DATEADD(day, CAST((1 + $(& $num 9) % 365) * CASE WHEN $(& $num 13) % 2 = 0 THEN 1 ELSE -1 END AS int), {col})"; Apply = @() }
        }
        'Address/StreetAddress' { return @{ Kind = 'string'; Expr = "CONCAT(1 + $(& $num 9) % 199, N' ', $(& $pick street 13), N' ', $(& $pick suffix 17))"; Apply = @() } }
        'Address/City' { return @{ Kind = 'string'; Expr = (& $pick city 13); Apply = @() } }
        { $_ -in 'Address/ZipCode', 'Address/PostCode' } {
            $inward = "SUBSTRING('ABDEFGHJLNPQRSTUWXYZ', 1 + $(& $byte 25) % 20, 1), SUBSTRING('ABDEFGHJLNPQRSTUWXYZ', 1 + $(& $byte 26) % 20, 1)"
            return @{ Kind = 'string'; Expr = "CONCAT($(& $pick area 13), 1 + $(& $num 17) % 9, ' ', $(& $num 21) % 10, $inward)"; Apply = @() }
        }
        { $_ -in 'Finance/CreditCardNumber', 'Finance/CardNumber' } {
            # A 4000 prefix, 11 hashed digits and a correct Luhn check digit, so card validation still passes.
            $digits = "CONCAT('4000', RIGHT(CONCAT('000000', $(& $num 1) % 1000000), 6), RIGHT(CONCAT('00000', $(& $num 5) % 100000), 5))"
            $terms = foreach ($i in 1..15) {
                $d = "CAST(SUBSTRING(${H}c.s, $i, 1) AS int)"
                if ($i % 2 -eq 1) { "($d * 2 - CASE WHEN $d > 4 THEN 9 ELSE 0 END)" } else { $d }
            }
            return @{ Kind = 'string'; Expr = "CONCAT(${H}c.s, (10 - ($($terms -join ' + ')) % 10) % 10)"; Apply = @("CROSS APPLY (SELECT s = $digits) AS ${H}c") }
        }
        { $MaskingType -eq 'Lorem' } { return @{ Kind = 'string'; Expr = (& $pick note 1); Apply = @() } }
    }
    $hint = if ("$MaskingType/$SubType" -match '^Random/') { ' Give it a Format such as ??######? or a StaticValue.' } else { '' }
    throw "Masking type '$MaskingType/$SubType' is not supported.$hint"
}

function New-SqlThinCloneMaskScript {
    <#
    .SYNOPSIS
        Turns a reviewed dbatools masking config (from New-DbaDbMaskingConfig) into one set-based T-SQL script.
    .DESCRIPTION
        dbatools is good at finding personal data but masks one row at a time. This writes a script that masks
        every listed column with one UPDATE per table, inside one transaction, then rebuilds the masked tables
        and empties the log so old values don't linger in the data or log. The script runs against the current
        database, so it can be passed to New-SqlThinCloneImage -PostRestoreScript.

        The script refuses to run if a listed column is part of a primary key, unique constraint or foreign
        key (masking those breaks the database), or if a listed column doesn't exist.
    .EXAMPLE
        New-SqlThinCloneMaskScript -ConfigPath .\SQL1.Sales.DataMaskingConfig.json -OutFile .\mask-sales.sql
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$ConfigPath, [string]$OutFile)
    $config = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json
    $tables = @(Get-TcProp $config 'Tables' | Where-Object { $_ })
    if (-not $tables.Count) { throw "No tables in $ConfigPath." }

    $sb = [Text.StringBuilder]::new()
    $line = { param([string]$s) [void]$sb.AppendLine($s) }
    $guards = [Collections.Generic.List[string]]::new()
    $declares = [Collections.Generic.List[string]]::new()
    $updates = [Collections.Generic.List[string]]::new()
    $tidy = [Collections.Generic.List[string]]::new()
    $n = 0; $colCount = 0
    foreach ($t in $tables) {
        $schema = if (Get-TcProp $t 'Schema') { [string]$t.Schema } else { 'dbo' }
        $obj = '{0}.{1}' -f (ConvertTo-TcQuotedName $schema), (ConvertTo-TcQuotedName ([string]$t.Name))
        $sets = [Collections.Generic.List[string]]::new(); $applies = [Collections.Generic.List[string]]::new()
        foreach ($c in @(Get-TcProp $t 'Columns' | Where-Object { $_ })) {
            if (-not (Get-TcProp $c 'MaskingType')) { continue }
            if (Get-TcProp $c 'Action') { throw "$schema.$($t.Name).$($c.Name): dbatools Actions are not supported; remove the column or give it a MaskingType." }
            $n++; $colCount++
            $h = "h$n"; $col = 't.' + (ConvertTo-TcQuotedName ([string]$c.Name))
            $type = ([string](Get-TcProp $c 'ColumnType')).ToLowerInvariant()
            try { $g = Get-TcMaskGenerator -MaskingType $c.MaskingType -SubType (Get-TcProp $c 'SubType') -Format (Get-TcProp $c 'Format') -StaticValue (Get-TcProp $c 'StaticValue') -H $h }
            catch { throw "$schema.$($t.Name).$($c.Name): $($_.Exception.Message)" }
            $isString = $type -in $script:TcStringTypes; $isDate = $type -in $script:TcDateTypes
            if (($g.Kind -eq 'string' -and -not $isString) -or ($g.Kind -eq 'date' -and -not $isDate)) {
                throw "$schema.$($t.Name).$($c.Name): $($c.MaskingType)/$(Get-TcProp $c 'SubType') makes a $($g.Kind) but the column is $type."
            }
            $guards.Add("($(ConvertTo-TcSqlString $schema), $(ConvertTo-TcSqlString ([string]$t.Name)), $(ConvertTo-TcSqlString ([string]$c.Name)))")
            $hashInput = if ($isDate) { "CONVERT(nvarchar(40), $col, 126)" } else { "CONVERT(nvarchar(4000), $col)" }
            $applies.Add("    CROSS APPLY (SELECT h = HASHBYTES('SHA2_256', CONCAT(@salt, N'|', $hashInput))) AS $h")
            foreach ($a in $g.Apply) { $applies.Add("    $a") }
            $expr = $g.Expr.Replace('{col}', $col)
            if ($isString) {
                $declares.Add("DECLARE @len$n int = ISNULL(NULLIF(COLUMNPROPERTY(OBJECT_ID(N'$($obj.Replace("'", "''"))'), $(ConvertTo-TcSqlString ([string]$c.Name)), 'CharMaxLen'), -1), 4000);")
                $expr = "LEFT($expr, @len$n)"
            }
            $sets.Add("    $(ConvertTo-TcQuotedName ([string]$c.Name)) = CASE WHEN $col IS NULL THEN NULL ELSE $expr END")
        }
        if (-not $sets.Count) { continue }
        $updates.Add("UPDATE t SET`r`n$($sets -join ",`r`n")`r`nFROM $obj AS t`r`n$($applies -join "`r`n");`r`nPRINT CONCAT(N'$($obj.Replace("'", "''")): ', @@ROWCOUNT, N' rows masked');")
        $tidy.Add("IF OBJECTPROPERTY(OBJECT_ID(N'$($obj.Replace("'", "''"))'), 'TableHasClustIndex') = 0 ALTER TABLE $obj REBUILD;`r`nIF EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'$($obj.Replace("'", "''"))') AND index_id > 0) ALTER INDEX ALL ON $obj REBUILD;")
    }
    if (-not $colCount) { throw "No columns with a MaskingType in $ConfigPath." }

    & $line "-- Generated by SqlThinClone New-SqlThinCloneMaskScript from $(Split-Path -Leaf $ConfigPath), $((Get-Date).ToUniversalTime().ToString('yyyy-MM-dd HH:mm')) UTC."
    & $line "-- Masks $colCount column(s) in $($updates.Count) table(s) of the current database: values are replaced, not hidden."
    & $line '-- Review it before use. It runs in one transaction: it masks everything or nothing.'
    & $line 'SET NOCOUNT ON; SET XACT_ABORT ON;'
    & $line "DECLARE @salt nvarchar(36) = CONVERT(nvarchar(36), NEWID());  -- new every run, never stored"
    & $line ''
    & $line '-- 1. Safety checks: every column must exist, and none may be a key column.'
    & $line "DECLARE @cols TABLE (s sysname, t sysname, c sysname);"
    & $line "INSERT @cols VALUES $($guards -join ', ');"
    & $line "DECLARE @missing nvarchar(max) = (SELECT STRING_AGG(CONCAT(s, N'.', t, N'.', c), N', ') FROM @cols WHERE COLUMNPROPERTY(OBJECT_ID(QUOTENAME(s) + N'.' + QUOTENAME(t)), c, 'ColumnId') IS NULL);"
    & $line "IF @missing IS NOT NULL BEGIN DECLARE @m1 nvarchar(2048) = CONCAT(N'Masking stopped, nothing changed. Columns not found: ', @missing); THROW 50001, @m1, 1; END;"
    & $line "DECLARE @keys nvarchar(max) = (SELECT STRING_AGG(CONCAT(m.s, N'.', m.t, N'.', m.c), N', ') FROM @cols m"
    & $line "    JOIN sys.columns col ON col.object_id = OBJECT_ID(QUOTENAME(m.s) + N'.' + QUOTENAME(m.t)) AND col.name = m.c"
    & $line "    WHERE EXISTS (SELECT 1 FROM sys.index_columns ic JOIN sys.indexes i ON i.object_id = ic.object_id AND i.index_id = ic.index_id"
    & $line "                  WHERE ic.object_id = col.object_id AND ic.column_id = col.column_id AND (i.is_primary_key = 1 OR i.is_unique_constraint = 1))"
    & $line "       OR EXISTS (SELECT 1 FROM sys.foreign_key_columns f WHERE (f.parent_object_id = col.object_id AND f.parent_column_id = col.column_id)"
    & $line "                                                       OR (f.referenced_object_id = col.object_id AND f.referenced_column_id = col.column_id)));"
    & $line "IF @keys IS NOT NULL BEGIN DECLARE @m2 nvarchar(2048) = CONCAT(N'Masking stopped, nothing changed. These are key columns; masking them would break the database: ', @keys); THROW 50002, @m2, 1; END;"
    foreach ($d in $declares) { & $line $d }
    & $line ''
    & $line '-- 2. Word lists for realistic fake values.'
    foreach ($k in $script:TcMaskLists.Keys) {
        $i = 0; $vals = foreach ($v in $script:TcMaskLists[$k]) { "($i, $(ConvertTo-TcSqlString $v))"; $i++ }
        & $line "CREATE TABLE #tc_$k (i int PRIMARY KEY, v nvarchar(100) NOT NULL); INSERT #tc_$k VALUES $($vals -join ', ');"
    }
    & $line ''
    & $line '-- 3. Mask: one UPDATE per table, all in one transaction.'
    & $line 'BEGIN TRANSACTION;'
    foreach ($u in $updates) { & $line $u }
    & $line 'COMMIT;'
    & $line ''
    & $line '-- 4. Leave no old values behind: rebuild the masked tables, then empty and shrink the log.'
    foreach ($x in $tidy) { & $line $x }
    & $line "DECLARE @model nvarchar(60) = (SELECT recovery_model_desc FROM sys.databases WHERE database_id = DB_ID());"
    & $line "IF @model <> N'SIMPLE' ALTER DATABASE CURRENT SET RECOVERY SIMPLE;"
    & $line 'CHECKPOINT;'
    & $line "DECLARE @shrink nvarchar(max) = (SELECT STRING_AGG(CONCAT(N'DBCC SHRINKFILE (', file_id, N', 1) WITH NO_INFOMSGS;'), N' ') FROM sys.database_files WHERE type = 1);"
    & $line 'EXEC (@shrink);'
    & $line "IF @model <> N'SIMPLE' BEGIN DECLARE @back nvarchar(200) = CONCAT(N'ALTER DATABASE CURRENT SET RECOVERY ', @model, N';'); EXEC (@back); END;"
    foreach ($k in $script:TcMaskLists.Keys) { & $line "DROP TABLE #tc_$k;" }
    & $line "PRINT N'Masking complete.';"

    $text = $sb.ToString()
    if ($OutFile) {
        [IO.File]::WriteAllText($OutFile, $text, (New-Object Text.UTF8Encoding $true))
        Write-Host "Wrote $OutFile ($colCount columns in $($updates.Count) tables). Review it, then pass it to New-SqlThinCloneImage -PostRestoreScript."
        return
    }
    $text
}

#endregion

#region Remount after a restart -------------------------------------------------------------------

function Get-TcRemountTargets {
    # The clones in this catalog that belong to this host (older records have no HostName: they were
    # all made on the host that holds the catalog).
    param([Parameter(Mandatory)]$Catalog, [Parameter(Mandatory)][string]$HostName, [string]$Name)
    @($Catalog.Clones | Where-Object {
            $h = Get-TcProp $_ 'HostName'
            $state = Get-TcProp $_ 'State'
            (-not $state -or $state -eq 'Ready') -and (-not $h -or $h -eq $HostName) -and (-not $Name -or $_.Name -eq $Name)
        })
}

function Get-TcOnlineSql {
    # Asks SQL Server to try the database's files again: a database whose disk was missing at start-up
    # is left RECOVERY_PENDING until it is taken offline and brought back online.
    param([Parameter(Mandatory)][string]$Database)
    $q = ConvertTo-TcQuotedName $Database
    "ALTER DATABASE $q SET OFFLINE WITH ROLLBACK IMMEDIATE; ALTER DATABASE $q SET ONLINE;"
}

function Get-TcRemountAction {
    # What a remount does for one clone, from its database state and whether its disk is attached and mounted.
    # Only states a lost disk causes are repaired. OFFLINE is someone's choice, and RECOVERING, RESTORING and
    # EMERGENCY are SQL Server or a person part-way through something: the disk is remounted if needed, and the
    # database is left as it is. That makes the command safe to run every few minutes.
    # A clone SqlThinClone suspended itself (Suspend-SqlThinClone, or the watcher when its share went away) is
    # brought back online once its image is reachable again, and left alone until then.
    param([Parameter(Mandatory)][string]$State, [bool]$Attached, [bool]$Mounted, [bool]$Suspended, [bool]$ImageReachable = $true)
    if ($Suspended) {
        if (-not $ImageReachable) { return [pscustomobject]@{ Mount = $false; Database = 'Leave' } }
        return [pscustomobject]@{ Mount = -not $Mounted; Database = $(if ($State -eq 'MISSING') { 'Attach' } else { 'Online' }) }
    }
    $mount = -not $Mounted
    $db = switch ($State) {
        'MISSING' { 'Attach' }
        { $_ -in 'RECOVERY_PENDING', 'SUSPECT' } { 'Online' }
        'ONLINE' { if ($mount) { 'Online' } else { 'None' } }
        default { 'Leave' }
    }
    [pscustomobject]@{ Mount = $mount; Database = $db }
}

function Get-TcShareHost {
    # The file server in a UNC path, or nothing for a local path.
    param([Parameter(Mandatory)][string]$Path)
    if ($Path -match '^\\\\([^\\]+)\\') { $Matches[1] }
}

function Test-TcShareReachable {
    # Whether an image file can be reached, quickly: a file server that has gone away can make Test-Path hang
    # for half a minute, so its SMB port is tried first with a short timeout.
    param([Parameter(Mandatory)][string]$Path, [int]$TimeoutMs = 2000)
    $server = Get-TcShareHost $Path
    if ($server) {
        $tcp = New-Object System.Net.Sockets.TcpClient
        try { if (-not $tcp.ConnectAsync($server, 445).Wait($TimeoutMs)) { return $false } }
        catch { return $false }
        finally { $tcp.Dispose() }
    }
    Test-Path -LiteralPath $Path
}

function Get-TcStateFile {
    # Per-clone state kept as small files under the root, so the start-up task, the watcher and people running
    # commands can't overwrite each other's changes to the catalog:
    #   <Root>\suspended\<clone>.txt        SqlThinClone took the database offline; bring it back when it can
    #   <Root>\restart-needed\<clone>.txt   SQL Server holds a dropped disk's files; needs a service restart
    param([Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)][ValidateSet('suspended', 'restart-needed')][string]$Kind, [Parameter(Mandatory)][string]$Name)
    Join-Path (Join-Path $Root $Kind) "$Name.txt"
}

function Set-TcStateFile {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Text)
    New-Item -ItemType Directory -Path (Split-Path -Parent $Path) -Force | Out-Null
    Set-Content -LiteralPath $Path -Value "$(Get-Date -Format s) $Text"
}

function Test-TcNeedsSqlRestart {
    # After a clone's disk is back in place, SQL Server refusing to take its database offline and online means
    # it still holds the files of the disk Windows dropped, whatever the error says: only a restart of SQL
    # Server lets go. The error text is a second signal, for when the disk could not be checked.
    param([string]$Message, [string]$Before, [bool]$DiskInPlace)
    ($DiskInPlace -and $Before -eq 'ONLINE') -or (Test-TcStaleHandleError $Message)
}

function Test-TcStaleHandleError {
    # SQL Server's errors when it still holds files on a disk Windows has dropped (a library share went away
    # while the database stayed ONLINE): OS error 21 "device is not ready" or 433 "device which does not exist".
    param([string]$Message)
    $Message -match 'error 21\b|error 433\b|device is not ready|device which does not exist'
}

function Test-TcRestartedSince {
    # True when SQL Server started after the clone was found needing a restart.
    param([Parameter(Mandatory)][datetime]$MarkedAt, [Parameter(Mandatory)][datetime]$SqlStartedAt)
    $SqlStartedAt -gt $MarkedAt
}

function Get-TcSqlServiceName {
    # The Windows service behind a local instance name: '.', '(local)', 'localhost' or the host name for the
    # default instance (MSSQLSERVER); 'host\NAME' for a named one (MSSQL$NAME).
    param([Parameter(Mandatory)][string]$SqlInstance)
    $i = $SqlInstance -replace '^tcp:' -replace ',\d+$'
    if ($i -match '\\(.+)$' -and $Matches[1] -ne 'MSSQLSERVER') { 'MSSQL$' + $Matches[1] } else { 'MSSQLSERVER' }
}

function Restart-TcSqlService {
    # Restarts the instance's service and starts again whatever depended on it and was running (SQL Agent).
    param([Parameter(Mandatory)][string]$SqlInstance)
    $name = Get-TcSqlServiceName $SqlInstance
    $deps = @((Get-Service -Name $name -ErrorAction Stop).DependentServices | Where-Object Status -eq 'Running')
    Restart-Service -Name $name -Force -ErrorAction Stop
    foreach ($d in $deps) { Start-Service -Name $d.Name -ErrorAction SilentlyContinue }
}

function Test-TcSqlReady {
    # True once SQL Server accepts a connection. Catches its own failure so a wait loop doesn't fill the
    # start-up log with errors.
    param([Parameter(Mandatory)][string]$SqlInstance)
    $conn = New-Object System.Data.SqlClient.SqlConnection "Data Source=$SqlInstance;Initial Catalog=master;Integrated Security=True;Application Name=SqlThinClone;Connect Timeout=5"
    try { $conn.Open(); $true } catch { $false } finally { $conn.Dispose() }
}

function Get-TcDatabaseState {
    param([string]$SqlInstance, [string]$Database)
    $row = @(Invoke-TcSql -SqlInstance $SqlInstance -Query "SELECT state_desc FROM sys.databases WHERE name = $(ConvertTo-TcSqlString $Database);")
    if ($row.Count) { [string]$row[0].state_desc } else { 'MISSING' }
}

function Get-TcCloneLayout {
    # A clone's file layout comes from its image: the catalog for a local image, the manifest for a library image.
    param([Parameter(Mandatory)]$Clone, [Parameter(Mandatory)]$Catalog)
    $lib = Get-TcProp $Clone 'Library'
    $image = if ($lib) { Read-TcLibraryImage $lib $Clone.Image } else { @($Catalog.Images | Where-Object Name -eq $Clone.Image) | Select-Object -First 1 }
    if (-not $image) { throw "Image '$($Clone.Image)' for clone '$($Clone.Name)' was not found." }
    @($image.Files)
}

function Wait-TcCondition {
    # Polls a test until it passes or the time runs out. Returns $true if it passed.
    param([scriptblock]$Test, [int]$Seconds, [string]$What)
    $deadline = (Get-Date).AddSeconds($Seconds); $said = $false
    while ($true) {
        try { if (& $Test) { return $true } } catch { }
        if ((Get-Date) -ge $deadline) { return $false }
        if (-not $said) { Write-Host "Waiting up to $Seconds s for $What..."; $said = $true }
        Start-Sleep -Seconds 5
    }
}

function Mount-TcEarlyLocal {
    param($Clone, $Catalog, [string]$Root)
    # No SQL connection is possible yet. Only trust records with explicit host
    # ownership and a local parent that agrees with the same locked catalog.
    if ((Get-TcProp $Clone 'HostName') -ne $env:COMPUTERNAME -or
        (Get-TcProp $Clone 'Library') -or $Root -notmatch '^[a-z]:\\' -or
        $Clone.ParentPath -notmatch '^[a-z]:\\') { return }
    $server = ($Clone.SqlInstance -split '\\')[0]
    if ($server -notin '.', '(local)', 'localhost', $env:COMPUTERNAME) { return }
    $service = Get-TcSqlServiceName $Clone.SqlInstance
    if ($service -notmatch '^MSSQL(SERVER|\$[\w-]+)$' -or
        (Get-Service -Name $service -ErrorAction Stop).Status -ne 'Stopped') { return }
    Assert-TcClonePaths $Clone $Root
    Assert-TcName $Clone.Image 'Image name'
    $parent = (Get-TcPaths $Root $Clone.Image Image).Vhd
    if ($Clone.ParentPath -ne $parent -or
        !@($Catalog.Images | Where-Object { $_.Name -eq $Clone.Image -and $_.VhdPath -eq $parent }).Count -or
        !(Test-Path -LiteralPath $parent -PathType Leaf) -or
        !(Test-Path -LiteralPath $Clone.VhdPath -PathType Leaf) -or
        (Test-Path -LiteralPath (Get-TcStateFile $Root 'suspended' $Clone.Name))) { return }
    if (Test-Path -LiteralPath (Join-Path $Clone.MountPath 'db')) { return }
    Write-Host "Early local mount of $($Clone.Name) before $service starts."
    Mount-TcVhd -VhdPath $Clone.VhdPath -MountPath $Clone.MountPath
    return $true
}

function Mount-SqlThinClone {
    <#
    .SYNOPSIS
        Remounts clones after a restart and brings their databases back online.
    .DESCRIPTION
        Windows does not remember disks attached with Mount-DiskImage, so after a restart every clone's disk is
        detached and SQL Server marks its database RECOVERY_PENDING. This reattaches each of this host's clones,
        puts it back on its mount folder and brings the database online. Clones that are already fine are left
        alone, and so is a database someone took OFFLINE (its disk is still remounted), so it is safe to run
        on a schedule. Clones that SqlThinClone suspended (Suspend-SqlThinClone, or the watcher when a library
        share went away) are brought back online once their image is reachable. Nothing is lost by a restart: a clone's data is all in its differencing file.

        Each clone is handled on its own, so one failure doesn't stop the others; the command throws at the end
        if any clone could not be brought back.
    .PARAMETER WaitSeconds
        How long to wait for SQL Server to accept connections and for each image file (including one on a
        library share) to become reachable. Used by the start-up task; 0 means don't wait.
    .PARAMETER RestartSqlServer
        If a library share went away while a clone's database stayed ONLINE, SQL Server keeps the dropped disk's
        files open and only a restart of its service lets go of them. By default the clone is reported as
        needing that restart on every run until it happens. With this switch the service (and SQL Agent) is
        restarted automatically, which disconnects every database on the instance: use it only on a server
        that is there for clones.
    .EXAMPLE
        Mount-SqlThinClone -Root D:\SqlThinClone
        Dry run: shows which clones need remounting and what would be done.
    #>
    [CmdletBinding()]
    param([string]$Root = $script:DefaultRoot, [string]$Name, [int]$WaitSeconds = 0, [switch]$RestartSqlServer, [switch]$Execute)
    $ErrorActionPreference = 'Stop'
    $rootLock = $libraryLock = $null
    try {
        if ($Execute) {
            if (-not (Test-Path -LiteralPath $Root)) { [void](New-Item -ItemType Directory -Path $Root -Force) }
            $rootLock = Enter-TcLock $Root
        }
        $catalog = Read-TcCatalog $Root
        $hostName = if ($env:COMPUTERNAME) { $env:COMPUTERNAME } else { [Environment]::MachineName }
        $targets = @(Get-TcRemountTargets -Catalog $catalog -HostName $hostName -Name $Name)
        if ($Name -and -not $targets.Count) { throw "No clone named '$Name' for this host in $Root." }
        if (-not $targets.Count) { Write-Host "No clones for $hostName in $Root; nothing to remount."; return }

        $early = @{}
        if ($Execute -and $WaitSeconds -gt 0) {
            foreach ($c in $targets) {
                try { if (Mount-TcEarlyLocal $c $catalog $Root) { $early[$c.Name] = $true } }
                catch { Write-Warning "Early mount of $($c.Name) failed. Retrying after SQL startup. $_" }
            }
        }
        foreach ($inst in @($targets.SqlInstance | Select-Object -Unique)) {
            if ($WaitSeconds -gt 0 -and -not (Wait-TcCondition -Seconds $WaitSeconds -What "SQL Server $inst" -Test { Test-TcSqlReady $inst })) {
                throw "SQL Server $inst did not accept connections within $WaitSeconds s."
            }
        }

        $results = [Collections.Generic.List[object]]::new(); $failed = 0
        $needRestart = [Collections.Generic.List[object]]::new()
        $staleMessage = { param($c) "SQL Server still has the files of the disk Windows dropped open, so it can't take $($c.Database) offline or read it. The disk is remounted: restart the SQL Server service and the database comes back by itself (or use -RestartSqlServer)." }
        foreach ($clone in $targets) {
            $before = 'unknown'
            $marker = Get-TcStateFile $Root 'restart-needed' $clone.Name
            $suspendedFile = Get-TcStateFile $Root 'suspended' $clone.Name
            $suspended = Test-Path -LiteralPath $suspendedFile
            try {
                Assert-TcClonePaths $clone $Root
                Assert-TcLocalInstance $clone.SqlInstance
                if ($suspended -and -not (Test-TcShareReachable $clone.ParentPath)) {
                    Write-Host "Clone '$($clone.Name)': suspended by SqlThinClone and its image $($clone.ParentPath) is still unreachable; left until it is back."
                    $results.Add([pscustomobject]@{ Name = $clone.Name; Before = 'suspended'; After = 'suspended'; Result = 'Left suspended' }); continue
                }
                if ($WaitSeconds -gt 0 -and -not (Wait-TcCondition -Seconds $WaitSeconds -What "image file $($clone.ParentPath)" -Test { Test-Path -LiteralPath $clone.ParentPath })) {
                    throw "Its image file $($clone.ParentPath) is unreachable."
                }
                if (-not (Test-Path -LiteralPath $clone.VhdPath)) { throw "Its disk file $($clone.VhdPath) is missing." }
                $image = Get-DiskImage -ImagePath $clone.VhdPath -ErrorAction SilentlyContinue
                $attached = [bool]($image -and $image.Attached)
                $dbFolder = Join-Path $clone.MountPath 'db'
                $mounted = $attached -and (Test-Path -LiteralPath $dbFolder)
                $before = Get-TcDatabaseState $clone.SqlInstance $clone.Database

                $action = Get-TcRemountAction -State $before -Attached $attached -Mounted $mounted -Suspended $suspended
                # A clone found earlier with SQL Server holding the dropped disk stays that way until SQL Server restarts.
                $pending = $false
                if (Test-Path -LiteralPath $marker) {
                    $started = [datetime](@(Invoke-TcSql -SqlInstance $clone.SqlInstance -Query 'SELECT sqlserver_start_time AS t FROM sys.dm_os_sys_info;')[0].t)
                    if (Test-TcRestartedSince -MarkedAt (Get-Item -LiteralPath $marker).LastWriteTime -SqlStartedAt $started) {
                        Write-Host "Clone '$($clone.Name)': SQL Server has restarted since it lost the disk, so it is clear."
                        if ($Execute) { Remove-Item -LiteralPath $marker }
                    }
                    else { $pending = $true; if ($action.Database -eq 'Online') { $action.Database = 'None' } }
                }
                $steps = @()
                $onlineAttempt = @{ Started = $false }
                if ($action.Mount) {
                    $steps += New-TcStep $(if ($attached) { 'Put the clone disk back on its mount folder' } else { 'Reattach the clone disk and mount it' }) "$($clone.VhdPath) -> $($clone.MountPath)" {
                        Mount-TcVhd -VhdPath $clone.VhdPath -MountPath $clone.MountPath
                    }
                }
                if ($action.Database -eq 'Attach') {
                    $attachSql = Get-TcAttachSql -Database $clone.Database -Layout (Get-TcCloneLayout $clone $catalog) -DbFolder $dbFolder
                    $steps += New-TcStep 'Attach the database' $attachSql { Assert-TcMount $clone; Invoke-TcSql -SqlInstance $clone.SqlInstance -Query $attachSql -NonQuery }
                }
                elseif ($action.Database -eq 'Online') {
                    $onlineSql = Get-TcOnlineSql $clone.Database
                    $steps += New-TcStep "Bring the database online (it is $before)" $onlineSql {
                        Assert-TcMount $clone
                        Assert-TcDatabaseFiles $clone
                        $onlineAttempt.Started = $true
                        Invoke-TcSql -SqlInstance $clone.SqlInstance -Query $onlineSql -NonQuery
                    }
                }
                if ($pending) {
                    if ($steps.Count) { Invoke-TcPlan -TcSteps $steps -TcExecute:$Execute -TcTitle "Remount clone '$($clone.Name)'" }
                    $needRestart.Add($clone); throw (& $staleMessage $clone)
                }
                if (-not $steps.Count) {
                    $what = if ($action.Database -eq 'Leave') { "Left $before" } elseif ($early[$clone.Name]) { 'Mounted before SQL startup' } else { 'Already fine' }
                    Write-Host "Clone '$($clone.Name)': mounted, database $before; nothing to do."
                    $results.Add([pscustomobject]@{ Name = $clone.Name; Before = $before; After = $before; Result = $what }); continue
                }
                $title = "Remount clone '$($clone.Name)' (database $($clone.Database) is $(if ($suspended) { "$before, suspended by SqlThinClone" } else { $before }))"
                try { Invoke-TcPlan -TcSteps $steps -TcExecute:$Execute -TcTitle $title }
                catch {
                    $err = $_.Exception.Message
                    $img = Get-DiskImage -ImagePath $clone.VhdPath -ErrorAction SilentlyContinue
                    $inPlace = [bool]($img -and $img.Attached) -and (Test-Path -LiteralPath $dbFolder)
                    if (-not $onlineAttempt.Started -or -not ($Execute -and $action.Database -eq 'Online' -and (Test-TcNeedsSqlRestart -Message $err -Before $before -DiskInPlace $inPlace))) { throw }
                    Set-TcStateFile $marker "$($clone.SqlInstance) $($clone.Database): $err"
                    $needRestart.Add($clone); throw (& $staleMessage $clone)
                }
                $after = if ($Execute) { Get-TcDatabaseState $clone.SqlInstance $clone.Database } else { $before }
                if ($Execute -and $action.Database -ne 'Leave' -and $after -ne 'ONLINE') { throw "The database is $after after remounting." }
                $done = if (-not $Execute) { 'Dry run' } elseif ($action.Database -eq 'Leave') { "Remounted, left $after" } elseif ($suspended) { 'Resumed' } else { 'Remounted' }
                if ($Execute -and $suspended) { Remove-Item -LiteralPath $suspendedFile -ErrorAction SilentlyContinue }
                $results.Add([pscustomobject]@{ Name = $clone.Name; Before = $before; After = $after; Result = $done })
            }
            catch {
                $failed++
                Write-Warning "Clone '$($clone.Name)': $($_.Exception.Message)"
                $results.Add([pscustomobject]@{ Name = $clone.Name; Before = $before; After = 'unknown'; Result = "Failed: $($_.Exception.Message)" })
            }
        }
        if ($needRestart.Count -and $RestartSqlServer -and $Execute) {
            foreach ($inst in @($needRestart.SqlInstance | Select-Object -Unique)) {
                Write-Host "Restarting the SQL Server service for $inst ($(Get-TcSqlServiceName $inst)) so it lets go of the dropped disk..."
                Restart-TcSqlService $inst
                if (-not (Wait-TcCondition -Seconds 300 -What "SQL Server $inst" -Test { Test-TcSqlReady $inst })) { Write-Warning "SQL Server $inst did not come back within 300 s."; continue }
                foreach ($c in @($needRestart | Where-Object SqlInstance -eq $inst)) {
                    $state = Get-TcDatabaseState $c.SqlInstance $c.Database
                    $row = $results | Where-Object Name -eq $c.Name | Select-Object -First 1
                    if ($state -eq 'ONLINE') {
                        Remove-Item -LiteralPath (Get-TcStateFile $Root 'restart-needed' $c.Name) -ErrorAction SilentlyContinue
                        Remove-Item -LiteralPath (Get-TcStateFile $Root 'suspended' $c.Name) -ErrorAction SilentlyContinue
                        $row.After = $state; $row.Result = 'Remounted, SQL Server restarted'; $failed--
                    }
                    else { $row.After = $state }
                }
            }
        }
        $results
        if ($failed) { throw "$failed of $($targets.Count) clone(s) could not be remounted; see the warnings above." }
    }
    finally {
        if ($libraryLock) { $libraryLock.Dispose() }
        if ($rootLock) { $rootLock.Dispose() }
    }
}

function Get-TcLibraryCloneTargets {
    # This host's clones of library images, optionally of one library or one clone.
    param([Parameter(Mandatory)]$Catalog, [Parameter(Mandatory)][string]$HostName, [string]$Library, [string]$Name)
    $lib = if ($Library) { $Library.TrimEnd('\', '/') } else { $null }
    @(Get-TcRemountTargets -Catalog $Catalog -HostName $HostName -Name $Name | Where-Object {
            $l = Get-TcProp $_ 'Library'
            $l -and (-not $lib -or $l.TrimEnd('\', '/') -eq $lib)
        })
}

function Suspend-SqlThinClone {
    <#
    .SYNOPSIS
        Takes this host's clones of library images offline and detaches their disks, before planned work on the
        server that holds the library share.
    .DESCRIPTION
        If a library share goes away while clones are using it, Windows drops their disks and SQL Server can be
        left holding the dropped disks' files until SQL Server itself is restarted. Suspending the clones first
        avoids that: each database is taken offline cleanly and its disk detached, and SqlThinClone records that
        it did so. Once the share is back, the start-up task (or Mount-SqlThinClone -Execute) reattaches the
        disks and brings the databases online. A database someone else had already taken OFFLINE is left as it is.
        Run it on every host that has clones of the library.
    .EXAMPLE
        Suspend-SqlThinClone -Root D:\SqlThinClone -Library \\files\SqlImages -Execute
    #>
    [CmdletBinding()]
    param([string]$Root = $script:DefaultRoot, [string]$Library, [string]$Name, [switch]$Execute)
    $ErrorActionPreference = 'Stop'
    $rootLock = $libraryLock = $null
    try {
        if ($Execute) {
            if (-not (Test-Path -LiteralPath $Root)) { [void](New-Item -ItemType Directory -Path $Root -Force) }
            $rootLock = Enter-TcLock $Root
        }
        $catalog = Read-TcCatalog $Root
        $hostName = if ($env:COMPUTERNAME) { $env:COMPUTERNAME } else { [Environment]::MachineName }
        $targets = @(Get-TcLibraryCloneTargets -Catalog $catalog -HostName $hostName -Library $Library -Name $Name)
        if (-not $targets.Count) { Write-Host "No clones of library images for $hostName in $Root; nothing to suspend."; return }
        $failed = 0
        foreach ($clone in $targets) {
            try {
                $file = Get-TcStateFile $Root 'suspended' $clone.Name
                Assert-TcClonePaths $clone $Root
                Assert-TcLocalInstance $clone.SqlInstance
                Assert-TcDatabaseFiles $clone
                $state = Get-TcDatabaseState $clone.SqlInstance $clone.Database
                if ($state -eq 'OFFLINE' -and -not (Test-Path -LiteralPath $file)) {
                    Write-Host "Clone '$($clone.Name)': database is already OFFLINE and SqlThinClone didn't do it; left alone."; continue
                }
                $offlineSql = "ALTER DATABASE $(ConvertTo-TcQuotedName $clone.Database) SET OFFLINE WITH ROLLBACK IMMEDIATE;"
                $steps = @(
                    New-TcStep 'Record that SqlThinClone suspended it, so it is brought back later' $file { Set-TcStateFile $file "suspended by $(whoami) for maintenance on $($clone.Library)" }
                    New-TcStep "Take database $($clone.Database) offline (open connections are rolled back)" $offlineSql {
                        if ((Get-TcDatabaseState $clone.SqlInstance $clone.Database) -ne 'OFFLINE') { Invoke-TcSql -SqlInstance $clone.SqlInstance -Query $offlineSql -NonQuery }
                    }
                    New-TcStep 'Detach the clone disk' "$($clone.VhdPath)" { Dismount-TcVhd -VhdPath $clone.VhdPath -MountPath $clone.MountPath }
                )
                Invoke-TcPlan -TcSteps $steps -TcExecute:$Execute -TcTitle "Suspend clone '$($clone.Name)' (database $($clone.Database) is $state)"
            }
            catch { $failed++; Write-Warning "Clone '$($clone.Name)': $($_.Exception.Message)" }
        }
        if ($Execute) { Write-Host 'Once the share is back, the start-up task (or Mount-SqlThinClone -Execute) brings them back online.' }
        if ($failed) { throw "$failed of $($targets.Count) clone(s) could not be suspended; see the warnings above." }
    }
    finally {
        if ($libraryLock) { $libraryLock.Dispose() }
        if ($rootLock) { $rootLock.Dispose() }
    }
}

function Watch-SqlThinCloneLibrary {
    <#
    .SYNOPSIS
        Watches the library shares this host's clones use, and takes a clone's database offline as soon as its
        share stops answering. Runs until stopped; the watcher task runs it.
    .DESCRIPTION
        Windows takes a while to notice that a share has gone and drop the clone disks on it. If SQL Server
        reads from such a disk in that window, it can be left holding the dropped disk's files until SQL Server
        itself is restarted. Taking the database offline first avoids that; the start-up task brings it back
        online once the share answers again. This narrows the window rather than closing it: a read can still
        get there first, and the start-up task then reports that SQL Server needs restarting.
        Only events are logged, to <Root>\logs\watch-yyyyMMdd.log.
    .PARAMETER Misses
        How many checks in a row a share must fail before its clones are taken offline.
    .PARAMETER MaxChecks
        Stop after this many rounds of checks; 0 (the default) runs until stopped.
    #>
    [CmdletBinding()]
    param([string]$Root = $script:DefaultRoot, [int]$IntervalSeconds = 5, [int]$Misses = 2, [int]$MaxChecks = 0, [switch]$Execute)
    $hostName = if ($env:COMPUTERNAME) { $env:COMPUTERNAME } else { [Environment]::MachineName }
    $log = { param($m) $line = "$(Get-Date -Format s) $m"; Write-Host $line
        if ($Execute) { $f = Join-Path $Root ("logs\watch-{0:yyyyMMdd}.log" -f (Get-Date)); New-Item -ItemType Directory -Path (Split-Path -Parent $f) -Force | Out-Null; Add-Content -LiteralPath $f -Value $line } }
    $missed = @{}; $round = 0
    while ($true) {
        $round++
        $clones = @(Get-TcLibraryCloneTargets -Catalog (Read-TcCatalog $Root) -HostName $hostName |
                Where-Object { -not (Test-Path -LiteralPath (Get-TcStateFile $Root 'suspended' $_.Name)) })
        foreach ($group in @($clones | Group-Object ParentPath)) {
            $image = $group.Name
            if (Test-TcShareReachable $image) {
                if ($missed[$image] -ge $Misses) { & $log "$image answers again; the start-up task brings its clones back online." }
                $missed[$image] = 0; continue
            }
            $missed[$image] = 1 + [int]$missed[$image]
            if ($missed[$image] -ne $Misses) { continue }
            & $log "$image has not answered $Misses checks in a row; taking its clones offline."
            foreach ($clone in $group.Group) {
                $watchLock = $null
                try {
                    if ($Execute) {
                        $watchLock = Enter-TcLock $Root
                        $current = Get-TcRemountTargets (Read-TcCatalog $Root) $hostName $clone.Name
                        if (-not $current -or $current.ParentPath -ne $image -or $current.CreatedUtc -ne $clone.CreatedUtc) { continue }
                        if ((Get-TcProp $current 'Reservation') -ne (Get-TcProp $clone 'Reservation')) { continue }
                        if (Test-Path -LiteralPath (Get-TcStateFile $Root 'suspended' $current.Name)) { continue }
                        $clone = $current
                    }
                    $state = Get-TcDatabaseState $clone.SqlInstance $clone.Database
                    if ($state -ne 'ONLINE') { & $log "  $($clone.Name): database is $state; left alone."; continue }
                    if (-not $Execute) { & $log "  $($clone.Name): would take $($clone.Database) offline (dry run)."; continue }
                    Assert-TcClonePaths $clone $Root
                    Assert-TcLocalInstance $clone.SqlInstance
                    Assert-TcDatabaseFiles $clone
                    Set-TcStateFile (Get-TcStateFile $Root 'suspended' $clone.Name) "suspended by the watcher: $image unreachable"
                    Invoke-TcSql -SqlInstance $clone.SqlInstance -Query "ALTER DATABASE $(ConvertTo-TcQuotedName $clone.Database) SET OFFLINE WITH ROLLBACK IMMEDIATE;" -NonQuery
                    & $log "  $($clone.Name): took $($clone.Database) offline."
                }
                catch {
                    # Retry transient failures even after taking the lock (for example SQL still starting).
                    # A recorded suspension is excluded on the next round and handled by remount.
                    if ($Execute) { $missed[$image] = $Misses - 1 }
                    & $log "  $($clone.Name): could not take it offline ($($_.Exception.Message)); the start-up task will deal with it once the share is back."
                }
                finally { if ($watchLock) { $watchLock.Dispose() } }
            }
        }
        if ($MaxChecks -gt 0 -and $round -ge $MaxChecks) { return }
        Start-Sleep -Seconds $IntervalSeconds
    }
}

function Get-TcWatchScript {
    # The PowerShell the watcher task runs (passed with -EncodedCommand).
    param([Parameter(Mandatory)][string]$ModulePath, [Parameter(Mandatory)][string]$Root)
    $m = $ModulePath.Replace("'", "''"); $r = $Root.Replace("'", "''")
    @"
`$ErrorActionPreference = 'Stop'
Import-Module '$m' -Force
Watch-SqlThinCloneLibrary -Root '$r' -Execute
"@
}

function Get-TcStartupScript {
    # The PowerShell the start-up task runs. It is passed with -EncodedCommand, so paths need no shell quoting.
    param([Parameter(Mandatory)][string]$ModulePath, [Parameter(Mandatory)][string]$Root, [int]$WaitSeconds = 600, [switch]$RestartSqlServer)
    $m = $ModulePath.Replace("'", "''"); $r = $Root.Replace("'", "''")
    $restart = if ($RestartSqlServer) { ' -RestartSqlServer' } else { '' }
    @"
`$ErrorActionPreference = 'Stop'
`$log = Join-Path '$r' ('logs\remount-{0:yyyyMMdd-HHmmss}.log' -f (Get-Date))
Start-Transcript -LiteralPath `$log | Out-Null
try { Import-Module '$m' -Force; `$results = @(Mount-SqlThinClone -Root '$r' -WaitSeconds $WaitSeconds$restart -Execute); `$results | Format-Table -AutoSize | Out-String -Width 200 }
catch { Write-Output "FAILED: `$(`$_.Exception.Message)"; Stop-Transcript | Out-Null; exit 1 }
Stop-Transcript | Out-Null
# Runs that changed nothing keep no log; logs (this task's and the watcher's) older than 30 days are removed.
if (-not @(`$results | Where-Object { `$_.Result -notin 'Already fine' -and `$_.Result -notlike 'Left *' }).Count) { Remove-Item -LiteralPath `$log -ErrorAction SilentlyContinue }
Get-ChildItem -LiteralPath (Join-Path '$r' 'logs') -Filter '*.log' | Where-Object LastWriteTime -lt (Get-Date).AddDays(-30) | Remove-Item -ErrorAction SilentlyContinue
"@
}

function Register-SqlThinCloneStartupTask {
    <#
    .SYNOPSIS
        Creates the scheduled tasks that keep clones available, as a group managed service account: one runs
        Mount-SqlThinClone after every start-up and every 5 minutes; the other runs Watch-SqlThinCloneLibrary.
    .DESCRIPTION
        The account needs to attach disks (local Administrators), to bring databases online and attach them
        (a SQL login with ALTER ANY DATABASE, CREATE ANY DATABASE and VIEW SERVER STATE), to read the catalog and
        write logs under the root, and, for clones of a library image, to read the share. A gMSA suits this: Windows
        manages its password, and this host must be allowed to retrieve it (New-ADServiceAccount
        -PrincipalsAllowedToRetrieveManagedPassword). Logs go to <Root>\logs.
    .PARAMETER RestartSqlServer
        Lets the task restart the SQL Server service when that is the only way to bring a clone back (a library
        share went away while its database stayed ONLINE; see Mount-SqlThinClone). It disconnects every database
        on the instance, so use it only on a server that is there for clones.
    .EXAMPLE
        Register-SqlThinCloneStartupTask -Account 'DOMAIN\gmsa_thinclone$' -SqlInstance . -Root D:\SqlThinClone
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Account,
        [Parameter(Mandatory)][string]$SqlInstance,
        [string]$Root = $script:DefaultRoot,
        [int]$WaitSeconds = 600,
        [string]$ModulePath = (Join-Path $PSScriptRoot 'SqlThinClone.psd1'),
        [string]$TaskName = 'SqlThinClone remount',
        [string]$WatchTaskName = 'SqlThinClone watch',
        [switch]$RestartSqlServer,
        [switch]$Execute
    )
    if ($Account -notmatch '^[^\\]+\\[^\\]+\$$') { throw "Account '$Account' should be a gMSA in DOMAIN\name$ form, such as DOMAIN\gmsa_thinclone$." }
    if (-not (Test-Path -LiteralPath $ModulePath)) { throw "Module not found at $ModulePath." }
    $tempRoots = @([IO.Path]::GetTempPath(), $env:TEMP) | Where-Object { $_ } | ForEach-Object { $_.TrimEnd('\') }
    foreach ($t in $tempRoots) { if ($ModulePath.StartsWith($t, [StringComparison]::OrdinalIgnoreCase)) { throw "The module is in a temporary folder ($ModulePath). Install it somewhere permanent, such as C:\Program Files\WindowsPowerShell\Modules, and pass -ModulePath." } }
    Assert-TcLocalInstance $SqlInstance

    $logs = Join-Path $Root 'logs'
    $script = Get-TcStartupScript -ModulePath $ModulePath -Root $Root -WaitSeconds $WaitSeconds -RestartSqlServer:$RestartSqlServer
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($script))
    $watchScript = Get-TcWatchScript -ModulePath $ModulePath -Root $Root
    $watchEncoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($watchScript))
    $login = ConvertTo-TcQuotedName $Account
    $loginSql = "IF SUSER_ID($(ConvertTo-TcSqlString $Account)) IS NULL CREATE LOGIN $login FROM WINDOWS; GRANT ALTER ANY DATABASE, CREATE ANY DATABASE, VIEW SERVER STATE TO $login;"

    $steps = @(
        New-TcStep "Add $Account to the local Administrators group (needed to attach disks)" "Add-LocalGroupMember -Group Administrators -Member $Account" {
            if (-not @(Get-LocalGroupMember -Group Administrators | Where-Object { $_.Name -eq $Account.TrimEnd('$') -or $_.Name -eq $Account }).Count) {
                Add-LocalGroupMember -Group Administrators -Member $Account -ErrorAction Stop
            }
        }
        New-TcStep "Give $Account a SQL login that can bring databases online and attach them" $loginSql {
            Invoke-TcSql -SqlInstance $SqlInstance -Query $loginSql -NonQuery
        }
        New-TcStep "Create the log folder and let $Account write to it" "icacls `"$logs`" /grant `"${Account}:(OI)(CI)M`"" {
            New-Item -ItemType Directory -Path $logs -Force | Out-Null
            $out = & icacls.exe $logs /grant "${Account}:(OI)(CI)M" 2>&1
            if ($LASTEXITCODE -ne 0) { throw "icacls failed: $($out -join ' ')" }
        }
        New-TcStep "Register the task '$TaskName' to run 1 minute after start-up and every 5 minutes, as $Account" "Runs (encoded):`n$script" {
            $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -ExecutionPolicy Bypass -EncodedCommand $encoded"
            # 1 minute after start-up, and every 5 minutes from now on. The 5-minute timer catches a start-up
            # run whose gMSA logon failed because the domain controller wasn't reachable yet (Windows doesn't
            # retry a failed logon), and clones of a library image whose disk dropped while the share was down.
            # It is a timer of its own because a start-up trigger's repeats only begin after the next restart.
            # Healthy clones are skipped.
            $atStartup = New-ScheduledTaskTrigger -AtStartup
            $atStartup.Delay = 'PT1M'
            $trigger = @($atStartup, (New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 5)))
            $principal = New-ScheduledTaskPrincipal -UserId $Account -LogonType Password -RunLevel Highest
            $settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Hours 1) -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 5) -StartWhenAvailable -MultipleInstances IgnoreNew
            Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Description 'Remounts SqlThinClone clones and brings their databases online after a restart.' -Force -ErrorAction Stop | Out-Null
        }
        New-TcStep "Register the task '$WatchTaskName' to watch library shares, started the same way, as $Account" "Runs (encoded):`n$watchScript" {
            # Runs until stopped. The same two triggers start it; while it is running, IgnoreNew makes the
            # 5-minute timer do nothing, and if it has stopped, the timer starts it again.
            $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -ExecutionPolicy Bypass -EncodedCommand $watchEncoded"
            $atStartup = New-ScheduledTaskTrigger -AtStartup
            $atStartup.Delay = 'PT1M'
            $trigger = @($atStartup, (New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 5)))
            $principal = New-ScheduledTaskPrincipal -UserId $Account -LogonType Password -RunLevel Highest
            $settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -StartWhenAvailable -MultipleInstances IgnoreNew
            Register-ScheduledTask -TaskName $WatchTaskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Description 'Takes SqlThinClone clones offline as soon as their library share stops answering.' -Force -ErrorAction Stop | Out-Null
        }
    )
    Invoke-TcPlan -TcSteps $steps -TcExecute:$Execute -TcTitle "Start-up remount task for $Root on $env:COMPUTERNAME"
}

#endregion

#region Prerequisites preflight ----------------------------------------------------------------

function New-TcCheckResult {
    param(
        [Parameter(Mandatory)][string]$Check,
        [Parameter(Mandatory)][ValidateSet('Pass', 'Warn', 'Fail', 'Skip')][string]$Status,
        [string]$Detail = '',
        [string]$Action = ''
    )
    [pscustomobject]@{
        Check  = $Check
        Status = $Status
        Detail = $Detail
        Action = $Action
    }
}

function Test-TcIsWindowsHost {
    return ($env:OS -eq 'Windows_NT')
}

function Get-TcExistingPath {
    param([Parameter(Mandatory)][string]$Path)
    try { $directory = [IO.Path]::GetFullPath($Path) }
    catch { return $null }
    while ($directory -and -not (Test-Path -LiteralPath $directory)) {
        $parent = Split-Path -Parent $directory
        if (-not $parent -or $parent -eq $directory) { return $null }
        $directory = $parent
    }
    if ($directory -and (Test-Path -LiteralPath $directory)) { return $directory }
    return $null
}

function Test-TcUncPath {
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Path)
    return ($Path -match '^\\\\' -or $Path -match '^//')
}

function Get-TcPathFileSystem {
    param([Parameter(Mandatory)][string]$Path)
    $existing = Get-TcExistingPath $Path
    if (-not $existing) { return $null }
    if (Test-TcIsWindowsHost) {
        try {
            $volume = Get-Volume -FilePath $existing -ErrorAction Stop
            if ($volume -and $volume.FileSystem) { return [string]$volume.FileSystem }
        }
        catch { }
    }
    try {
        $root = [IO.Path]::GetPathRoot([IO.Path]::GetFullPath($existing))
        if ($root) { return [IO.DriveInfo]::new($root).DriveFormat }
    }
    catch { }
    return $null
}

function Test-TcElevatedAdministrator {
    if (-not (Test-TcIsWindowsHost)) { return $false }
    try {
        $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
        $principal = New-Object Security.Principal.WindowsPrincipal $identity
        return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    }
    catch { return $false }
}

function Test-TcDiskpartAvailable {
    if (-not (Test-TcIsWindowsHost)) { return $false }
    $diskpart = Join-Path $env:SystemRoot 'System32\diskpart.exe'
    if (Test-Path -LiteralPath $diskpart -PathType Leaf) { return $true }
    return [bool](Get-Command -Name 'diskpart.exe' -CommandType Application -ErrorAction SilentlyContinue)
}

function Test-TcVhdxSupport {
    if (-not (Test-TcIsWindowsHost)) { return $false }
    $mount = Get-Command -Name 'Mount-DiskImage' -ErrorAction SilentlyContinue
    $getImage = Get-Command -Name 'Get-DiskImage' -ErrorAction SilentlyContinue
    return [bool]($mount -and $getImage)
}

function Test-TcCommandAvailable {
    param([Parameter(Mandatory)][string]$Name)
    $cmd = @(Get-Command -Name $Name -CommandType Application -ErrorAction SilentlyContinue | Where-Object { $_ })
    return ($cmd.Count -ge 1)
}

function Test-TcDbatoolsAvailable {
    return [bool](@(Get-Module -ListAvailable -Name 'dbatools' -ErrorAction SilentlyContinue).Count)
}

function ConvertTo-TcSidValue {
    param([Parameter(Mandatory)][string]$Identity)
    try {
        if ($Identity -match '^S-1-') { return $Identity }
        return ([Security.Principal.NTAccount]::new($Identity)).Translate([Security.Principal.SecurityIdentifier]).Value
    }
    catch { return $null }
}

function Test-TcAccountHasFolderAccess {
    # Best-effort read of the folder ACL. Does not change permissions. Returns $true, $false, or $null when unknown.
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string[]]$Accounts
    )
    if (-not (Test-TcIsWindowsHost)) { return $null }
    $existing = Get-TcExistingPath $Path
    if (-not $existing) { return $null }
    try { $acl = Get-Acl -LiteralPath $existing -ErrorAction Stop }
    catch { return $null }

    $wanted = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($account in $Accounts) {
        if (-not $account) { continue }
        [void]$wanted.Add($account)
        $sid = ConvertTo-TcSidValue $account
        if ($sid) { [void]$wanted.Add($sid) }
    }
    # Everyone / Authenticated Users can grant effective access. Administrators on the folder
    # does not mean the SQL Server service account can read the files.
    foreach ($wellKnown in @('S-1-1-0', 'S-1-5-11')) { [void]$wanted.Add($wellKnown) }

    $needed = [Security.AccessControl.FileSystemRights]::Read -bor [Security.AccessControl.FileSystemRights]::Write
    $modify = [Security.AccessControl.FileSystemRights]::Modify
    $full = [Security.AccessControl.FileSystemRights]::FullControl
    $sawAllow = $false
    foreach ($rule in @($acl.Access)) {
        $id = [string]$rule.IdentityReference
        $sid = ConvertTo-TcSidValue $id
        $match = $wanted.Contains($id) -or ($sid -and $wanted.Contains($sid))
        if (-not $match) { continue }
        $rights = $rule.FileSystemRights
        $hasWrite = (($rights -band $needed) -eq $needed) -or (($rights -band $modify) -eq $modify) -or (($rights -band $full) -eq $full)
        if (-not $hasWrite) { continue }
        if ($rule.AccessControlType -eq [Security.AccessControl.AccessControlType]::Deny) { return $false }
        if ($rule.AccessControlType -eq [Security.AccessControl.AccessControlType]::Allow) { $sawAllow = $true }
    }
    if ($sawAllow) { return $true }
    return $false
}

function Test-TcSqlConnect {
    param([Parameter(Mandatory)][string]$SqlInstance, [int]$TimeoutSeconds = 5)
    $conn = New-Object System.Data.SqlClient.SqlConnection "Data Source=$SqlInstance;Initial Catalog=master;Integrated Security=True;Application Name=SqlThinClone;Connect Timeout=$TimeoutSeconds"
    try { $conn.Open(); return $true }
    catch { return $false }
    finally { $conn.Dispose() }
}

function Test-SqlThinClonePrerequisites {
    <#
    .SYNOPSIS
        Checks whether this host can run SqlThinClone, without changing anything.
    .DESCRIPTION
        Read-only preflight (doctor) command. Returns one object per check with Check, Status
        (Pass, Warn, Fail or Skip), Detail and Action. Environment mismatches are reported as
        results rather than thrown as errors. Run this before the first -Execute on a new host.
    .PARAMETER Root
        Local folder that will hold images, clones and the catalog. Defaults to C:\SqlThinClone.
        The folder does not need to exist yet; the parent volume is checked instead.
    .PARAMETER Library
        Optional shared library folder to check for reachability and free space.
    .PARAMETER SqlInstance
        SQL Server instance on this host. Defaults to '.'.
    .PARAMETER IncludeMasking
        Treat dbatools and SqlPackage as required. Without this switch those tools are advisory.
    .PARAMETER SqlPackagePath
        SqlPackage executable to look for when masking tools are checked. Defaults to SqlPackage.exe on PATH.
    .PARAMETER MinimumFreeBytes
        Free-space floor for -Root. Defaults to 64 MiB, matching clone creation.
    .EXAMPLE
        Test-SqlThinClonePrerequisites -Root D:\SqlThinClone -SqlInstance . | Format-Table Check, Status, Detail, Action
    .EXAMPLE
        Test-SqlThinClonePrerequisites -Root D:\SqlThinClone -Library \\files\SqlImages -IncludeMasking
    #>
    [CmdletBinding()]
    param(
        [string]$Root = $script:DefaultRoot,
        [string]$Library,
        [string]$SqlInstance = '.',
        [switch]$IncludeMasking,
        [string]$SqlPackagePath = 'SqlPackage.exe',
        [long]$MinimumFreeBytes = 64MB
    )

    $results = New-Object System.Collections.Generic.List[object]
    try {

    if (-not (Test-TcIsWindowsHost)) {
        $results.Add((New-TcCheckResult -Check 'Windows' -Status Fail -Detail 'SqlThinClone mounts VHDX disks and runs on Windows SQL Server hosts only.' -Action 'Run the module on Windows Server 2016 or later, or Windows 10 or later.'))
    }
    else {
        $results.Add((New-TcCheckResult -Check 'Windows' -Status Pass -Detail 'This session is running on Windows.' -Action ''))
    }

    if (Test-TcElevatedAdministrator) {
        $results.Add((New-TcCheckResult -Check 'Administrator' -Status Pass -Detail 'The current session is elevated.' -Action ''))
    }
    else {
        $results.Add((New-TcCheckResult -Check 'Administrator' -Status Fail -Detail 'diskpart and VHDX mount points require an elevated Administrator session.' -Action 'Start Windows PowerShell or PowerShell 7 with Run as administrator, then retry.'))
    }

    if (Test-TcDiskpartAvailable) {
        $results.Add((New-TcCheckResult -Check 'diskpart' -Status Pass -Detail 'diskpart.exe is available.' -Action ''))
    }
    else {
        $results.Add((New-TcCheckResult -Check 'diskpart' -Status Fail -Detail 'diskpart.exe was not found. Image and clone disks are created with diskpart.' -Action 'Use a supported Windows edition that includes diskpart, and run from an elevated session.'))
    }

    if (Test-TcVhdxSupport) {
        $results.Add((New-TcCheckResult -Check 'VHDX support' -Status Pass -Detail 'Mount-DiskImage and Get-DiskImage are available.' -Action ''))
    }
    else {
        $results.Add((New-TcCheckResult -Check 'VHDX support' -Status Fail -Detail 'The Windows Storage cmdlets needed to mount VHDX files are not available.' -Action 'Enable the Storage module / Windows feature that provides Mount-DiskImage, then retry.'))
    }

    $rootFull = $null
    try { $rootFull = [IO.Path]::GetFullPath($Root) } catch { $rootFull = $null }
    if (-not $Root -or -not $rootFull) {
        $results.Add((New-TcCheckResult -Check 'Root path' -Status Fail -Detail "Root '$Root' is not a valid path." -Action 'Pass an absolute local folder such as D:\SqlThinClone.'))
    }
    elseif ((Test-TcUncPath $Root) -or (Test-TcUncPath $rootFull)) {
        $results.Add((New-TcCheckResult -Check 'Root path' -Status Fail -Detail "Root '$Root' is a UNC path. VHDX mount points require a local folder." -Action 'Use a local NTFS path for -Root. Put shared images on -Library instead.'))
    }
    else {
        $rootExists = Test-Path -LiteralPath $rootFull
        $existing = Get-TcExistingPath $rootFull
        if (-not $existing) {
            $results.Add((New-TcCheckResult -Check 'Root path' -Status Fail -Detail "Cannot locate a parent folder for '$rootFull'." -Action 'Create the drive or parent folder, then retry.'))
        }
        elseif ($rootExists -and -not (Test-Path -LiteralPath $rootFull -PathType Container)) {
            $results.Add((New-TcCheckResult -Check 'Root path' -Status Fail -Detail "'$rootFull' exists and is not a folder." -Action 'Choose a different -Root folder.'))
        }
        elseif (-not $rootExists) {
            $results.Add((New-TcCheckResult -Check 'Root path' -Status Warn -Detail "'$rootFull' does not exist yet. The first -Execute run will create it. Parent '$existing' is reachable." -Action 'Create the folder in advance if you need to set ACLs before building images.'))
        }
        else {
            $results.Add((New-TcCheckResult -Check 'Root path' -Status Pass -Detail "'$rootFull' is a local folder." -Action ''))
        }

        $fs = Get-TcPathFileSystem $rootFull
        if (-not $fs) {
            $results.Add((New-TcCheckResult -Check 'Root filesystem' -Status Warn -Detail "Could not determine the filesystem for '$rootFull'." -Action 'Confirm the volume is local NTFS. VHDX mount points require NTFS.'))
        }
        elseif ($fs -eq 'NTFS') {
            $results.Add((New-TcCheckResult -Check 'Root filesystem' -Status Pass -Detail "'$rootFull' is on NTFS." -Action ''))
        }
        else {
            $results.Add((New-TcCheckResult -Check 'Root filesystem' -Status Fail -Detail "'$rootFull' is on $fs. VHDX mount points require NTFS." -Action 'Move -Root to a local NTFS volume.'))
        }

        try {
            $free = Get-TcFreeBytes $rootFull
            $freeMB = [math]::Round($free / 1MB, 1)
            if ($free -lt $MinimumFreeBytes) {
                $needMB = [math]::Round($MinimumFreeBytes / 1MB, 1)
                $results.Add((New-TcCheckResult -Check 'Root free space' -Status Fail -Detail "'$rootFull' has $freeMB MiB free; at least $needMB MiB is required to start a clone." -Action 'Free space on the volume, or choose another -Root.'))
            }
            else {
                $results.Add((New-TcCheckResult -Check 'Root free space' -Status Pass -Detail "'$rootFull' has $freeMB MiB free." -Action 'Image builds need space for the database files plus 64 MiB of headroom, and clones need room to grow.'))
            }
        }
        catch {
            $results.Add((New-TcCheckResult -Check 'Root free space' -Status Fail -Detail "Could not read free space for '$rootFull': $($_.Exception.Message)" -Action 'Confirm the volume is online and readable.'))
        }
    }

    if ($Library) {
        $libFull = $Library.TrimEnd('\', '/')
        if (-not (Test-Path -LiteralPath $libFull -PathType Container)) {
            $results.Add((New-TcCheckResult -Check 'Library path' -Status Fail -Detail "Library folder not found or not reachable: $Library" -Action 'Confirm the share is online and this account can read it.'))
        }
        else {
            $results.Add((New-TcCheckResult -Check 'Library path' -Status Pass -Detail "Library folder is reachable: $libFull" -Action ''))
            try {
                $libFree = Get-TcFreeBytes $libFull
                $libFreeMB = [math]::Round($libFree / 1MB, 1)
                if ($libFree -lt $MinimumFreeBytes) {
                    $results.Add((New-TcCheckResult -Check 'Library free space' -Status Warn -Detail "Library '$libFull' has $libFreeMB MiB free." -Action 'Publishing an image needs space for the VHDX copy. Clone hosts write locally, but the share still needs room to publish.'))
                }
                else {
                    $results.Add((New-TcCheckResult -Check 'Library free space' -Status Pass -Detail "Library '$libFull' has $libFreeMB MiB free." -Action ''))
                }
            }
            catch {
                $results.Add((New-TcCheckResult -Check 'Library free space' -Status Warn -Detail "Could not read free space for library '$libFull': $($_.Exception.Message)" -Action 'Confirm the share reports volume information, or check free space on the file server.'))
            }
        }
    }

    $sqlReady = $false
    if (-not $SqlInstance) {
        $results.Add((New-TcCheckResult -Check 'SQL Server connectivity' -Status Fail -Detail 'No -SqlInstance was supplied.' -Action 'Pass the local instance name, for example -SqlInstance .'))
    }
    elseif (-not (Test-TcSqlConnect $SqlInstance)) {
        $results.Add((New-TcCheckResult -Check 'SQL Server connectivity' -Status Fail -Detail "Cannot connect to SQL Server instance '$SqlInstance' with the current Windows login." -Action 'Run on the SQL Server host, start the instance, and use a login that can open master.'))
        $results.Add((New-TcCheckResult -Check 'SQL Server service account access' -Status Skip -Detail 'Skipped because SQL Server was not reachable.' -Action 'Re-run after SQL Server accepts connections. The module does not change -Root ACLs.'))
    }
    else {
        $sqlReady = $true
        $results.Add((New-TcCheckResult -Check 'SQL Server connectivity' -Status Pass -Detail "Connected to '$SqlInstance'." -Action ''))
        try {
            $row = @(Invoke-TcSql -SqlInstance $SqlInstance -Query "SELECT CAST(SERVERPROPERTY('ComputerNamePhysicalNetBIOS') AS nvarchar(128)) AS HostName;")[0]
            $sqlHost = [string]$row.HostName
            if ($sqlHost -and $env:COMPUTERNAME -and $sqlHost -ne $env:COMPUTERNAME) {
                $results.Add((New-TcCheckResult -Check 'SQL Server local instance' -Status Fail -Detail "'$SqlInstance' runs on $sqlHost, not on this machine ($env:COMPUTERNAME)." -Action 'Run SqlThinClone on the SQL Server host. Disks are mounted locally.'))
            }
            else {
                $results.Add((New-TcCheckResult -Check 'SQL Server local instance' -Status Pass -Detail "Instance '$SqlInstance' is on this host." -Action ''))
            }
        }
        catch {
            $results.Add((New-TcCheckResult -Check 'SQL Server local instance' -Status Warn -Detail "Connected, but could not confirm the instance is local: $($_.Exception.Message)" -Action 'Confirm -SqlInstance is the local SQL Server.'))
        }
    }

    if ($sqlReady) {
        try {
            $accounts = @(Get-TcServiceIdentities $SqlInstance)
            $access = Test-TcAccountHasFolderAccess -Path $Root -Accounts $accounts
            $who = ($accounts -join ' and ')
            if ($null -eq $access) {
                $results.Add((New-TcCheckResult -Check 'SQL Server service account access' -Status Warn -Detail "Could not confirm whether $who can read and write '$Root'." -Action "Grant $who Modify on -Root. SqlThinClone does not change root ACLs."))
            }
            elseif ($access) {
                $results.Add((New-TcCheckResult -Check 'SQL Server service account access' -Status Pass -Detail "$who appears to have read/write access on '$Root' or its parent." -Action ''))
            }
            else {
                $results.Add((New-TcCheckResult -Check 'SQL Server service account access' -Status Fail -Detail "$who does not appear to have read/write access on '$Root'." -Action "Grant $who Modify on -Root (and inheritance to child folders). SqlThinClone does not change root ACLs."))
            }
        }
        catch {
            $results.Add((New-TcCheckResult -Check 'SQL Server service account access' -Status Warn -Detail "Could not read the SQL Server service account: $($_.Exception.Message)" -Action 'Confirm the login can read sys.dm_server_services, then grant the service account Modify on -Root. The module does not change root ACLs.'))
        }
    }

    $dbatools = Test-TcDbatoolsAvailable
    $sqlPackage = Test-TcCommandAvailable $SqlPackagePath
    if ($IncludeMasking) {
        if ($dbatools) {
            $results.Add((New-TcCheckResult -Check 'dbatools' -Status Pass -Detail 'dbatools is installed.' -Action ''))
        }
        else {
            $results.Add((New-TcCheckResult -Check 'dbatools' -Status Fail -Detail 'dbatools is not installed. Masking discovery uses Invoke-DbaDbPiiScan and New-DbaDbMaskingConfig.' -Action 'Install dbatools, or omit -IncludeMasking if this host will not scan for personal data.'))
        }
        if ($sqlPackage) {
            $results.Add((New-TcCheckResult -Check 'SqlPackage' -Status Pass -Detail "Found $SqlPackagePath." -Action ''))
        }
        else {
            $results.Add((New-TcCheckResult -Check 'SqlPackage' -Status Fail -Detail "SqlPackage was not found at '$SqlPackagePath'. Scripted image builds need it for BACPAC export and import." -Action 'Install Microsoft SqlPackage and pass -SqlPackagePath, or omit -IncludeMasking if this host will not run -PostRestoreScript builds.'))
        }
    }
    else {
        if ($dbatools) {
            $results.Add((New-TcCheckResult -Check 'dbatools' -Status Pass -Detail 'dbatools is installed.' -Action ''))
        }
        else {
            $results.Add((New-TcCheckResult -Check 'dbatools' -Status Skip -Detail 'dbatools is not installed. It is only needed to scan for personal data before masking.' -Action 'Install dbatools if you will generate masking configs, or re-run with -IncludeMasking to treat this as required.'))
        }
        if ($sqlPackage) {
            $results.Add((New-TcCheckResult -Check 'SqlPackage' -Status Pass -Detail "Found $SqlPackagePath." -Action ''))
        }
        else {
            $results.Add((New-TcCheckResult -Check 'SqlPackage' -Status Skip -Detail "SqlPackage was not found at '$SqlPackagePath'. Ordinary image builds do not need it." -Action 'Install Microsoft SqlPackage before a -PostRestoreScript build, or re-run with -IncludeMasking to treat this as required.'))
        }
    }

    }
    catch {
        $results.Add((New-TcCheckResult -Check 'Preflight' -Status Fail -Detail $_.Exception.Message -Action 'Re-run Test-SqlThinClonePrerequisites after correcting the reported host or path problem. The command does not change the machine.'))
    }

    return $results.ToArray()
}

#endregion

Export-ModuleMember -Function Repair-SqlThinClone, New-SqlThinCloneImage, New-SqlThinClone, Get-SqlThinClone, Remove-SqlThinClone, Remove-SqlThinCloneImage, Publish-SqlThinCloneImage, New-SqlThinCloneMaskScript, Mount-SqlThinClone, Register-SqlThinCloneStartupTask, Suspend-SqlThinClone, Watch-SqlThinCloneLibrary, Test-SqlThinClonePrerequisites
