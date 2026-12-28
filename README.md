# SqlThinClone

[![PowerShell tests](https://github.com/rafinnerty/SqlThinClone/actions/workflows/test.yml/badge.svg)](https://github.com/rafinnerty/SqlThinClone/actions/workflows/test.yml)

Writable copies of a SQL Server database in seconds, each taking a few megabytes instead of a full copy of the data.

Ten developers who each need their own copy of a 500 GB database normally need **5 TB** of disk and hours of restores. With thin clones they share one read-only 500 GB image, and each clone stores only the pages it changes.

![SqlThinClone demo: creating two writable SQL Server thin clones in seconds, using 36 MB each against a 2 GB base image](docs/demo.gif)

*Demo: host preflight, a dry-run clone plan, then two writable clones created in seconds.*

```text
            full backup
                 │  RESTORE (once)
                 ▼
   ┌────────────────────────────┐
   │ images\AW.vhdx (read-only) │   full copy of the database files
   └────────────────────────────┘
        ▲            ▲            ▲      parent
        │            │            │
 clones\dev_alice  clones\dev_bob  clones\test_ci     differencing VHDX: only changed pages
        │            │            │
   mounted to a folder, then CREATE DATABASE ... FOR ATTACH
```

> **v0.5.0-rc.2** is a technical preview for lab evaluation on Windows SQL Server. Read the [RC2 release notes](RELEASE-v0.5.0-rc.2.md) before upgrading. RC1 masked images may retain original values in database metadata. Rebuild from trusted backups before distributing a masked image. This is an independent project unaffiliated with Redgate.

## Quick start

Run elevated Windows PowerShell on the SQL Server host. Commands that change disks or databases print a plan until you add `-Execute`.

```powershell
Import-Module .\SqlThinClone

# Check this host before the first -Execute. Read-only; prints Pass/Warn/Fail.
Test-SqlThinClonePrerequisites -Root D:\SqlThinClone -SqlInstance . |
    Format-Table Check, Status, Detail, Action

# 1. Review the plan for building an image. Nothing changes.
New-SqlThinCloneImage -Name AW -SqlInstance . -BackupPath D:\Backups\AdventureWorks2022.bak

# 2. Build it.
New-SqlThinCloneImage -Name AW -SqlInstance . -BackupPath D:\Backups\AdventureWorks2022.bak -Execute

# 3. Two clones, a few seconds each.
New-SqlThinClone -Name dev_alice -ImageName AW -SqlInstance . -Execute
New-SqlThinClone -Name dev_bob   -ImageName AW -SqlInstance . -Execute

# 4. See what exists and how much disk each clone uses.
Get-SqlThinClone | Format-Table Kind, Name, Image, State, SizeMB, Clones

# 5. Clean up.
Remove-SqlThinClone -Name dev_alice -Execute
Remove-SqlThinClone -Name dev_bob -Execute
Remove-SqlThinCloneImage -Name AW -Execute
```

Everything lives under `C:\SqlThinClone` by default (`-Root` changes it):

```text
C:\SqlThinClone\
  catalog.json          images, clones and which image each clone depends on
  images\AW.vhdx        read-only images
  clones\dev_alice.vhdx differencing disks
  mounts\dev_alice\db\  where each clone's files appear while attached
```

Guided walkthroughs: [`demo/Start-Demo.ps1`](demo/Start-Demo.ps1) for a local image, and [`demo/Start-CrossHostDemo.ps1`](demo/Start-CrossHostDemo.ps1) for a shared library. To process a staging copy, supply `-PostRestoreScript .\mask.sql` (`GO` separators are supported). Scripted builds use a logical transfer. See [Masking personal data](#masking-personal-data).

Upgrade, lock and catalog details, plus earlier preview history, live in the [adoption guide](ADOPTION.md).

## Results

Lab observations from Windows Server 2022, SQL Server 2025 and Hyper-V. They do not predict disk latency, concurrency or recovery time on another host. Full method and limits: [RC2 qualification](RC2-QUALIFICATION.md).

| Check | Observed result |
|---|---|
| Clone creation | About **1.3–7 s**. RC2 median creation was 1.34 s and 1.23 s over 25 lifecycle cycles on two hosts. A 51.53 GiB `StackOverflow2013` sample created clones in 3.09–7.01 s. |
| Initial clone size | About **36 MiB** per child of that 51.53 GiB image. Writes stay in the child; siblings stay at the initial size until they change pages. |
| Lifecycle | **25** create, write, read, `CHECKDB` and removal cycles per host. Parent hashes were unchanged. |
| Abrupt guest power cut | **577/577** acknowledged transactions and payloads survived one SQL2 power cut. The last unacknowledged transaction was absent. Physical host failure was not tested. |
| Masking | **0** residual original emails in the RC2 masked image, against **5,000** in the unmasked control. Joins still matched. A marker scan cannot certify anonymisation. |

The large `StackOverflow2013` timing sample was measured before RC2 and has not been repeated on the RC2 package. Shared-parent SMB cloning remains experimental.

## How it works

1. **Image.** For a normal build, restore the backup into a VHDX. With `-PostRestoreScript`, restore to a private staging database and transfer its processed schema and data into fresh files as described below. Detach the database, dismount the disk and mark the image read-only.
2. **Clone.** A *differencing* VHDX is created with the image as its parent. Windows reads unchanged blocks from the parent and writes changes to the clone's own file.
3. **Attach.** The SQL Server service account and service SID are granted access to the clone's `.vhdx` file, the disk is mounted to a folder (no drive letter), the same identities are granted access to the database folder, and the database is attached.

   The grant on the `.vhdx` file matters: a disk mounted with `Mount-DiskImage` takes its device permissions from the file's ACL. Without it, SQL Server fails with operating system error 5 (access denied) even when it has full control of the folder. The lab run found this.
4. **Remove.** The database is detached, the disk dismounted and the clone's file deleted. The image and other clones are untouched.

Ordinary images use Windows `diskpart`, the Storage cmdlets and `System.Data.SqlClient`. Scripted image builds also require [Microsoft SqlPackage](https://learn.microsoft.com/en-us/sql/tools/sqlpackage/sqlpackage-download) on the builder.

## Safe by default

Commands that provision, repair, mount and remove databases default to a dry run. Inspect the plan before adding `-Execute`. For scripted builds, the final database collation and import details depend on the live staging database.

Other guards:
- An image cannot be deleted while any clone depends on it.
- Local VHDX removal requires a catalog entry and the expected image or clone path.
- The image file is marked read-only once built.
- Names are checked (a letter, then letters, digits or underscores), and all T-SQL is quoted and escaped.

## Requirements

- Windows Server 2016 or later, or Windows 10 or later, on the SQL Server host
- Windows PowerShell 5.1 or PowerShell 7, run as Administrator (mounting disks needs it)
- SQL Server 2012 or later on the same machine, and a login with `sysadmin` for image creation. See [restricted provisioning](#restricted-provisioning) for a separate clone operator. The tool reads the service account from `sys.dm_server_services`, so a gMSA or virtual account works without extra setup.
- `-Root` on a local NTFS volume. The SQL Server service account needs Modify on that folder; the module grants clone files and mount folders, and does not change root ACLs. Run `Test-SqlThinClonePrerequisites` to check elevation, `diskpart`, VHDX support, paths, free space and SQL connectivity before `-Execute`.
- Free space for the original database files plus 64 MiB of image headroom, and space for clone growth. The 64 MiB minimum for starting a child is only a preflight check. Scripted builds need additional space for staging, export, import and temporary files.
- Databases with data and log files only (no FILESTREAM or full-text catalogs yet), and images up to 2 TB

## Masking personal data

Masking happens once, when the image is built, so every clone starts with masked data. It has three steps: find the personal data, have a person review the rules, then mask.

```powershell
# 1. Find personal data with dbatools: column names plus patterns in sampled data.
Invoke-DbaDbPiiScan -SqlInstance sql1 -Database Sales
New-DbaDbMaskingConfig -SqlInstance sql1 -Database Sales -Path .\mask

# 2. Review the JSON. Remove every column that isn't personal data (the generated file lists all of them,
#    keys included), and give Random/String columns a Format such as ??######? (? letter, # digit).

# 3. Turn the reviewed rules into one set-based T-SQL script, read it, then build the image with it.
New-SqlThinCloneMaskScript -ConfigPath .\mask\SQL1.Sales.DataMaskingConfig.json -OutFile .\mask-sales.sql
New-SqlThinCloneImage -Name SalesMasked -SqlInstance . -BackupPath D:\Backups\Sales.bak -PostRestoreScript .\mask-sales.sql -SqlPackagePath "C:\Program Files\SqlPackage\SqlPackage.exe" -Execute
```

dbatools finds personal data well but masks one row at a time (about 10 rows a second in the lab), and an interrupted run leaves a half-masked database. The generated script instead:

- masks each table with **one UPDATE, in one transaction**: everything or nothing;
- **refuses to start** if a listed column is missing or is part of a primary key, unique constraint or foreign key;
- picks realistic fakes by a **salted hash** of the original, so the same value always gets the same fake within a run (joins on masked values still match), while the salt is new each run and never stored;
- keeps shapes: names, emails `@example.com`, phone numbers in Ofcom's drama range (07700 900xxx), UK-style postcodes, Luhn-valid card numbers starting 4000, dates shifted by 1 to 365 days, and any `Format` you give;
- keeps NULLs NULL, cuts values to the column length, then rebuilds the masked tables and empties the log.

Supported rules: `Name`/`Person` first, last and full name; `Internet/Email`, `Internet/UserName`; `Phone/PhoneNumber`; `Person/DateOfBirth` and `Date/*`; `Address/StreetAddress`, `City`, `ZipCode`; `Finance/CreditCardNumber`; `Lorem/*` (free text becomes a neutral sentence); any rule with a `Format` or a `StaticValue`. Anything else is refused by name rather than guessed.

**Physical masking in RC2.** A backup of a database after masking can carry original values in optimizer statistics and residual pages. RC2 runs the script outside the image, exports a BACPAC and imports into an empty database with new files. It compares table names and row counts before proceeding. A failed export or import stops the build. It never falls back to a physical restore of processed data.

This applies to every `-PostRestoreScript` build. Use an absolute trusted `-SqlPackagePath` or place `SqlPackage.exe` on PATH. See Microsoft’s [export](https://learn.microsoft.com/en-us/sql/tools/sqlpackage/sqlpackage-export) and [import](https://learn.microsoft.com/en-us/sql/tools/sqlpackage/sqlpackage-import) documentation. Check BACPAC support, schema, permissions and application behaviour on a disposable copy. Expect differences in physical file layout, database options and history. Restrict access to the staging folder, backups, logs and any incomplete output. Review scripts and schema literals for sensitive values. Validate real data independently. The synthetic scan only checks its known markers.

Free text is only as safe as its rule: dbatools flagged the `Notes` column because it contained emails, but would not have flagged notes holding only names. Review free-text columns by eye.

## Sharing images across servers

An image can be published to a **library**: a folder, normally on a file share, that any SQL Server host can clone from. Each host reads unchanged pages from the shared image over the network and writes its changes to its own local differencing disk. Shared-parent cloning is experimental.

```powershell
# On the server that built the image: copy it to the library (dry run first, as always)
Publish-SqlThinCloneImage -Name AW -Root D:\SqlThinClone -Library \\files\SqlImages -Execute

# On any SQL Server host: clone straight from the library
New-SqlThinClone -Name dev_carol -ImageName AW -Library \\files\SqlImages -SqlInstance . -Execute

# See every host's clones of every library image
Get-SqlThinClone -Library \\files\SqlImages | Format-Table Kind, Name, Image, SizeMB, Clones
```

The library holds, for each image:

```text
\\files\SqlImages\
  AW.vhdx          read-only image, the parent of every clone on every host
  AW.json          manifest: file layout and where it was built (written last, so a half-copied image is never offered)
  AW.clones\       one marker per clone, e.g. SQL2.dev_carol.json
```

The markers let any host see every dependant, so `Remove-SqlThinCloneImage -Library` refuses while a clone exists anywhere, with no central database. `Remove-SqlThinClone` deletes its marker; if the share is unreachable, restore connectivity and retry removal. Keep the marker until the child disk is gone.

Things to know:
- **Permissions.** Separate publishing rights from [clone operator permissions](#restricted-provisioning).
- **The share must stay up.** Every clone on every host reads from it. If it goes away for more than a moment, Windows drops those clones' disks. See [When the library share goes away](#when-the-library-share-goes-away) for what SqlThinClone does about that, and put the library on reliable storage on the same LAN as the clone hosts (Redgate gives the same advice for SQL Clone). Clones of a local image are unaffected.
- **Speed.** Reads of unchanged data cross the network, so the share's disk and link matter. Writes stay local.
- **Versions.** Each host's SQL Server must be the same version as the one that built the image, or newer.

### Restricted provisioning

SQL Server can restrict detached data and log files to the login that built the image. If another trusted account provisions clones, name it when building a fresh image on the publisher.

```powershell
New-SqlThinCloneImage -Name AW -SqlInstance . -BackupPath D:\Backups\AW.bak `
    -CloneOperator 'DOMAIN\gmsa_thinclone$' -Execute
```

The operator needs an existing Windows login on both SQL instances. Before detach, the builder makes that login the owner of the restored image database so its internal `dbo` SID matches the operator on attach. This changes the restored copy only. If the login already maps to another database user, resolve that conflict before building the image. After detach, the builder grants Modify and the right to change permissions (`WRITE_DAC`) on each database file inside the image. This lets the operator set SQL Server's file permissions and attach a writable child. Omitting the parameter retains the existing behaviour. Rebuild older images under a new name to change operators. Keep existing parents intact while children depend on them.

- The clone host requires an elevated local administrator for disk operations. The managed SQL login has `CREATE ANY DATABASE`, `ALTER ANY DATABASE` and `VIEW SERVER STATE`. These are powerful server-wide grants. Use a dedicated lab instance.
- Give the clone host computer account Read on the share and image. Give the operator Change on the share, then limit NTFS rights to Read and Execute on the library, Read and Write on the existing `.sqlthinclone.lock` and Modify on the pre-created `<image>.clones` folder and its children. Keep publishing and deletion rights with the publisher. Check effective rights including group membership.
- The operator must be trusted with database contents and all markers in that folder. These ACLs protect against accidental parent changes. An administrator on the publisher can override them. The module does not configure SMB or library ACLs.

## Surviving a restart

Windows doesn't reattach mounted VHDX files after a restart, so without help every clone comes back `RECOVERY_PENDING`. `Mount-SqlThinClone` puts them back: for each clone in the catalog that belongs to this host it reattaches the disk, restores the mount folder and brings the database online, and it leaves clones that are already fine alone. Like everything else, it is a dry run until you add `-Execute`.

`Register-SqlThinCloneStartupTask` runs it automatically, as a group managed service account (gMSA):

```powershell
# Once, on a domain controller: an account whose password Windows manages, usable by the SQL hosts
New-ADServiceAccount -Name gmsa_thinclone -DNSHostName "gmsa_thinclone.$((Get-ADDomain).DNSRoot)" `
    -PrincipalsAllowedToRetrieveManagedPassword 'SQL1$', 'SQL2$'

# On each SQL Server host, with the module installed somewhere permanent
Register-SqlThinCloneStartupTask -Account 'DOMAIN\gmsa_thinclone$' -SqlInstance . -Root D:\SqlThinClone -Execute
```

That adds the account to the local Administrators group (needed to attach disks), gives it a SQL login with `ALTER ANY DATABASE`, `CREATE ANY DATABASE` and `VIEW SERVER STATE`, and registers two tasks: `SqlThinClone remount`, which runs `Mount-SqlThinClone` 1 minute after start-up and every 5 minutes, and `SqlThinClone watch`, which watches library shares (see below). It waits up to 10 minutes for SQL Server and for a library share. The 5-minute runs catch a start-up run whose gMSA logon failed because the domain controller wasn't reachable yet (Windows doesn't retry a failed logon), and clones of a library image whose disk dropped while the share was down. They find healthy clones and change nothing.

What a run does to each clone depends on its database:

| Database | Run |
|---|---|
| `RECOVERY_PENDING` or `SUSPECT` | reattach the disk if needed, then take the database offline and online |
| missing | reattach the disk and attach the database |
| `ONLINE`, disk in place | nothing |
| `ONLINE`, disk gone | reattach the disk, then take the database offline and online |
| `OFFLINE`, `RESTORING`, `RECOVERING`, `EMERGENCY` | reattach the disk if needed and leave the database alone: someone (or SQL Server) is doing something with it |
| suspended by SqlThinClone (below) | nothing while its image is unreachable; once it answers, reattach the disk and bring the database online |

Runs that change nothing keep no log; others log to `<Root>\logs\remount-*.log`, and logs older than 30 days are deleted. For clones of a library image the account also needs read access to the share; in the lab, Read for Domain Computers covered it.

A waiting remount can attach eligible host-owned local disks while the local SQL service is stopped, before SQL Server opens their files. Startup timing varies. When Windows refuses to attach a VHDX after an outage, the fallback uses `diskpart` for log replay and retains the resulting attachment. Inspect disk warnings and validate affected databases even when automatic recovery succeeds.

## When the library share goes away

A clone of a library image reads its unchanged data from the share. When the share goes away, Windows drops the clone's disk after a short while, and SQL Server is not told: the database still says `ONLINE`, but every read of data that isn't in memory fails with error 823 ("device not ready"). Two things can then happen:

- Usually, once the disk is reattached, SQL Server can take the database offline and online again, and it is back.
- Sometimes SQL Server keeps the dropped disk's files open. It can then no longer take the database offline, put it in `EMERGENCY` mode or read it, because each of those first reads through the dead files, and only restarting the SQL Server service lets go. In the lab this happened once in five outages without the watcher. Redgate SQL Clone has the same problem and the same fix: their support article for error 21 says to restart SQL Server on the clone host.

SqlThinClone works in three layers.

**1. Planned work on the share's server: suspend first.** On each host with clones of the library:

```powershell
Suspend-SqlThinClone -Root D:\SqlThinClone -Library \\files\SqlImages -Execute
```

That takes each clone's database offline cleanly, detaches its disk and records (in `<Root>\suspended`) that SqlThinClone did it. Verify suspension before restarting the file server. The remount task retries every five minutes. Check its log and database state after the share returns.

**2. Unplanned outages: the watcher.** The `SqlThinClone watch` task checks every 5 seconds that each library's file server answers on its SMB port. After two misses in a row it takes that library's clones offline and marks them suspended, before SQL Server reads through a dropped disk; the remount task brings them back once the share answers. This is a race it can lose (a read can still get there first), which is why there is a third layer. If a SQL check fails before suspension is recorded, the watcher retries while the outage continues. Only events are logged, to `<Root>\logs\watch-*.log`.

**3. The safety net.** If, after a clone's disk is back in place, SQL Server refuses to take an `ONLINE` database offline and online, the run records it in `<Root>\restart-needed\<clone>.txt` and fails, saying SQL Server needs restarting, on every run until SQL Server has restarted; the record then clears itself. Register the task with `-RestartSqlServer` to have it restart the service (and SQL Agent) itself. That disconnects every database on the instance, so use it only on a server that is there for clones.

## Recovering from a failed run

A plan stops on a PowerShell error and reports the failed step. Completed external changes can survive a failure. Start by checking the local catalog on the affected host.

```powershell
Get-SqlThinClone -Root D:\SqlThinClone | Format-Table Kind, Name, State, Path
```

| Local clone state | What to do |
|---|---|
| Reserved | If the database is already attached and online, preview `Repair-SqlThinClone`. It checks the recorded parent, shared marker if applicable, disk mount and SQL file paths before marking the clone ready. It does not re-run the orphaned-user check. |
| Ready | Use `Mount-SqlThinClone` for normal remount and startup recovery. If a removal guard fails, inspect the actual SQL files and mount before proceeding. |
| Removing | Resolve the reported error, then retry `Remove-SqlThinClone`. It tolerates an already detached database or an already deleted disk. |

```powershell
Repair-SqlThinClone -Root D:\SqlThinClone -Name dev_alice
Repair-SqlThinClone -Root D:\SqlThinClone -Name dev_alice -Execute
```

To discard a partial clone, preview `Remove-SqlThinClone` and add `-Execute` only if its changes can be lost. Both incomplete states keep the parent protected and are skipped by automatic remount and suspension. If the mount cannot be verified or the name now belongs to a different database, stop and resolve the mismatch manually.

For a failed **image build**, verify ownership of any staging or image database and detach it before dismounting its disk. Inspect the staging folder, backup and VHDX before clearing incomplete artifacts. A failed publish can leave a library VHDX without a manifest. Verify there are no dependants before manual cleanup. Automatic rollback of image builds and publishes is outside this release.

Locking, catalog backups and v0.5 upgrade steps are in the [adoption guide](ADOPTION.md#upgrading-to-v05).

## Not yet built

These are what a product such as Redgate SQL Clone adds on top of the core technique:

- **A library share that doesn't drop clones.** A share that goes away takes every remote clone's disk with it (see [When the library share goes away](#when-the-library-share-goes-away)). A continuously available (clustered) share might avoid that; it is untested.
- **Library performance and permissions** at scale: many hosts, large images, and narrower share rights than the lab used.
- **Masking beyond the supported rules**, and a check that re-scans a masked image to prove no personal data is left.
- **Self-service:** owners, expiry dates, quotas, a web UI or API.
- **TDE-encrypted databases** (certificates must exist on each instance), FILESTREAM and full-text.
- **Linux SQL Server hosts and containers,** which this Windows VHDX design does not cover.

## Tests

For an elevated, disposable Windows lab the following regression uses a **synthetic** fixture. The base folder must already exist and be writable by the operator and SQL Server. It scans both images for known markers and checks relationships in a clone. Omit `-Execute` for a preview.

```powershell
.\tests\Invoke-MaskingRegression.ps1 -BaseFolder T:\PrivateFixture -SqlPackagePath "C:\Program Files\SqlPackage\SqlPackage.exe" -Execute
```

Offline tests on Windows:

```powershell
pwsh -NoProfile -File .\tests\Invoke-SelfTest.ps1
pwsh -NoProfile -File .\tests\Invoke-ReliabilityTest.ps1
```

The self-tests cover naming and quoting, the file layout taken from `RESTORE FILELISTONLY`, the generated T-SQL and `diskpart` text, the catalog, the delete guards (run against dummy files), the masking script generator, the choice of clones to remount and what is done to each, `Test-SqlThinClonePrerequisites`, stray library JSON files, the module manifest, and the guarantee that a dry run changes nothing.

The reliability suite runs two PowerShell processes against a temporary catalog. It uses test doubles for SQL Server and disk commands, including a failed post-attach check and a failed disk deletion. GitHub Actions runs both suites on Windows with Windows PowerShell 5.1 and PowerShell 7.

### Live Windows lab

Use an elevated shell on an isolated SQL host. The following examples require a local full backup readable by SQL Server on the first host and an existing published test image on the second. Replace the paths with your lab values. Omit `-Execute` to preview the generated names.

```powershell
# Publisher host
.\tests\Invoke-LabTest.ps1 -BackupPath D:\Backups\AdventureWorks2022.bak -BaseFolder D:\SqlThinCloneTests -Execute
# Second SQL host
.\tests\Invoke-LabTest.ps1 -Library \\SQL1\SqlImages -ImageName AW -BaseFolder D:\SqlThinCloneTests -Execute
```

Each invocation uses a unique root and creates two clones. It checks the parent deletion guard in dry-run mode, writes a probe table in just one clone, checks isolation and runs `DBCC CHECKDB` on both clones. A successful run removes the test clones and any locally built image, retaining the test directory and catalog for inspection. A failure leaves artifacts for diagnosis. The script never deletes the supplied shared image.

### Numbered writes during an outage

Use a disposable clone on an isolated lab host with the watcher and remount tasks running. Check that delayed durability is not forced. Choose a new journal path on independent local storage. The writer creates `dbo.TcOutageProbe` and stops at the first SQL exception. It leaves the table and journal for inspection.

```powershell
.\tests\Invoke-OutageProbe.ps1 -Mode Write -Database LabClone -Journal D:\Lab\run1.txt
# In a separate session, interrupt only the test SMB connection while writes are in progress.
# Restore connectivity and wait for the scheduled task to recover the database.
.\tests\Invoke-OutageProbe.ps1 -Mode Reconcile -Database LabClone -Journal D:\Lab\run1.txt
```

The client flushes a record before each attempt and after SQL acknowledges commit. Reconciliation checks the run ID, consecutive transaction numbers and payloads. An unacknowledged final attempt can be present or absent. Investigate its outcome before retrying. Check the watcher and remount logs separately and run a full `DBCC CHECKDB`. The probe itself never changes connectivity or starts a task.

## Further reading

- [Adoption guide](ADOPTION.md) — upgrade, locks, catalog recovery, pilot checklist and earlier lab history
- [RC2 qualification](RC2-QUALIFICATION.md) — tested module, masking scan, lifecycle cycles and power-cut recovery
- [RC2 release notes](RELEASE-v0.5.0-rc.2.md) and [RC1 release notes](RELEASE-v0.5.0-rc.1.md)
- [MIT licence](LICENSE)

## Licence

SqlThinClone is released under the [MIT License](LICENSE). Copyright (c) 2026 Richard Armstrong-Finnerty.
