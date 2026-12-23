# SqlThinClone v0.5.0-rc.2

Local evaluation candidate for disposable SQL Server databases. Read the [README](README.md) before installing. The [adoption guide](ADOPTION.md) describes the independent local configuration tested on two hosts. This technical preview requires manual installation. It does not update existing images, permanent scheduled tasks or other hosts.

## Upgrade from RC1

Treat existing RC1 masked images and their clones as potentially containing original data. Restrict access, review any earlier distribution and rebuild from trusted backups. Do not overwrite an image that still has children. Validate the new generation before retiring the previous one.

Stop catalog writers and scheduled tasks before changing a live installation. Save the catalog and independent backups. Deploy the same version to every writer of that catalog, verify the task module paths and restart the watcher if in use. After isolated regression testing, both lab hosts were upgraded and passed a coordinated cold restart with active local clones.

## Three changes

1. **Scripted image builds.** RC1 kept physical pages containing original values even after SQL queries returned masked rows. RC2 runs the script on a private staging restore, then uses SqlPackage to export a BACPAC and import into a blank database in a new VHDX. It compares table names and row counts. SqlPackage failures stop the build. There is no physical fallback. The direct restore path for ordinary builds stays available.
2. **Capacity diagnostics.** Image creation checks the virtual size and available storage against the backup file sizes plus 64 MiB. Clone creation checks for at least 64 MiB before making a catalog reservation. Capacity can change during a build. Allow extra room for logical export, temporary files, import and later writes. When mounting, wait briefly for a unique disk number and report the path and available bytes if detection fails.
3. **Startup recovery.** A waiting remount attempts eligible local disks while the SQL service is still stopped. The later SQL validation and recovery path remains in place. The diskpart log replay path keeps its attachment instead of immediately detaching the disk. A scheduler delay or fast SQL startup can still reverse the order. Check logs, database health and transaction outcomes after an interruption.

## New dependency and limits

Every build with `-PostRestoreScript` requires a trusted [Microsoft SqlPackage](https://learn.microsoft.com/en-us/sql/tools/sqlpackage/sqlpackage-download) on the image builder. RC2 was tested with version 170.6.60.2. Supply `-SqlPackagePath` or use a trusted PATH. SqlPackage is not bundled. The Windows-integrated connection targets the same server as the verified local instance and trusts its server certificate.

BACPAC is a logical schema and data format. Validate supported objects, constraints, users, triggers, identity values, database options, filegroups and application behaviour for each workload. An exported definition, literal, unmasked column or unsupported data type can still expose sensitive information. Protect staging and temporary data, including incomplete builds. Use the [synthetic regression](tests/Invoke-MaskingRegression.ps1) plus data-specific checks before release. The marker scan does not certify anonymisation.

Shared storage interruption, clustered storage, full-device power failure and broad compatibility across SQL Server versions remain outside the local RC2 regression. Review the [qualification report](RC2-QUALIFICATION.md) for measured results.
