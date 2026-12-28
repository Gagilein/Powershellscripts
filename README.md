# Powershellscripts

## PowerShell Scripts

| Script | Description |
| --- | --- |
| [`CleanUpRepo`](CleanUpRepo) | Cleans untracked and ignored files from the current Git repository. It previews the proposed deletions, honors exclusions configured in `CleanUpRepo.props` or supplied with `-Exclude`, checks for files in use, and prompts for confirmation before deleting. Use `-All` to bypass exclusions. |
