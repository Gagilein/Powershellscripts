# CleanUpRepo

`CleanUpRepo.ps1` removes untracked and ignored files from the Git repository in the current working directory. It is intended to remove generated build output and other disposable files; it does not remove tracked files.

> **Warning:** This script permanently deletes files. Review the preview carefully before confirming. Use `-All` only when you intend to ignore every configured exclusion.

## Requirements

- Windows and PowerShell.
- Git available on `PATH`.
- Location of the script available on `PATH`.
- Run the script with the target Git repository as the current working directory. The script location does not determine which repository is cleaned.

The lock check uses the Windows Restart Manager API (`rstrtmgr.dll`). If it reports that a file to be removed is in use, the script displays the responsible application and stops. Close the application and run the script again.

## How cleanup works

1. The script previews the candidates using `git clean -xfdn` (`-x` includes ignored files, `-f` forces the cleanup, and `-d` includes directories).
2. It filters out configured exclusions and displays the items that would be removed.
3. It checks the files selected for deletion for reported file locks.
4. It asks for confirmation. Enter lowercase `y` to proceed; any other input cancels the cleanup.
5. It deletes the selected untracked and ignored files, while preserving exclusions.

Tracked files are not cleanup candidates. Empty directories can also be removed when Git reports them as cleanup candidates.

## Usage

Run from the root of the repository to clean:

```powershell
.\CleanUpRepo.ps1
```

You can also call the script by its path, provided the target repository is still the current directory:

```powershell
& "C:\Tools\CleanUpRepo\CleanUpRepo.ps1" -DetailLevel Summary
```

### Parameters

| Parameter | Description |
| --- | --- |
| `-Exclude <string[]>` | Adds file extensions, filename patterns, or directory names to the configured exclusions. Separate multiple command-line values with commas. |
| `-DetailLevel <string>` | Sets the preview verbosity to `Summary`, `Folder`, or `Full`; overrides the value in the props files. |
| `-All` | Ignores all exclusions from props files and `-Exclude`, and removes all untracked and ignored cleanup candidates. |

Examples:

```powershell
.\CleanUpRepo.ps1 -Exclude "log", ".user", "vs/"
.\CleanUpRepo.ps1 -Exclude "*.log", "obj/" -DetailLevel Folder
.\CleanUpRepo.ps1 -All
```

An exclusion without a wildcard is treated as a file extension: `suo` becomes `*.suo` and `.user` becomes `*.user`. Patterns beginning with `*` are used as filename patterns. A directory exclusion must end in `/` or `\`; its name is matched against directory segments throughout the repository. For example, `obj/` excludes directories named `obj` at any depth.

## Preview detail levels

- **`Summary`** — groups affected files and empty folders by top-level item and shows their counts.
- **`Folder`** — groups files by their direct parent folder; individual files at the repository root are listed separately. Empty folders are listed separately.
- **`Full`** — lists each file and empty folder individually. This is the default when no detail level is configured.

The preview contains only items not excluded by the active settings.

## Configuration: `CleanUpRepo.props`

The script reads `CleanUpRepo.props` from its own directory and, when present, from the target repository root. The exclusions from both files are combined. The detail-level precedence is:

1. `-DetailLevel` on the command line
2. Repository-root `CleanUpRepo.props`
3. Script-directory `CleanUpRepo.props`
4. `Full` if no value is configured

The props file is XML. Set the preview detail level and add one or more `CleanUpExclude` entries in a `<Project>` element:

```xml
<Project>
  <PropertyGroup>
    <CleanUpDetailLevel>Summary</CleanUpDetailLevel>
  </PropertyGroup>
  <PropertyGroup>
    <CleanUpExclude>*.suo;*.user;obj/;.vs/</CleanUpExclude>
    <CleanUpExclude>*.log</CleanUpExclude>
  </PropertyGroup>
</Project>
```

Within an exclusion entry, separate multiple values with semicolons or commas. Alternatively, use one `CleanUpExclude` element per value. Command-line `-Exclude` values are added to the configured exclusions; duplicates are removed. `-All` bypasses all of them.

## Files

- `CleanUpRepo.ps1` — cleanup implementation, preview, lock check, confirmation, and deletion.
- `CleanUpRepo.props` — default preview detail level and exclusion settings.
- `CleanUpRepo.md` — this documentation.

## License

MIT
