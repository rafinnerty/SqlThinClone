# SqlThinClone

Writable copies of a SQL Server database in seconds, each taking a few megabytes instead of a full copy of the data.

Ten developers who each need their own copy of a 500 GB database normally need 5 TB of disk and hours of restores. With thin clones they share one read-only 500 GB image, and each clone stores only the pages it changes.

> **Status: v0.4, proof of concept.** The logic that needs no SQL Server or Windows disks is covered by self-tests (126 passing). The disk and attach steps have passed a full run in a Windows lab (SQL Server 2025 on Windows Server 2022) with AdventureWorks and a 50 GB StackOverflow database, clones on a second server from a shared image, masked images, and clones surviving restarts and power cuts; see [Lab results](#lab-results). Not affiliated with Redgate; SQL Clone is their product, and this is a from-scratch build of the same core technique.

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

1. **Image.** A VHDX virtual disk is created, formatted, and the backup is restored into it. An optional script runs against the restored database (for example to mask personal data). The database is detached, the disk dismounted, and the file marked read-only.
2. **Clone.** A *differencing* VHDX is created with the image as its parent. Windows reads unchanged blocks from the parent and writes changes to the clone's own file.
3. **Attach.** The SQL Server service account and service SID are granted access to the clone's `.vhdx` file, the disk is mounted to a folder (no drive letter), the same identities are granted access to the database folder, and the database is attached.

   The grant on the `.vhdx` file matters: a disk mounted with `Mount-DiskImage` takes its device permissions from the file's ACL. Without it, SQL Server fails with operating system error 5 (access denied) even when it has full control of the folder. The lab run found this.
4. **Remove.** The database is detached, the disk dismounted and the clone's file deleted. The image and other clones are untouched.

It uses only what ships with Windows: `diskpart` to create the virtual disks, the Storage cmdlets to mount them, and `System.Data.SqlClient` to talk to SQL Server. No Hyper-V role and no extra PowerShell modules.

## Safe by default

Every command that changes something is a **dry run unless you add `-Execute`**. A dry run prints each step with the exact T-SQL and `diskpart` command it would run.

Other guards:
- An image cannot be deleted while any clone depends on it.
- Only files listed in the catalog, and inside the tool's own `images` or `clones` folders, are ever deleted.
- The image file is marked read-only once built.
- Names are checked (a letter, then letters, digits or underscores), and all T-SQL is quoted and escaped.

## Requirements

- Windows Server 2016 or later, or Windows 10 or later, on the SQL Server host
- Windows PowerShell 5.1 or PowerShell 7, run as Administrator (mounting disks needs it)
- SQL Server 2012 or later on the same machine, and a login with `sysadmin` (restore, attach, detach). The tool reads the service account from `sys.dm_server_services`, so a gMSA or virtual account works without extra setup.
- Free space for the image (the full size of the database's files) plus whatever each clone writes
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
Get-SqlThinClone | Format-Table Kind, Name, Image, SizeMB, Clones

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

To change data before anyone sees it, pass a script: `-PostRestoreScript .\mask.sql` (`GO` separators are supported). It runs on a staging copy outside the image; the result is backed up and restored into the image, so values the script overwrote can't be recovered from the image file. See [Masking personal data](#masking-personal-data).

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
New-SqlThinCloneImage -Name SalesMasked -SqlInstance . -BackupPath D:\Backups\Sales.bak -PostRestoreScript .\mask-sales.sql -Execute
```

dbatools finds personal data well but masks one row at a time (about 10 rows a second in the lab), and an interrupted run leaves a half-masked database. The generated script instead:

- masks each table with **one UPDATE, in one transaction**: everything or nothing;
- **refuses to start** if a listed column is missing or is part of a primary key, unique constraint or foreign key;
- picks realistic fakes by a **salted hash** of the original, so the same value always gets the same fake within a run (joins on masked values still match), while the salt is new each run and never stored;
- keeps shapes: names, emails `@example.com`, phone numbers in Ofcom's drama range (07700 900xxx), UK-style postcodes, Luhn-valid card numbers starting 4000, dates shifted by 1 to 365 days, and any `Format` you give;
- keeps NULLs NULL, cuts values to the column length, then rebuilds the masked tables and empties the log.

Supported rules: `Name`/`Person` first, last and full name; `Internet/Email`, `Internet/UserName`; `Phone/PhoneNumber`; `Person/DateOfBirth` and `Date/*`; `Address/StreetAddress`, `City`, `ZipCode`; `Finance/CreditCardNumber`; `Lorem/*` (free text becomes a neutral sentence); any rule with a `Format` or a `StaticValue`. Anything else is refused by name rather than guessed.

**Why staging matters:** masking inside the image left 18 of 25 sample originals readable in the image file (in freed pages and the log), where a sysadmin on a dev server could read them with `DBCC PAGE`. Masking a staging copy and building the image from its backup left none.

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

The markers let any host see every dependant, so `Remove-SqlThinCloneImage -Library` refuses while a clone exists anywhere, with no central database. `Remove-SqlThinClone` deletes its marker; if the share is unreachable at that moment it warns, and the marker must be deleted by hand.

Things to know:
- **Permissions.** The lab used a share with Full access for Domain Admins (who ran the tool) and Read for Domain Computers. Narrower setups are untested.
- **The share must stay up.** Every clone on every host reads from it. If it goes away for more than a moment, Windows drops those clones' disks. See [When the library share goes away](#when-the-library-share-goes-away) for what SqlThinClone does about that, and put the library on reliable storage on the same LAN as the clone hosts (Redgate gives the same advice for SQL Clone). Clones of a local image are unaffected.
- **Speed.** Reads of unchanged data cross the network, so the share's disk and link matter. Writes stay local.
- **Versions.** Each host's SQL Server must be the same version as the one that built the image, or newer.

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

After a power cut, Windows' own `Mount-DiskImage` refuses a clone disk with "Access is denied" until the disk's internal log has been replayed. When that happens the module attaches and detaches the disk once with `diskpart`, which replays the log, and then mounts it as usual.

## When the library share goes away

A clone of a library image reads its unchanged data from the share. When the share goes away, Windows drops the clone's disk after a short while, and SQL Server is not told: the database still says `ONLINE`, but every read of data that isn't in memory fails with error 823 ("device not ready"). Two things can then happen:

- Usually, once the disk is reattached, SQL Server can take the database offline and online again, and it is back.
- Sometimes SQL Server keeps the dropped disk's files open. It can then no longer take the database offline, put it in `EMERGENCY` mode or read it, because each of those first reads through the dead files, and only restarting the SQL Server service lets go. In the lab this happened once in five outages without the watcher. Redgate SQL Clone has the same problem and the same fix: their support article for error 21 says to restart SQL Server on the clone host.

SqlThinClone works in three layers.

**1. Planned work on the share's server: suspend first.** On each host with clones of the library:

```powershell
Suspend-SqlThinClone -Root S:\SqlThinClone -Library \\files\SqlImages -Execute
```

That takes each clone's database offline cleanly, detaches its disk and records (in `<Root>\suspended`) that SqlThinClone did it. Restart the file server; within 5 minutes of the share answering again, the remount task reattaches the disks and brings the databases online. Nothing can get stuck, because SQL Server has no files open on the share.

**2. Unplanned outages: the watcher.** The `SqlThinClone watch` task checks every 5 seconds that each library's file server answers on its SMB port. After two misses in a row it takes that library's clones offline and marks them suspended, before SQL Server reads through a dropped disk; the remount task brings them back once the share answers. This is a race it can lose (a read can still get there first), which is why there is a third layer. Only events are logged, to `<Root>\logs\watch-*.log`.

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

Commands stop at the first failed step and say which one. The steps before it are not undone automatically. To tidy up by hand:

1. `Get-DiskImage -ImagePath <the .vhdx>`; if it shows `Attached`, run `Dismount-DiskImage -ImagePath <the .vhdx>`.
2. If a database was attached, detach it in SSMS or with `sp_detach_db`.
3. Delete the `.vhdx` file and the empty folder under `mounts`.
4. Run `Get-SqlThinClone`; an entry is only added to the catalog by the last step, so a failed run leaves none.

If the server stops after an image is built (it is in the catalog and its file is read-only), the image is complete and can be used as it is.

## Not yet built

These are what a product such as Redgate SQL Clone adds on top of the core technique:

- **A library share that doesn't drop clones.** A share that goes away takes every remote clone's disk with it (see [When the library share goes away](#when-the-library-share-goes-away)). A continuously available (clustered) share might avoid that; it is untested.
- **Library performance and permissions** at scale: many hosts, large images, and narrower share rights than the lab used.
- **Masking beyond the supported rules**, and a check that re-scans a masked image to prove no personal data is left.
- **Self-service:** owners, expiry dates, quotas, a web UI or API.
- **TDE-encrypted databases** (certificates must exist on each instance), FILESTREAM and full-text.
- **Linux and containers,** where LVM or ZFS snapshots would replace VHDX.
- **Locking,** so two people running commands at once can't corrupt the catalog.

## Tests

```powershell
pwsh -NoProfile -File .\tests\Invoke-SelfTest.ps1
```

The self-tests need no SQL Server, no Windows and no extra modules. They cover naming and quoting, the file layout taken from `RESTORE FILELISTONLY`, the generated T-SQL and `diskpart` text, the catalog, the delete guards (run against dummy files), the masking script generator, the choice of clones to remount and what is done to each, and the guarantee that a dry run changes nothing.
