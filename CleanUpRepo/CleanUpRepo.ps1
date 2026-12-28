<#
.SYNOPSIS
    Cleans untracked and ignored files in the current Git repository after checking for file locks.

.DESCRIPTION
    Performs a safe cleanup using 'git clean -xfd'. Before deleting anything, it checks in a fast
    batch call if any affected files are currently locked by running applications (such as Visual Studio)
    and aborts if locks are found.
    Reads default settings from 'CleanUpRepo.props' (in the script directory and/or current repository)
    and merges/overrides them with command-line parameters.

.PARAMETER Exclude
    Additional file extensions or directory names to exclude from deletion (e.g., "*.suo", ".user", "obj/").
    Directories must end with '/' or '\'. Duplicates are automatically removed.

.PARAMETER All
    Ignores all 'CleanUpRepo.props' exclusions and any -Exclude parameters, deleting everything via 'git clean -xfd'.

.PARAMETER DetailLevel
    Controls the preview verbosity before deletion. Valid values: 'Summary', 'Folder', 'Full'.
    Overrides <CleanUpDetailLevel> from 'CleanUpRepo.props'.
	
	Summary:	

	Displays only the affected top-level folders or individual files along with the number of files in each (e.g., Directory/ (1,420 files), .vs/ (84 files)).

	Folder:

	Groups the files by direct subfolder (e.g., /Directory/src/bin/ (18 files))

	Full:

	Displays the items to be deleted individually down to the file, e.g., /Directory/src/file.cs

.EXAMPLE
    .\CleanUpRepo.ps1
    Cleans the repository using the exclusions and detail level configured in 'CleanUpRepo.props'.

.EXAMPLE
    .\CleanUpRepo.ps1 -Exclude "*.log", "vs/" -DetailLevel Summary
    Adds "*.log" and "vs/" to the configured exclusions and shows a top-level summary preview.

.EXAMPLE
    .\CleanUpRepo.ps1 -All
    Ignores all exclusions and deletes everything in the repository.
#>

param (
    [string[]]$Exclude = @(),

    [switch]$All,

    [string]$DetailLevel = "",

    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$UnknownArgs
)

# Check for incorrectly entered parameters -> Display script help 
if ($UnknownArgs.Count -gt 0) {
    Write-Host "ERROR: Unknown parameter(s) provided: $($UnknownArgs -join ' ')" -ForegroundColor White -BackgroundColor Red
    Write-Host ""
    Get-Help $PSCommandPath -Detailed
    exit 1
}

# Helper functions for reading the CleanUpRepo.props file 
function Get-PropsExcludes {
    param ([string]$PropsPath)
    $Items = @()
    if (Test-Path $PropsPath -PathType Leaf) {
        try {
            [xml]$Xml = Get-Content -Path $PropsPath -Raw
            foreach ($Node in $Xml.SelectNodes("//CleanUpExclude")) {
                if (-not [string]::IsNullOrWhiteSpace($Node.InnerText)) {
                    $Items += $Node.InnerText -split '[;,]'
                }
            }
            foreach ($Node in $Xml.SelectNodes("//Exclude")) {
                if (-not [string]::IsNullOrWhiteSpace($Node.InnerText)) {
                    $Items += $Node.InnerText -split '[;,]'
                }
            }
        } catch {
            Write-Warning "Could not parse props file '$PropsPath': $_"
        }
    }
    return $Items
}

function Get-ConfiguredDetailLevel {
    param ([string[]]$ConfigPaths)
    foreach ($Path in $ConfigPaths) {
        if (Test-Path $Path -PathType Leaf) {
            try {
                [xml]$Xml = Get-Content -Path $Path -Raw
                $Node = $Xml.SelectSingleNode("//CleanUpDetailLevel")
                if ($Node -and -not [string]::IsNullOrWhiteSpace($Node.InnerText)) {
                    return $Node.InnerText.Trim()
                }
            } catch {
                Write-Warning "Could not parse props file '$Path': $_"
            }
        }
    }
    return "Full"
}

# Performance-Optimized Batch Testing (Windows Restart Manager API) 
Add-Type -TypeDefinition @"
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;

public class LockInfo {
    public int ProcessId;
    public string AppName;
}

public class FileLockUtil {
    [StructLayout(LayoutKind.Sequential)]
    struct RM_UNIQUE_PROCESS {
        public int dwProcessId;
        public System.Runtime.InteropServices.ComTypes.FILETIME ProcessStartTime;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct RM_PROCESS_INFO {
        public RM_UNIQUE_PROCESS Process;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 256)]
        public string strAppName;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 64)]
        public string strServiceShortName;
        public int ApplicationType;
        public uint AppStatus;
        public uint TSSessionId;
        [MarshalAs(UnmanagedType.Bool)]
        public bool bRestartable;
    }

    [DllImport("rstrtmgr.dll", CharSet = CharSet.Unicode)]
    static extern int RmStartSession(out uint pSessionHandle, int dwSessionFlags, string strSessionKey);

    [DllImport("rstrtmgr.dll")]
    static extern int RmEndSession(uint pSessionHandle);

    [DllImport("rstrtmgr.dll", CharSet = CharSet.Unicode)]
    static extern int RmRegisterResources(uint pSessionHandle, uint nFiles, string[] rgsFilenames, uint nApplications, [In] RM_UNIQUE_PROCESS[] rgApplications, uint nServices, string[] rgsServiceNames);

    [DllImport("rstrtmgr.dll")]
    static extern int RmGetList(uint dwSessionHandle, out uint pnProcInfoNeeded, ref uint pnProcInfo, [In, Out] RM_PROCESS_INFO[] rgAffectedApps, ref uint lpdwRebootReasons);

    public static List<LockInfo> WhoIsLockingBatch(string[] paths) {
        List<LockInfo> results = new List<LockInfo>();
        if (paths == null || paths.Length == 0) return results;

        uint handle;
        string key = Guid.NewGuid().ToString();

        if (RmStartSession(out handle, 0, key) != 0) return results;

        try {
            if (RmRegisterResources(handle, (uint)paths.Length, paths, 0, null, 0, null) != 0) return results;

            uint pnProcInfoNeeded = 0, pnProcInfo = 0, lpdwRebootReasons = 0;
            int res = RmGetList(handle, out pnProcInfoNeeded, ref pnProcInfo, null, ref lpdwRebootReasons);

            if (res == 234) { // ERROR_MORE_DATA
                RM_PROCESS_INFO[] processInfo = new RM_PROCESS_INFO[pnProcInfoNeeded];
                pnProcInfo = pnProcInfoNeeded;
                if (RmGetList(handle, out pnProcInfoNeeded, ref pnProcInfo, processInfo, ref lpdwRebootReasons) == 0) {
                    for (int i = 0; i < pnProcInfo; i++) {
                        results.Add(new LockInfo {
                            ProcessId = processInfo[i].Process.dwProcessId,
                            AppName = processInfo[i].strAppName
                        });
                    }
                }
            }
        } finally {
            RmEndSession(handle);
        }
        return results;
    }
}
"@

# Load Main Script & Configuration
$RepoPath = $PWD.Path
Set-Location $RepoPath

$ScriptDir   = Split-Path -Parent $PSCommandPath
$GlobalProps = Join-Path $ScriptDir "CleanUpRepo.props"
$LocalProps  = Join-Path $RepoPath "CleanUpRepo.props"

# Determine level of detail (Priority: 1. Parameter -DetailLevel -> 2. Local .props -> 3. Global .props -> 4. "Full")
$ValidLevels = @("Summary", "Folder", "Full")
$ActiveDetailLevel = if (-not [string]::IsNullOrWhiteSpace($DetailLevel)) {
    $DetailLevel
} else {
    Get-ConfiguredDetailLevel -ConfigPaths @($LocalProps, $GlobalProps)
}

if ($ActiveDetailLevel -notin $ValidLevels) {
    Write-Host "ERROR: Invalid DetailLevel '$ActiveDetailLevel'. Allowed values: $($ValidLevels -join ', ')" -ForegroundColor White -BackgroundColor Red
    Write-Host ""
    Get-Help $PSCommandPath -Detailed
    exit 1
}

Write-Host "Clean up!!! for $RepoPath and all subdirectories." -ForegroundColor Green
Write-Host "Preview detail level: $ActiveDetailLevel" -ForegroundColor Cyan

$HasExclusions        = $false
$ExcludedFilePatterns = @()
$ExcludedDirNames     = @()

if ($All) {
    if ($Exclude.Count -gt 0) {
        Write-Host "Parameter -All specified: Ignoring -Exclude and CleanUpRepo.props!" -ForegroundColor Magenta
    } else {
        Write-Host "Parameter -All specified: Ignoring CleanUpRepo.props!" -ForegroundColor Magenta
    }
} else {
    $RawExcludes = @()
    $RawExcludes += Get-PropsExcludes -PropsPath $GlobalProps
    if ($LocalProps -ne $GlobalProps) {
        $RawExcludes += Get-PropsExcludes -PropsPath $LocalProps
    }
    $RawExcludes += $Exclude

    foreach ($Raw in $RawExcludes) {
        $Trimmed = $Raw.Trim()
        if ([string]::IsNullOrWhiteSpace($Trimmed)) { continue }

        if ($Trimmed.EndsWith("/") -or $Trimmed.EndsWith("\")) {
            $CleanDirName = $Trimmed.TrimEnd('/', '\')
            if (-not [string]::IsNullOrWhiteSpace($CleanDirName)) {
                $ExcludedDirNames += $CleanDirName
            }
        } else {
            if ($Trimmed.StartsWith("*")) { $ExcludedFilePatterns += $Trimmed }
            elseif ($Trimmed.StartsWith(".")) { $ExcludedFilePatterns += "*$Trimmed" }
            else { $ExcludedFilePatterns += "*.$Trimmed" }
        }
    }

    $ExcludedFilePatterns = @($ExcludedFilePatterns | Select-Object -Unique)
    $ExcludedDirNames     = @($ExcludedDirNames | Select-Object -Unique)
    $HasExclusions        = ($ExcludedFilePatterns.Count -gt 0) -or ($ExcludedDirNames.Count -gt 0)

    if ($ExcludedFilePatterns.Count -gt 0) {
        Write-Host "Excluded file patterns: $($ExcludedFilePatterns -join ', ')" -ForegroundColor Cyan
    }
    if ($ExcludedDirNames.Count -gt 0) {
        Write-Host "Excluded directories:   $($ExcludedDirNames -join ', ')" -ForegroundColor Cyan
    }
}

function Test-IsExcluded {
    param ([string]$FullPath)

    $FileName = Split-Path $FullPath -Leaf

    # Check file patterns (e.g., *.suo)
    foreach ($Pattern in $ExcludedFilePatterns) {
        if ($FileName -like $Pattern) { return $true }
    }

    # Check for folder patterns in the relative path (e.g., obj or .vs)
    if ($ExcludedDirNames.Count -gt 0) {
        $RelPath = if ($FullPath.StartsWith($RepoPath, [System.StringComparison]::OrdinalIgnoreCase)) {
            $FullPath.Substring($RepoPath.Length).TrimStart('\', '/')
        } else {
            $FullPath.TrimStart('\', '/')
        }
        $PathSegments = $RelPath -split '[/\\]'
        $DirsToCheck = if (Test-Path $FullPath -PathType Container) { $PathSegments } else { $PathSegments[0..($PathSegments.Count - 2)] }

        foreach ($DirSegment in $DirsToCheck) {
            foreach ($ExDir in $ExcludedDirNames) {
                if ($DirSegment -like $ExDir) { return $true }
            }
        }
    }

    return $false
}


# Retrieve & filter all Git items (including empty directories)
$DryRunOutput = git clean -xfdn

if (-not $DryRunOutput) {
    Write-Host "Nothing to clean up!" -ForegroundColor Green
    exit 0
}

$FilesToDelete     = [System.Collections.Generic.List[string]]::new()
$EmptyDirsToDelete = [System.Collections.Generic.List[string]]::new()
$ProtectedDirs     = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)

foreach ($Line in $DryRunOutput) {
    $RelativePath = $Line -replace "^Would remove ", ""
    $FullPath = Join-Path $RepoPath $RelativePath

    if (Test-Path $FullPath -PathType Container) {
        $AllFilesInDir = @(Get-ChildItem -Path $FullPath -Recurse -File -Force)
        $HasExcludedFile = Test-IsExcluded $FullPath

        if ($AllFilesInDir.Count -eq 0) {
            # Completely empty folders (such as empty "bin" directories)
            if (-not $HasExcludedFile) {
                $EmptyDirsToDelete.Add($FullPath)
            }
        } else {
            foreach ($F in $AllFilesInDir) {
                if (Test-IsExcluded $F.FullName) {
                    $HasExcludedFile = $true
                } else {
                    $FilesToDelete.Add($F.FullName)
                }
            }
        }

        if ($HasExcludedFile) {
            $CleanRelDir = $RelativePath.TrimEnd('/', '\')
            [void]$ProtectedDirs.Add($CleanRelDir)
        }
    } elseif (Test-Path $FullPath -PathType Leaf) {
        if (-not (Test-IsExcluded $FullPath)) {
            $FilesToDelete.Add($FullPath)
        }
    }
}

if (($FilesToDelete.Count -eq 0) -and ($EmptyDirsToDelete.Count -eq 0)) {
    Write-Host "Nothing to clean up (all matching items are excluded)!" -ForegroundColor Green
    exit 0
}

# Show preview based on detail level (files = yellow, empty folders = gray)
Write-Host "The following items will be deleted ($($FilesToDelete.Count) file(s), $($EmptyDirsToDelete.Count) empty folder(s)):" -ForegroundColor Green

switch ($ActiveDetailLevel) {
    "Full" {
        foreach ($File in $FilesToDelete) {
            $RelDisplay = $File.Substring($RepoPath.Length).TrimStart('\', '/')
            Write-Host "Would remove $RelDisplay" -ForegroundColor Yellow
        }
        foreach ($Dir in $EmptyDirsToDelete) {
            $RelDisplay = $Dir.Substring($RepoPath.Length).TrimStart('\', '/').TrimEnd('\', '/') + "/"
            Write-Host "Would remove $RelDisplay (empty folder)" -ForegroundColor Gray
        }
    }
    "Folder" {
        $GroupedByDir = $FilesToDelete | Group-Object {
            $Rel = $_.Substring($RepoPath.Length).TrimStart('\', '/')
            $Parent = Split-Path $Rel -Parent
            if ([string]::IsNullOrEmpty($Parent)) { $Rel } else { "$Parent/" }
        }
        foreach ($Group in ($GroupedByDir | Sort-Object Name)) {
            if ($Group.Name.EndsWith("/")) {
                Write-Host "Would remove $($Group.Name) ($($Group.Count) file(s))" -ForegroundColor Yellow
            } else {
                Write-Host "Would remove $($Group.Name)" -ForegroundColor Yellow
            }
        }
        foreach ($Dir in ($EmptyDirsToDelete | Sort-Object)) {
            $RelDisplay = $Dir.Substring($RepoPath.Length).TrimStart('\', '/').TrimEnd('\', '/') + "/"
            Write-Host "Would remove $RelDisplay (empty folder)" -ForegroundColor Gray
        }
    }
    "Summary" {
        $AllPreviewItems = @()
        foreach ($File in $FilesToDelete) {
            $Rel = $File.Substring($RepoPath.Length).TrimStart('\', '/')
            $Parts = $Rel -split '[/\\]'
            $AllPreviewItems += [PSCustomObject]@{ Top = if ($Parts.Count -gt 1) { "$($Parts[0])/" } else { $Parts[0] }; IsDir = $false }
        }
        foreach ($Dir in $EmptyDirsToDelete) {
            $Rel = $Dir.Substring($RepoPath.Length).TrimStart('\', '/').TrimEnd('\', '/')
            $Parts = $Rel -split '[/\\]'
            $AllPreviewItems += [PSCustomObject]@{ Top = "$($Parts[0])/"; IsDir = $true }
        }

        foreach ($Group in ($AllPreviewItems | Group-Object Top | Sort-Object Name)) {
            if ($Group.Name.EndsWith("/")) {
                $FileCnt = ($Group.Group | Where-Object { -not $_.IsDir }).Count
                $DirCnt  = ($Group.Group | Where-Object { $_.IsDir }).Count
                $Details = @()
                if ($FileCnt -gt 0) { $Details += "$FileCnt file(s)" }
                if ($DirCnt -gt 0)  { $Details += "$DirCnt empty folder(s)" }

                # Only empty folders -> Gray; as soon as there is at least 1 file -> Yellow
                $Color = if ($FileCnt -eq 0) { "Gray" } else { "Yellow" }
                Write-Host "Would remove $($Group.Name) ($($Details -join ', '))" -ForegroundColor $Color
            } else {
                Write-Host "Would remove $($Group.Name)" -ForegroundColor Yellow
            }
        }
    }
}

# Batch Check for Locked Files
$LockingInfos = [FileLockUtil]::WhoIsLockingBatch($FilesToDelete.ToArray())

if ($LockingInfos.Count -gt 0) {
    $LockedApps = @()
    $UniqueProcInfos = $LockingInfos | Group-Object ProcessId | ForEach-Object { $_.Group[0] }

    foreach ($Info in $UniqueProcInfos) {
        if (-not $Info.ProcessId) { continue }

        $Proc = Get-Process -Id $Info.ProcessId -ErrorAction SilentlyContinue
        $WindowTitle = if ($Proc) { $Proc.MainWindowTitle } else { "" }
        $DisplayName = if (-not [string]::IsNullOrWhiteSpace($Info.AppName)) { $Info.AppName } elseif ($Proc) { $Proc.ProcessName } else { "Unknown" }

        if ([string]::IsNullOrWhiteSpace($WindowTitle)) {
            $CimProc = Get-CimInstance Win32_Process -Filter "ProcessId = $($Info.ProcessId)" -ErrorAction SilentlyContinue
            if ($CimProc -and $CimProc.ParentProcessId) {
                $ParentProc = Get-Process -Id $CimProc.ParentProcessId -ErrorAction SilentlyContinue
                if ($ParentProc -and $ParentProc.MainWindowTitle) {
                    $WindowTitle = "$($ParentProc.MainWindowTitle) (via $($Proc.ProcessName))"
                }
            }
        }

        if ([string]::IsNullOrWhiteSpace($WindowTitle)) {
            $ProcName = if ($Proc) { $Proc.ProcessName } else { "System" }
            $WindowTitle = "(Background process: $ProcName)"
        }

        $LockedApps += [PSCustomObject]@{
            App         = $DisplayName
            WindowTitle = $WindowTitle
            PID         = $Info.ProcessId
        }
    }

    Write-Host "`nCANCEL: Some files are still in use by the following application(s):" -ForegroundColor White -BackgroundColor Red
    $LockedApps | Format-Table -AutoSize | Out-String | Write-Host -ForegroundColor Yellow
    Write-Host "Please save your work, close the affected instance and run the script again." -ForegroundColor Red
    exit 1
}

# Confirmation Prompt
Write-Host "`nContinue with Cleanup and delete files (Y / N)? " -ForegroundColor Black -BackgroundColor Red -NoNewline
$Confirmation = Read-Host

if ($Confirmation -ne "y") {
    Write-Host "CleanUp is canceled!" -ForegroundColor Green
    exit 0
}

# Perform Deletion
Write-Host "Start CleanUp!!!" -ForegroundColor Green

if (-not $HasExclusions) {
    git clean -xfd | ForEach-Object { Write-Host $_ -ForegroundColor Red }
} else {
    $GitExcludeArgs = @()
    foreach ($Pattern in $ExcludedFilePatterns) { $GitExcludeArgs += "-e", $Pattern }
    foreach ($ExDir in $ExcludedDirNames) { $GitExcludeArgs += "-e", $ExDir }
    foreach ($Dir in $ProtectedDirs) { $GitExcludeArgs += "-e", "/$Dir/" }

    git clean -xfd @GitExcludeArgs | ForEach-Object { Write-Host $_ -ForegroundColor Red }

    foreach ($Dir in $ProtectedDirs) {
        $FullDir = Join-Path $RepoPath $Dir
        if (Test-Path $FullDir) {
            Get-ChildItem -Path $FullDir -Recurse -File -Force | Where-Object { -not (Test-IsExcluded $_.FullName) } | ForEach-Object {
                $RelPath = $_.FullName.Substring($RepoPath.Length).TrimStart('\', '/')
                Write-Host "Removing $RelPath" -ForegroundColor Red
                Remove-Item -Path $_.FullName -Force
            }
            Get-ChildItem -Path $FullDir -Recurse -Directory -Force |
                Sort-Object { $_.FullName.Length } -Descending |
                Where-Object { (-not (Test-IsExcluded $_.FullName)) -and (-not (Get-ChildItem -Path $_.FullName -Force)) } |
                ForEach-Object {
                    Remove-Item -Path $_.FullName -Force
                }
        }
    }
}
