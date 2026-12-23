# SqlThinClone

Writable copies of a SQL Server database in seconds, each taking a few megabytes instead of a full copy of the data.

Ten developers who each need their own copy of a 500 GB database normally need 5 TB of disk and hours of restores. With thin clones they share one read-only 500 GB image, and each clone stores only the pages it changes.

> **v0.5.0-rc.2** is for lab evaluation. Read the [RC2 release notes](RELEASE-v0.5.0-rc.2.md) before upgrading. RC1 masked images may retain original values in database metadata. Rebuild from trusted backups before distributing a masked image. This is an independent project unaffiliated with Redgate.

Read the [technical adoption guide](ADOPTION.md) for the local architecture, worked examples, trade-offs and pilot checklist. The [completed qualification report](RC2-QUALIFICATION.md) covers the tested module and the final recovery checks. Shared-parent SMB cloning remains experimental.

## Upgrading to v0.5

Stop other writers and scheduled tasks before upgrading. Back up each catalog and the library metadata. Upgrade **all** writers and restart any running watcher with the new module before resuming operations. A v0.4 writer ignores the new locks and reservation states. Existing catalog entries without a state are treated as ready. The first successful write adds schema version 1.

Use one absolute local root per host and a separate, trusted library directory. Keep the same paths when running under a scheduled account. Restrict write access to module files, catalog, task scripts and library metadata to trusted operators and the accounts that need it. The module does not harden these ACLs for you.

- Executing commands serialize changes through an exclusive file handle on `.sqlthinclone.lock` in the root and, when needed, the shared library. Writers acquire the local lock first. The empty file can remain after a run. Do not delete it. A busy writer can time out after 30 seconds of retries. Long restores and publishes can delay other operations, including the watcher.
- Catalog writes use a unique temporary file and replace the existing catalog with a backup of the previous version in `catalog.json.bak`. A malformed catalog or unknown schema stops the operation. Reconcile a backup with actual disks and markers before restoring it. It can predate a new dependency.
- Clone creation reserves the local name and records a library marker if required before creating the child disk. The local state changes from `Reserved` to `Ready` after attachment and file checks. A shared marker records the reservation, while the local catalog holds the current state.
- Removal checks the expected host, paths, mounted disk and SQL database files before detaching an existing database. New clones also record the expected file names. Older clones use the expected database folder. Avoid simultaneous manual SQL or disk changes. The locks coordinate cooperating module commands only.

## How it works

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
- Free space for the original database files plus 64 MiB of image headroom, and space for clone growth. The 64 MiB minimum for starting a child is only a preflight check. Scripted builds need additional space for staging, export, import and temporary files.
- Databases with data and log files only (no FILESTREAM or full-text catalogs yet), and images up to 2 TB

## Quick start

```powershell
Import-Module .\SqlThinClone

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

To process a staging copy, supply `-PostRestoreScript .\mask.sql` (`GO` separators are supported). Scripted builds use a logical transfer. See [Masking personal data](#masking-personal-data).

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

An image can be published to a **library**: a folder, normally on a file share, that any SQL Server host can clone from. Each host reads unchanged pages from the shared image over the network and writes its changes to its own local differencing disk.

```powershell
# On the server that built the image: copy it to the library (dry run first, as always)
Publish-SqlThinCloneImage -Name AW -Root S:\SqlThinClone -Library \\files\SqlImages -Execute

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
Register-SqlThinCloneStartupTask -Account 'RAF\gmsa_thinclone$' -SqlInstance . -Root S:\SqlThinClone -Execute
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
Suspend-SqlThinClone -Root S:\SqlThinClone -Library \\files\SqlImages -Execute
```

That takes each clone's database offline cleanly, detaches its disk and records (in `<Root>\suspended`) that SqlThinClone did it. Verify suspension before restarting the file server. The remount task retries every five minutes. Check its log and database state after the share returns.

**2. Unplanned outages: the watcher.** The `SqlThinClone watch` task checks every 5 seconds that each library's file server answers on its SMB port. After two misses in a row it takes that library's clones offline and marks them suspended, before SQL Server reads through a dropped disk; the remount task brings them back once the share answers. This is a race it can lose (a read can still get there first), which is why there is a third layer. If a SQL check fails before suspension is recorded, the watcher retries while the outage continues. Only events are logged, to `<Root>\logs\watch-*.log`.

**3. The safety net.** If, after a clone's disk is back in place, SQL Server refuses to take an `ONLINE` database offline and online, the run records it in `<Root>\restart-needed\<clone>.txt` and fails, saying SQL Server needs restarting, on every run until SQL Server has restarted; the record then clears itself. Register the task with `-RestartSqlServer` to have it restart the service (and SQL Agent) itself. That disconnects every database on the instance, so use it only on a server that is there for clones.

## Lab test

Run this on a Windows SQL Server VM before trusting the tool with anything real. Use a sample database such as AdventureWorks, never production data.

- [x] Dry run of `New-SqlThinCloneImage`: the plan reads correctly and nothing is created under `C:\SqlThinClone`
- [x] Build the image; record how long the restore takes and the size of `AW.vhdx`
- [x] Record the image's hash: `Get-FileHash C:\SqlThinClone\images\AW.vhdx`
- [x] Create two clones; time each one and record the size of each clone file
- [x] Both clones attached at once, so the disk-signature collision handling works
- [x] Update a table in `dev_alice`; the same rows in `dev_bob` are unchanged
- [x] The image hash is unchanged after writing to the clones
- [x] `Remove-SqlThinCloneImage` refuses while the clones exist
- [x] Remove both clones, then the image; nothing is left mounted (`Get-Disk`) and no folders are left under `mounts`
- [x] Restart the server with a clone attached, then check the disk remounts and the database comes back online
- [x] Cut the power mid-write; every acknowledged write is still there afterwards

## Lab results

### v0.5.0-rc.1 qualification, 22 December 2026

On Windows Server 2022 and SQL Server 2025 build 17.0.1165.4, a managed account without SQL sysadmin created a clone on SQL2 from a fresh SQL1 image built with `-CloneOperator`. The account had local administrator rights. Attempts to write the shared parent and manifest were denied. A separate read-only lock test failed before catalog reservation.

During a 40-second interruption of SQL2 SMB traffic to SQL1, the watcher took the clone offline. The first scheduled recovery reported SQL error 823 and left the clone in `RECOVERY_PENDING`. The next scheduled attempt resumed it about nine minutes after connectivity returned. No one started recovery manually and SQL Server did not restart.

All 206 acknowledged transactions matched the independent client journal, including their payloads. Transaction 207 had no acknowledgement and was absent. A new write, checkpoint, readback and full `DBCC CHECKDB` passed. Treat error 823 as a storage incident and investigate it even if recovery succeeds. One run gives no guarantee for other outages.

The 126 self-tests and 28 reliability checks passed on both Windows PowerShell 5.1 and Linux PowerShell.

### v0.5 preview qualification, 22 December 2026

Both Windows Server 2022 lab hosts ran SQL Server 2025 build 17.0.1165.4. Separate TCP queries between hosts confirmed Kerberos in both directions. The local and SMB lab tests each created two writable clones, verified isolation and parent protection, ran `DBCC CHECKDB` on both and removed them. The 126 self-tests and 26 reliability checks passed on Linux PowerShell.

Two hosts then started creating a clone with the same name against one shared image about 13 ms apart. Each retained its own marker and data. Holding SQL1's marker open forced removal to fail after disk deletion. The catalog retained `Removing`. Retrying cleared SQL1's entry without disrupting SQL2. After SQL2 rebooted, the v0.5 startup task running under a managed service account automatically recovered its clone from `RECOVERY_PENDING`. Its test row and `CHECKDB` passed.

**An unexpected SMB outage interrupted an active write.** During a controlled interruption of SQL2's SMB traffic to SQL1, the watcher detected two missed checks. SQL Server reported an unavailable transaction log, the writer lost its session and Windows logged a delayed-write error. The watcher took the clone offline. After connectivity returned, the operator triggered the remount task. The clone resumed without restarting SQL Server, its existing row survived and `CHECKDB` passed. This test did not establish whether every in-flight write survived. For planned outages use [suspension](#when-the-library-share-goes-away) first.

After cleanup the shared parent SHA-256 matched the original and no clone markers remained. The test used elevated credentials for provisioning. The remount and watcher results cover the managed account only.

#### StackOverflow2013 timing sample

One SQL2 lab run used a 51.53 GiB database and the same compressed, checksummed backup on local storage for both paths. A conventional restore with checksum verification took 390.6 s. Building a reusable image took 241.4 s and produced a 50.25 GiB parent. The three writable clones were created sequentially and kept online together.

| Operation | Creation time | Initial child VHDX | After writes to clone 1 |
|---|---:|---:|---:|
| Clone 1 | 7.01 s | 36 MiB | 196 MiB |
| Clone 2 | 3.62 s | 36 MiB | 36 MiB |
| Clone 3 | 3.09 s | 36 MiB | 36 MiB |

The write test inserted 8,192 rows with an 8,000-byte character column into a new table on clone 1 and issued a checkpoint. All 8,192 rows were present and a full `DBCC CHECKDB` passed on clone 1. The table was absent from both siblings. Sizes are guest-visible VHDX file lengths. They exclude the parent, backup, VM snapshots and host filesystem overhead.

A bounded aggregate over Posts returned the same count and score sum on all four databases. The median of five repeats after the first query was 80 ms on the conventional restore and 69, 65 and 78 ms on the clones. These are single-run lab observations with uncontrolled caches and different restore paths. They do not establish a general query speed advantage.

### v0.5 reliability preview, 21 December 2026

On SQL1 (SQL Server build 17.0.1165.4), the live test restored a CloneTest backup to a new image, attached two writable VHDX clones and confirmed both reached `Ready`. The parent removal preview refused deletion. A probe table created in one clone was absent from the other. Both clones passed `DBCC CHECKDB`. Removal left the test catalog empty.

A separate test published a fresh image into a library folder on SQL1. With a real VHDX attached, the test forced the orphaned-user check to throw. The clone remained `Reserved`, its marker blocked parent removal, and `Repair-SqlThinClone` promoted it to `Ready`. The recovered database passed `DBCC CHECKDB`. Removing it cleared both the marker and the local clone entry. This run accessed the library through a local path.

On SQL2, Windows PowerShell passed all 126 self-tests and 26 reliability checks. Those suites simulate SQL and disk operations. In a separate live test, SQL2 (SQL Server build 17.0.1000.7) attached two writable clones of the same image on SQL1 over SMB. The parent deletion guard, isolation probe and DBCC CHECKDB passed. Removing both clones left the local test catalog empty and no shared markers. The local Windows administrator initially lacked access to the SQL1 share. The successful run used an elevated domain account with share access and SQL sysadmin rights.

After SQL2 removed the clones, SQL1 verified that the published parent image had the same SHA-256 digest as before testing (`1CF9B481415D635748D7F8AED0CCED6F238EBF12E7168CAE058CA693C3AA310A`). SQL1 then removed the disposable library image, its manifest and empty marker folder, and the local test image and catalog entry. Test logs and working directories were retained.

### Earlier releases

December 2026, on a VirtualBox VM: SQL Server 2025 CU11 on Windows Server 2022, 10 vCPU and 10 GB RAM, data on a dynamically allocated virtual disk. The engine runs as a gMSA.

| | AdventureWorks2022 | StackOverflow2013 |
|---|---|---|
| Backup | 200 MB | 13.9 GB (compressed, copy-only) |
| Build the image (restore into a new VHDX) | 15 s | 735 s |
| Image file | 420 MB | 51,460 MB |
| Create a clone | 3.1 s and 2.5 s | 10.3 s and 3.6 s |
| Clone file after attach | 36 MB each | 36 MB each |
| Remove a clone | about 4.5 s | 6.6 s and 4.6 s |

Clone time does not grow with the size of the database: a clone is a new differencing disk, a mount and an attach.

A clone of the 50 GB database holds 106.5 million rows, and `DBCC CHECKDB` on it came back clean in 307 s.

**Across servers:** an AdventureWorks image published to a share on sql1 (8 s, 420 MB) was cloned on sql1 in 5.7 s and on sql2 in 42.7 s, each clone 36 MB. A write in sql1's clone did not appear in sql2's, `DBCC CHECKDB` on sql2's clone (reading the image over the network) was clean, the library listed both hosts' clones, deleting the image was refused until both were removed, and the image's hash was unchanged. Why the first clone on sql2 took longer than on sql1 has not been investigated yet.

**Masking** (run later on a rebuilt lab: SQL Server 2025 with the December 2026 security update, build 17.0.1165.4, not CU11)**:** a test database of 20,000 fake people (names, emails, phones, NI numbers, addresses, card numbers, plus NI numbers, emails and names hidden in columns called `Ref2`, `Col7` and `Notes`). dbatools' scan found all 13 personal-data columns, including the hidden ones, plus one false alarm (`Product.ProductId`). Its generated config proposed masking every column, keys included. With a reviewed config, dbatools masked about 14,000 rows in 25 minutes before the run was stopped; the generated T-SQL script masked all 50,000 rows, rebuilt the tables and emptied the log in 6.3 s. Afterwards: no masked value equal to its original except one phone number that was already in the 07700 900xxx range; all NI numbers, phone numbers and card numbers (Luhn) valid in shape; no orphaned rows; emails shared between tables still matched (10,002 before and after); `DBCC CHECKDB` clean. A byte search for 25 sample originals found all 25 in the unmasked image file and none in the masked image file. A script listing a primary-key column was refused before changing anything.

**Restarts** (v0.4, same rebuilt lab): two clones on sql1 and a clone of the library image on sql2, each with a probe row, and the start-up task registered on both as a gMSA. Each case was checked with the remount log, the database state, the probe rows and `DBCC CHECKDB`.

| Case | Result |
|---|---|
| Restart sql1 | Both clones `RECOVERY_PENDING` to `ONLINE` 1 minute after start-up (the task waited for SQL Server); probe rows intact; CHECKDB clean |
| Restart sql2 | Library clone remounted the same way |
| sql1 (the library) restarting under sql2's clone, no watcher, five times | Windows dropped the clone's disk each time. Four times the remount task reattached it and cycled the database with nothing else restarted. Once SQL Server kept the dead files open and reads failed with "device not ready" until the SQL Server service was restarted; CHECKDB clean afterwards. The failed reads were not recorded in `msdb.dbo.suspect_pages`, so that can't serve as a health check |
| Restart-needed handling | flagged clone failed every run with the message; with `-RestartSqlServer` the run restarted SQL Server and the clone came back; a flag older than SQL Server's last start cleared itself |
| `Suspend-SqlThinClone`, then restarting sql1 | database offline and disk detached; a remount run during the outage left it alone (2.9 s, no hang on the dead share); the 5-minute run resumed it once the share was back; CHECKDB clean |
| Watcher, sql1 restarted twice while sql2 read the clone | share missed about 18 s after the restart began; clone offline 12–14 s later; no read failed; resumed by the 5-minute run; CHECKDB clean |
| Watcher, sql1 powered off while sql2 read the clone | share missed after 11 s; taking the clone offline took 56 s, waiting for reads stuck on the dead share; no read failed; resumed after sql1 came back |
| A clone taken `OFFLINE` on purpose, through two restarts | disk remounted, database left `OFFLINE` |
| The 5-minute timer | fired every 5 minutes, across restarts; only runs that changed something kept a log |
| Power cut on sql1 while inserting into a clone | 4,760 inserts acknowledged before the cut, all 4,760 present afterwards; CHECKDB clean |

The first runs found bugs that are now fixed: the task started 10 seconds after boot, before the gMSA could log on, so it never ran; after the power cut `Mount-DiskImage` said "Access is denied" until diskpart replayed the disk's log; and a start-up trigger's repeats only begin after the next restart, so the 5-minute runs are a timer of their own.

Every check in the list above passed for both databases. Both clones of a database were attached at once (Windows gave the second disk a new signature), a table created in one clone did not appear in the other, and the image's hash was the same before and after. Hashing the 51 GB image with `Get-FileHash` took about two hours on this VM, so it is a lab check, not something to run routinely.

## Recovering from a failed run

A plan stops on a PowerShell error and reports the failed step. Completed external changes can survive a failure. Start by checking the local catalog on the affected host.

```powershell
Get-SqlThinClone -Root S:\SqlThinClone | Format-Table Kind, Name, State, Path
```

| Local clone state | What to do |
|---|---|
| Reserved | If the database is already attached and online, preview `Repair-SqlThinClone`. It checks the recorded parent, shared marker if applicable, disk mount and SQL file paths before marking the clone ready. It does not re-run the orphaned-user check. |
| Ready | Use `Mount-SqlThinClone` for normal remount and startup recovery. If a removal guard fails, inspect the actual SQL files and mount before proceeding. |
| Removing | Resolve the reported error, then retry `Remove-SqlThinClone`. It tolerates an already detached database or an already deleted disk. |

```powershell
Repair-SqlThinClone -Root S:\SqlThinClone -Name dev_alice
Repair-SqlThinClone -Root S:\SqlThinClone -Name dev_alice -Execute
```

To discard a partial clone, preview `Remove-SqlThinClone` and add `-Execute` only if its changes can be lost. Both incomplete states keep the parent protected and are skipped by automatic remount and suspension. If the mount cannot be verified or the name now belongs to a different database, stop and resolve the mismatch manually.

For a failed **image build**, verify ownership of any staging or image database and detach it before dismounting its disk. Inspect the staging folder, backup and VHDX before clearing incomplete artifacts. A failed publish can leave a library VHDX without a manifest. Verify there are no dependants before manual cleanup. Automatic rollback of image builds and publishes is outside this release.

## Not yet built

These are what a product such as Redgate SQL Clone adds on top of the core technique:

- **A library share that doesn't drop clones.** A share that goes away takes every remote clone's disk with it (see [When the library share goes away](#when-the-library-share-goes-away)). A continuously available (clustered) share might avoid that; it is untested.
- **Library performance and permissions** at scale: many hosts, large images, and narrower share rights than the lab used.
- **Masking beyond the supported rules**, and a check that re-scans a masked image to prove no personal data is left.
- **Self-service:** owners, expiry dates, quotas, a web UI or API.
- **TDE-encrypted databases** (certificates must exist on each instance), FILESTREAM and full-text.
- **Linux and containers,** where LVM or ZFS snapshots would replace VHDX.

## Tests

For an elevated, disposable Windows lab the following regression uses a **synthetic** fixture. The base folder must already exist and be writable by the operator and SQL Server. It scans both images for known markers and checks relationships in a clone. Omit `-Execute` for a preview.

```powershell
.\tests\Invoke-MaskingRegression.ps1 -BaseFolder T:\PrivateFixture -SqlPackagePath "C:\Program Files\SqlPackage\SqlPackage.exe" -Execute
```

Offline tests:

```powershell
pwsh -NoProfile -File .\tests\Invoke-SelfTest.ps1
pwsh -NoProfile -File .\tests\Invoke-ReliabilityTest.ps1
```

The self-tests need no SQL Server, no Windows and no extra modules. They cover naming and quoting, the file layout taken from `RESTORE FILELISTONLY`, the generated T-SQL and `diskpart` text, the catalog, the delete guards (run against dummy files), the masking script generator, the choice of clones to remount and what is done to each, and the guarantee that a dry run changes nothing.

The reliability suite runs two PowerShell processes against a temporary catalog. It uses test doubles for SQL Server and disk commands, including a failed post-attach check and a failed disk deletion. GitHub Actions runs both suites on Linux and Windows PowerShell 7 and Windows PowerShell 5.1.

### Live Windows lab

Use an elevated shell on an isolated SQL host. The following examples require a local full backup readable by SQL Server on the first host and an existing published test image on the second. Replace the paths with your lab values. Omit `-Execute` to preview the generated names.

```powershell
# SQL1
.\tests\Invoke-LabTest.ps1 -BackupPath D:\Backups\AdventureWorks2022.bak -BaseFolder S:\TC05Tests -Execute
# SQL2
.\tests\Invoke-LabTest.ps1 -Library \\SQL1\SqlImages -ImageName AW -BaseFolder S:\TC05Tests -Execute
```

Each invocation uses a unique root and creates two clones. It checks the parent deletion guard in dry-run mode, writes a probe table in just one clone, checks isolation and runs `DBCC CHECKDB` on both clones. A successful run removes the test clones and any locally built image, retaining the test directory and catalog for inspection. A failure leaves artifacts for diagnosis. The script never deletes the supplied shared image.


### Numbered writes during an outage

Use a disposable clone on an isolated lab host with the watcher and remount tasks running. Check that delayed durability is not forced. Choose a new journal path on independent local storage. The writer creates `dbo.TcOutageProbe` and stops at the first SQL exception. It leaves the table and journal for inspection.

```powershell
.\tests\Invoke-OutageProbe.ps1 -Mode Write -Database LabClone -Journal C:\Lab\run1.txt
# In a separate session, interrupt only the test SMB connection while writes are in progress.
# Restore connectivity and wait for the scheduled task to recover the database.
.\tests\Invoke-OutageProbe.ps1 -Mode Reconcile -Database LabClone -Journal C:\Lab\run1.txt
```

The client flushes a record before each attempt and after SQL acknowledges commit. Reconciliation checks the run ID, consecutive transaction numbers and payloads. An unacknowledged final attempt can be present or absent. Investigate its outcome before retrying. Check the watcher and remount logs separately and run a full `DBCC CHECKDB`. The probe itself never changes connectivity or starts a task.
