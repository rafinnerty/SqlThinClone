# SqlThinClone v0.5.0-rc.1

Release candidate for evaluation on disposable SQL Server databases.

## Changes since preview.1

- The watcher retries a failed SQL check during an ongoing outage. Once it holds the catalog lock, it checks that the clone still has the same reservation and has not already been suspended.
- `New-SqlThinCloneImage -CloneOperator 'DOMAIN\account'` supports a trusted clone operator distinct from the image builder. It checks the Windows login on the builder, sets the restored database owner before detach and grants Modify and Change permissions on the detached database files. This avoids two failures seen in the lab, an access denial on the MDF and a mismatch between the owner recorded in master and the database's dbo SID.
- `tests/Invoke-OutageProbe.ps1` records numbered writes in an independent journal and checks their IDs, run and payloads after recovery. It leaves network control to the lab operator.
- Regression tests cover retrying a failed SQL probe and rejecting an unqualified operator name. The manifest identifies the RC and points to the SqlThinClone repository.

## Upgrade

Stop all writers, including scheduled tasks. Save your catalogs and library metadata. Install the same module on every writer, verify the module paths in scheduled tasks and restart the watchers. For a v0.4 upgrade, read [the upgrade instructions](ADOPTION.md#upgrading-to-v05) before enabling writes.

For a separate provisioning identity, follow [restricted provisioning](README.md#restricted-provisioning) and build a new image. The option changes ownership of the restored copy and grants access to its data. It requires a trusted operator and an existing Windows login. It does not update old images or grant share rights. Keep old parents until all dependent children have been removed.

## Limits

The watcher can lose a race with storage failure. Plan maintenance with `Suspend-SqlThinClone`. Check application transaction outcomes after unexpected disconnects before retrying. Some outages may require a SQL service restart, which affects the entire instance. Keep backups independent of the clone library.

## Qualification

All 126 self-tests and 28 reliability checks passed under both Windows PowerShell 5.1 and Linux PowerShell. A managed account without SQL sysadmin created and removed a cross-host clone. Writes to the shared parent and manifest were denied and the parent hash remained unchanged.

During an SMB interruption the first scheduled recovery logged SQL error 823. The next scheduled retry succeeded without restarting SQL Server, about nine minutes after connectivity returned. All 206 acknowledged transactions survived. The unacknowledged transaction 207 was absent. A fresh write and full integrity check passed. See [earlier lab history](ADOPTION.md#earlier-lab-history) for scope and limitations.
