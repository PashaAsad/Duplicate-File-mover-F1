# === Enhanced Duplicate File Mover - Premium Edition ===
using namespace System.Security.Cryptography
using namespace System.Text
using namespace System.Windows.Forms
using namespace System.Drawing
using namespace System.Media
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Drawing.Design

# === Global Variables ===
$script:startTime = Get-Date
$script:totalFilesScanned = 0
$script:totalFilesMoved = 0
$script:totalFilesSkipped = 0
$script:duplicateFolder = $null
$script:logFilePath = $null
$script:csvLogPath = $null
$script:movedFiles = @()
$script:undoneMoves = @()
$script:isPaused = $false
$script:isCancelled = $false
$script:currentDestinationFolder = $null
$script:totalFilesToProcess = 0
$script:currentFileIndex = 0

# === Enhanced Hash Function ===
function Get-FileHashFast {
    param (
        [string]$filePath,
        [int]$bufferSize = 64KB
    )

    try {
        $md5 = [MD5]::Create()
        $stream = $null
        try {
            $stream = [IO.File]::OpenRead($filePath)
            $buffer = New-Object byte[] $bufferSize
            $bytesRead = 0
            
            while (($bytesRead = $stream.Read($buffer, 0, $bufferSize)) -gt 0) {
                $md5.TransformBlock($buffer, 0, $bytesRead, $null, 0) | Out-Null
            }
            
            $md5.TransformFinalBlock([byte[]]::new(0), 0, 0) | Out-Null
            $hashBytes = $md5.Hash
            return ([BitConverter]::ToString($hashBytes) -replace "-", "").ToLower()
        } finally {
            if ($stream) { $stream.Close() }
            if ($md5) { $md5.Dispose() }
        }
    } catch {
        return $null
    }
}

# === Storage Space Handling Function ===
function Check-StorageSpace {
    param (
        [string]$destinationPath,
        [long]$fileSize,
        [RichTextBox]$logBox
    )
    
    try {
        $drive = [IO.DriveInfo]::new([IO.Path]::GetPathRoot($destinationPath))
        $availableSpace = $drive.AvailableFreeSpace
        
        if ($availableSpace -lt $fileSize) {
            $neededSpace = $fileSize - $availableSpace
            $neededSpaceGB = [Math]::Round($neededSpace / 1GB, 2)
            $availableSpaceGB = [Math]::Round($availableSpace / 1GB, 2)
            
            Add-LogMessage -message "Insufficient space: Need $neededSpaceGB GB, Available: $availableSpaceGB GB" -logBox $logBox -type "Warning"
            
            $result = [MessageBox]::Show(
                "Insufficient storage space!`n`n" +
                "File size: $([Math]::Round($fileSize / 1MB, 2)) MB`n" +
                "Available space: $availableSpaceGB GB`n" +
                "Needed space: $neededSpaceGB GB`n`n" +
                "Would you like to select a different destination folder?",
                "Storage Space Warning",
                [MessageBoxButtons]::YesNo,
                [MessageBoxIcon]::Warning
            )
            
            if ($result -eq [DialogResult]::Yes) {
                $folderBrowser = New-Object FolderBrowserDialog
                $folderBrowser.Description = "Select New Destination Folder"
                $folderBrowser.ShowNewFolderButton = $true
                
                if ($folderBrowser.ShowDialog() -eq [DialogResult]::OK) {
                    $script:currentDestinationFolder = $folderBrowser.SelectedPath
                    $script:duplicateFolder = Join-Path -Path $script:currentDestinationFolder -ChildPath "Duplicates_$(Get-Date -Format 'yyyyMMdd_HHmmss')"
                    
                    if (-not (Test-Path -Path $script:duplicateFolder)) {
                        New-Item -ItemType Directory -Path $script:duplicateFolder -Force | Out-Null
                    }
                    
                    Add-LogMessage -message "New destination folder selected: $script:duplicateFolder" -logBox $logBox -type "Success"
                    return $true
                }
            }
            
            return $false
        }
        
        return $true
    } catch {
        Add-LogMessage -message "Error checking storage space: $($_.Exception.Message)" -logBox $logBox -type "Error"
        return $false
    }
}

# === Enhanced File Organization Functions ===
function Get-SafeFileName {
    param ([string]$fileName)
    
    # Remove or replace invalid characters
    $invalidChars = [IO.Path]::GetInvalidFileNameChars()
    $safeName = $fileName
    
    # Handle Unicode and special characters
    foreach ($char in $invalidChars) {
        $safeName = $safeName.Replace($char, '_')
    }
    
    # Handle other problematic characters
    $problematicChars = @(':', '*', '?', '"', '<', '>', '|')
    foreach ($char in $problematicChars) {
        $safeName = $safeName.Replace($char, '_')
    }
    
    # Remove leading/trailing spaces and dots
    $safeName = $safeName.Trim(' ', '.')
    
    # Limit length
    if ($safeName.Length -gt 200) {
        $extension = [IO.Path]::GetExtension($safeName)
        $nameWithoutExt = [IO.Path]::GetFileNameWithoutExtension($safeName)
        $safeName = $nameWithoutExt.Substring(0, 200 - $extension.Length) + $extension
    }
    
    # Ensure filename is not empty
    if ([string]::IsNullOrWhiteSpace($safeName)) {
        $safeName = "unnamed_file"
    }
    
    return $safeName
}

# === FIXED: Proper folder structure preservation ===
function Get-DestinationPath {
    param (
        [string]$sourceFile,
        [string]$duplicateFolder,
        [string]$rootFolder
    )
    
    $fileName = [IO.Path]::GetFileName($sourceFile)
    $safeFileName = Get-SafeFileName -fileName $fileName
    
    # Get the relative path from root folder to maintain structure
    $relativePath = $sourceFile.Substring($rootFolder.Length).TrimStart('\', '/')
    $relativeDir = [IO.Path]::GetDirectoryName($relativePath)
    
    # Create root folder name for organization
    $rootFolderName = [IO.Path]::GetFileName($rootFolder.TrimEnd('\', '/'))
    
    # Build the full destination path maintaining folder structure
    if ([string]::IsNullOrEmpty($relativeDir) -or $relativeDir -eq '.') {
        # File is directly in root folder
        $subFolder = Join-Path -Path $duplicateFolder -ChildPath $rootFolderName
    } else {
        # File is in subdirectory, maintain the structure
        $subFolder = Join-Path -Path $duplicateFolder -ChildPath $rootFolderName
        $subFolder = Join-Path -Path $subFolder -ChildPath $relativeDir
    }
    
    # Create the directory structure if it doesn't exist
    if (-not (Test-Path -Path $subFolder)) {
        New-Item -ItemType Directory -Path $subFolder -Force | Out-Null
    }
    
    $destinationPath = Join-Path -Path $subFolder -ChildPath $safeFileName
    
    # Handle duplicate names
    $counter = 1
    $originalPath = $destinationPath
    while (Test-Path -Path $destinationPath) {
        $nameWithoutExt = [IO.Path]::GetFileNameWithoutExtension($safeFileName)
        $extension = [IO.Path]::GetExtension($safeFileName)
        $newFileName = "$nameWithoutExt`_$counter$extension"
        $destinationPath = Join-Path -Path $subFolder -ChildPath $newFileName
        $counter++
    }
    
    return $destinationPath
}

# === Logging Functions ===
function Initialize-LogFiles {
    param ([string]$duplicateFolder)
    
    $timestamp = Get-Date -Format "yyyyMMdd_HHmmss"
    $script:duplicateFolder = Join-Path -Path $duplicateFolder -ChildPath "Duplicates_$timestamp"
    $script:logFilePath = Join-Path -Path $script:duplicateFolder -ChildPath "Duplicate_Log.txt"
    $script:csvLogPath = Join-Path -Path $script:duplicateFolder -ChildPath "Duplicate_Log.csv"
    $script:currentDestinationFolder = $duplicateFolder
    
    # Create duplicate folder
    if (-not (Test-Path -Path $script:duplicateFolder)) {
        New-Item -ItemType Directory -Path $script:duplicateFolder -Force | Out-Null
    }
    
    # Initialize CSV log
    $csvHeader = "Timestamp,Action,SourcePath,DestinationPath,FileSize,Hash,Status,ErrorMessage"
    $csvHeader | Out-File -FilePath $script:csvLogPath -Encoding UTF8 -Force
    
    # Initialize text log
    "=== Duplicate File Move Log ===`nStarted at: $(Get-Date)`n" | Out-File -FilePath $script:logFilePath -Encoding UTF8 -Force
}

function Write-CSVLog {
    param (
        [string]$action,
        [string]$sourcePath,
        [string]$destinationPath,
        [long]$fileSize,
        [string]$hash,
        [string]$status,
        [string]$errorMessage = ""
    )
    
    $timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    $csvLine = "$timestamp,$action,`"$sourcePath`",`"$destinationPath`",$fileSize,$hash,$status,`"$errorMessage`""
    $csvLine | Out-File -FilePath $script:csvLogPath -Encoding UTF8 -Append
}

# === Summary Display Function with Beep ===
function Show-Summary {
    param (
        [RichTextBox]$logBox
    )
    
    $elapsed = (Get-Date) - $script:startTime
    $elapsedStr = "{0:hh\:mm\:ss}" -f $elapsed
    
    $summary = @"
=== PROCESSING SUMMARY ===
Total Time: $elapsedStr
Files Scanned: $($script:totalFilesScanned)
Files Moved: $($script:totalFilesMoved)
Files Skipped: $($script:totalFilesSkipped)
Success Rate: $([Math]::Round(($script:totalFilesMoved / [Math]::Max($script:totalFilesScanned, 1)) * 100, 2))%
Destination: $script:duplicateFolder
Log Files: $script:logFilePath, $script:csvLogPath
"@
    
    Add-LogMessage -message $summary -logBox $logBox -type "Success"
    
    # FIXED: Play completion beep sound
    try {
        [System.Console]::Beep(800, 500)  # High pitch beep
        Start-Sleep -Milliseconds 200
        [System.Console]::Beep(600, 500)  # Medium pitch beep
        Start-Sleep -Milliseconds 200
        [System.Console]::Beep(400, 800)  # Low pitch long beep
    } catch {
        # Fallback beep if console beep fails
        [SystemSounds]::Asterisk.Play()
    }
    
    # Show summary dialog
    [MessageBox]::Show($summary, "Processing Complete", [MessageBoxButtons]::OK, [MessageBoxIcon]::Information)
}

# === Enhanced GUI with Modern Design ===
function Show-SimpleGUI {
    # Create main form with gradient background
    $form = New-Object Form
    $form.Text = "🚀 Duplicate File Mover - Premium Edition"
    $form.Size = New-Object Size(800, 700)
    $form.StartPosition = "CenterScreen"
    $form.BackColor = [Color]::FromArgb(240, 248, 255)  # Alice Blue
    $form.FormBorderStyle = "FixedDialog"
    $form.MaximizeBox = $false
    
    # === HEADER SECTION ===
    $headerPanel = New-Object Panel
    $headerPanel.Location = New-Object Point(0, 0)
    $headerPanel.Size = New-Object Size(800, 60)
    $headerPanel.BackColor = [Color]::FromArgb(70, 130, 180)  # Steel Blue
    
    $titleLabel = New-Object Label
    $titleLabel.Text = "🔍 Advanced Duplicate File Manager"
    $titleLabel.Location = New-Object Point(20, 15)
    $titleLabel.Size = New-Object Size(400, 30)
    $titleLabel.Font = New-Object Font("Segoe UI", 16, [FontStyle]::Bold)
    $titleLabel.ForeColor = [Color]::White
    $titleLabel.BackColor = [Color]::Transparent
    
    $versionLabel = New-Object Label
    $versionLabel.Text = "v2.0 Premium"
    $versionLabel.Location = New-Object Point(680, 20)
    $versionLabel.Size = New-Object Size(100, 20)
    $versionLabel.Font = New-Object Font("Segoe UI", 9, [FontStyle]::Italic)
    $versionLabel.ForeColor = [Color]::LightGray
    $versionLabel.BackColor = [Color]::Transparent
    
    $headerPanel.Controls.AddRange(@($titleLabel, $versionLabel))
    
    # === SOURCE FOLDERS SECTION ===
    $sourceGroupBox = New-Object GroupBox
    $sourceGroupBox.Text = "📁 Source Folders (Files to check for duplicates)"
    $sourceGroupBox.Location = New-Object Point(20, 80)
    $sourceGroupBox.Size = New-Object Size(360, 160)
    $sourceGroupBox.Font = New-Object Font("Segoe UI", 10, [FontStyle]::Bold)
    $sourceGroupBox.ForeColor = [Color]::FromArgb(25, 25, 112)  # Midnight Blue
    $sourceGroupBox.BackColor = [Color]::FromArgb(248, 248, 255)  # Ghost White
    
    $sourceList = New-Object ListBox
    $sourceList.Location = New-Object Point(10, 25)
    $sourceList.Size = New-Object Size(260, 100)
    $sourceList.SelectionMode = "MultiExtended"
    $sourceList.BackColor = [Color]::White
    $sourceList.Font = New-Object Font("Consolas", 9)
    
    $addSourceBtn = New-Object Button
    $addSourceBtn.Text = "➕ Add Folder"
    $addSourceBtn.Location = New-Object Point(280, 25)
    $addSourceBtn.Size = New-Object Size(70, 30)
    $addSourceBtn.BackColor = [Color]::FromArgb(60, 179, 113)  # Medium Sea Green
    $addSourceBtn.ForeColor = [Color]::White
    $addSourceBtn.FlatStyle = "Flat"
    $addSourceBtn.Font = New-Object Font("Segoe UI", 9, [FontStyle]::Bold)
    
    $removeSourceBtn = New-Object Button
    $removeSourceBtn.Text = "❌ Remove"
    $removeSourceBtn.Location = New-Object Point(280, 60)
    $removeSourceBtn.Size = New-Object Size(70, 30)
    $removeSourceBtn.BackColor = [Color]::FromArgb(220, 20, 60)  # Crimson
    $removeSourceBtn.ForeColor = [Color]::White
    $removeSourceBtn.FlatStyle = "Flat"
    $removeSourceBtn.Font = New-Object Font("Segoe UI", 9, [FontStyle]::Bold)
    
    $sourceCountLabel = New-Object Label
    $sourceCountLabel.Text = "📊 Count: 0 folders"
    $sourceCountLabel.Location = New-Object Point(10, 130)
    $sourceCountLabel.Size = New-Object Size(150, 20)
    $sourceCountLabel.Font = New-Object Font("Segoe UI", 9)
    $sourceCountLabel.ForeColor = [Color]::FromArgb(105, 105, 105)  # Dim Gray
    
    $sourceGroupBox.Controls.AddRange(@($sourceList, $addSourceBtn, $removeSourceBtn, $sourceCountLabel))
    
    # === REFERENCE FOLDERS SECTION ===
    $refGroupBox = New-Object GroupBox
    $refGroupBox.Text = "📚 Reference Folders (Original files to compare against)"
    $refGroupBox.Location = New-Object Point(400, 80)
    $refGroupBox.Size = New-Object Size(360, 160)
    $refGroupBox.Font = New-Object Font("Segoe UI", 10, [FontStyle]::Bold)
    $refGroupBox.ForeColor = [Color]::FromArgb(25, 25, 112)  # Midnight Blue
    $refGroupBox.BackColor = [Color]::FromArgb(248, 248, 255)  # Ghost White
    
    $refList = New-Object ListBox
    $refList.Location = New-Object Point(10, 25)
    $refList.Size = New-Object Size(260, 100)
    $refList.SelectionMode = "MultiExtended"
    $refList.BackColor = [Color]::White
    $refList.Font = New-Object Font("Consolas", 9)
    
    $addRefBtn = New-Object Button
    $addRefBtn.Text = "➕ Add Folder"
    $addRefBtn.Location = New-Object Point(280, 25)
    $addRefBtn.Size = New-Object Size(70, 30)
    $addRefBtn.BackColor = [Color]::FromArgb(30, 144, 255)  # Dodger Blue
    $addRefBtn.ForeColor = [Color]::White
    $addRefBtn.FlatStyle = "Flat"
    $addRefBtn.Font = New-Object Font("Segoe UI", 9, [FontStyle]::Bold)
    
    $removeRefBtn = New-Object Button
    $removeRefBtn.Text = "❌ Remove"
    $removeRefBtn.Location = New-Object Point(280, 60)
    $removeRefBtn.Size = New-Object Size(70, 30)
    $removeRefBtn.BackColor = [Color]::FromArgb(220, 20, 60)  # Crimson
    $removeRefBtn.ForeColor = [Color]::White
    $removeRefBtn.FlatStyle = "Flat"
    $removeRefBtn.Font = New-Object Font("Segoe UI", 9, [FontStyle]::Bold)
    
    $refCountLabel = New-Object Label
    $refCountLabel.Text = "📊 Count: 0 folders"
    $refCountLabel.Location = New-Object Point(10, 130)
    $refCountLabel.Size = New-Object Size(150, 20)
    $refCountLabel.Font = New-Object Font("Segoe UI", 9)
    $refCountLabel.ForeColor = [Color]::FromArgb(105, 105, 105)  # Dim Gray
    
    $refGroupBox.Controls.AddRange(@($refList, $addRefBtn, $removeRefBtn, $refCountLabel))
    
    # === DESTINATION SECTION ===
    $destGroupBox = New-Object GroupBox
    $destGroupBox.Text = "🎯 Destination Folder"
    $destGroupBox.Location = New-Object Point(20, 260)
    $destGroupBox.Size = New-Object Size(740, 60)
    $destGroupBox.Font = New-Object Font("Segoe UI", 10, [FontStyle]::Bold)
    $destGroupBox.ForeColor = [Color]::FromArgb(25, 25, 112)  # Midnight Blue
    $destGroupBox.BackColor = [Color]::FromArgb(248, 248, 255)  # Ghost White
    
    $destPathBox = New-Object TextBox
    $destPathBox.Location = New-Object Point(10, 25)
    $destPathBox.Size = New-Object Size(600, 25)
    $destPathBox.ReadOnly = $true
    $destPathBox.BackColor = [Color]::FromArgb(245, 245, 245)  # White Smoke
    $destPathBox.Font = New-Object Font("Consolas", 9)
    
    $selectDestBtn = New-Object Button
    $selectDestBtn.Text = "📂 Browse"
    $selectDestBtn.Location = New-Object Point(620, 23)
    $selectDestBtn.Size = New-Object Size(100, 30)
    $selectDestBtn.BackColor = [Color]::FromArgb(255, 140, 0)  # Dark Orange
    $selectDestBtn.ForeColor = [Color]::White
    $selectDestBtn.FlatStyle = "Flat"
    $selectDestBtn.Font = New-Object Font("Segoe UI", 9, [FontStyle]::Bold)
    
    $destGroupBox.Controls.AddRange(@($destPathBox, $selectDestBtn))
    
    # === PROGRESS SECTION ===
    $progressGroupBox = New-Object GroupBox
    $progressGroupBox.Text = "📈 Progress & Statistics"
    $progressGroupBox.Location = New-Object Point(20, 340)
    $progressGroupBox.Size = New-Object Size(740, 120)
    $progressGroupBox.Font = New-Object Font("Segoe UI", 10, [FontStyle]::Bold)
    $progressGroupBox.ForeColor = [Color]::FromArgb(25, 25, 112)  # Midnight Blue
    $progressGroupBox.BackColor = [Color]::FromArgb(248, 248, 255)  # Ghost White
    
    # FIXED: Enhanced progress bar with custom colors
    $progressBar = New-Object ProgressBar
    $progressBar.Location = New-Object Point(10, 25)
    $progressBar.Size = New-Object Size(720, 25)
    $progressBar.Style = "Continuous"
    
    $statusLabel = New-Object Label
    $statusLabel.Text = "🔄 Ready to start processing..."
    $statusLabel.Location = New-Object Point(10, 55)
    $statusLabel.Size = New-Object Size(720, 20)
    $statusLabel.Font = New-Object Font("Segoe UI", 9, [FontStyle]::Italic)
    $statusLabel.ForeColor = [Color]::FromArgb(105, 105, 105)  # Dim Gray
    
    # FIXED: Live time and remaining time display
    $timeLabel = New-Object Label
    $timeLabel.Text = "⏱️ Elapsed: 00:00:00 | 🔮 Remaining: --:--:--"
    $timeLabel.Location = New-Object Point(10, 75)
    $timeLabel.Size = New-Object Size(350, 20)
    $timeLabel.Font = New-Object Font("Consolas", 9, [FontStyle]::Bold)
    $timeLabel.ForeColor = [Color]::FromArgb(0, 100, 0)  # Dark Green
    
    # FIXED: Live file counts display
    $filesLabel = New-Object Label
    $filesLabel.Text = "📊 Scanned: 0 | ✅ Moved: 0 | ⏭️ Skipped: 0"
    $filesLabel.Location = New-Object Point(370, 75)
    $filesLabel.Size = New-Object Size(360, 20)
    $filesLabel.Font = New-Object Font("Consolas", 9, [FontStyle]::Bold)
    $filesLabel.ForeColor = [Color]::FromArgb(0, 0, 139)  # Dark Blue
    
    $progressGroupBox.Controls.AddRange(@($progressBar, $statusLabel, $timeLabel, $filesLabel))
    
    # === CONTROL BUTTONS SECTION ===
    $controlGroupBox = New-Object GroupBox
    $controlGroupBox.Text = "🎮 Controls"
    $controlGroupBox.Location = New-Object Point(20, 480)
    $controlGroupBox.Size = New-Object Size(740, 60)
    $controlGroupBox.Font = New-Object Font("Segoe UI", 10, [FontStyle]::Bold)
    $controlGroupBox.ForeColor = [Color]::FromArgb(25, 25, 112)  # Midnight Blue
    $controlGroupBox.BackColor = [Color]::FromArgb(248, 248, 255)  # Ghost White
    
    $startBtn = New-Object Button
    $startBtn.Text = "▶️ Start"
    $startBtn.Location = New-Object Point(10, 25)
    $startBtn.Size = New-Object Size(80, 30)
    $startBtn.BackColor = [Color]::FromArgb(34, 139, 34)  # Forest Green
    $startBtn.ForeColor = [Color]::White
    $startBtn.FlatStyle = "Flat"
    $startBtn.Font = New-Object Font("Segoe UI", 10, [FontStyle]::Bold)
    
    $pauseBtn = New-Object Button
    $pauseBtn.Text = "⏸️ Pause"
    $pauseBtn.Location = New-Object Point(100, 25)
    $pauseBtn.Size = New-Object Size(80, 30)
    $pauseBtn.BackColor = [Color]::FromArgb(255, 165, 0)  # Orange
    $pauseBtn.ForeColor = [Color]::White
    $pauseBtn.FlatStyle = "Flat"
    $pauseBtn.Font = New-Object Font("Segoe UI", 10, [FontStyle]::Bold)
    $pauseBtn.Enabled = $false
    
    $resumeBtn = New-Object Button
    $resumeBtn.Text = "▶️ Resume"
    $resumeBtn.Location = New-Object Point(190, 25)
    $resumeBtn.Size = New-Object Size(80, 30)
    $resumeBtn.BackColor = [Color]::FromArgb(50, 205, 50)  # Lime Green
    $resumeBtn.ForeColor = [Color]::White
    $resumeBtn.FlatStyle = "Flat"
    $resumeBtn.Font = New-Object Font("Segoe UI", 10, [FontStyle]::Bold)
    $resumeBtn.Enabled = $false
    
    $undoBtn = New-Object Button
    $undoBtn.Text = "↶ Undo"
    $undoBtn.Location = New-Object Point(280, 25)
    $undoBtn.Size = New-Object Size(80, 30)
    $undoBtn.BackColor = [Color]::FromArgb(138, 43, 226)  # Blue Violet
    $undoBtn.ForeColor = [Color]::White
    $undoBtn.FlatStyle = "Flat"
    $undoBtn.Font = New-Object Font("Segoe UI", 10, [FontStyle]::Bold)
    $undoBtn.Enabled = $false
    
    $redoBtn = New-Object Button
    $redoBtn.Text = "↷ Redo"
    $redoBtn.Location = New-Object Point(370, 25)
    $redoBtn.Size = New-Object Size(80, 30)
    $redoBtn.BackColor = [Color]::FromArgb(75, 0, 130)  # Indigo
    $redoBtn.ForeColor = [Color]::White
    $redoBtn.FlatStyle = "Flat"
    $redoBtn.Font = New-Object Font("Segoe UI", 10, [FontStyle]::Bold)
    $redoBtn.Enabled = $false
    
    $cancelBtn = New-Object Button
    $cancelBtn.Text = "⏹️ Cancel"
    $cancelBtn.Location = New-Object Point(460, 25)
    $cancelBtn.Size = New-Object Size(80, 30)
    $cancelBtn.BackColor = [Color]::FromArgb(220, 20, 60)  # Crimson
    $cancelBtn.ForeColor = [Color]::White
    $cancelBtn.FlatStyle = "Flat"
    $cancelBtn.Font = New-Object Font("Segoe UI", 10, [FontStyle]::Bold)
    $cancelBtn.Enabled = $false
    
    $openLogBtn = New-Object Button
    $openLogBtn.Text = "📄 Open Log"
    $openLogBtn.Location = New-Object Point(550, 25)
    $openLogBtn.Size = New-Object Size(80, 30)
    $openLogBtn.BackColor = [Color]::FromArgb(70, 130, 180)  # Steel Blue
    $openLogBtn.ForeColor = [Color]::White
    $openLogBtn.FlatStyle = "Flat"
    $openLogBtn.Font = New-Object Font("Segoe UI", 9, [FontStyle]::Bold)
    $openLogBtn.Enabled = $false
    
    $openFolderBtn = New-Object Button
    $openFolderBtn.Text = "📁 Open Dest"
    $openFolderBtn.Location = New-Object Point(640, 25)
    $openFolderBtn.Size = New-Object Size(90, 30)
    $openFolderBtn.BackColor = [Color]::FromArgb(95, 158, 160)  # Cadet Blue
    $openFolderBtn.ForeColor = [Color]::White
    $openFolderBtn.FlatStyle = "Flat"
    $openFolderBtn.Font = New-Object Font("Segoe UI", 9, [FontStyle]::Bold)
    $openFolderBtn.Enabled = $false
    
    $controlGroupBox.Controls.AddRange(@($startBtn, $pauseBtn, $resumeBtn, $undoBtn, $redoBtn, $cancelBtn, $openLogBtn, $openFolderBtn))
    
    # === LOG SECTION ===
    $logGroupBox = New-Object GroupBox
    $logGroupBox.Text = "📋 Activity Log"
    $logGroupBox.Location = New-Object Point(20, 560)
    $logGroupBox.Size = New-Object Size(740, 120)
    $logGroupBox.Font = New-Object Font("Segoe UI", 10, [FontStyle]::Bold)
    $logGroupBox.ForeColor = [Color]::FromArgb(25, 25, 112)  # Midnight Blue
    $logGroupBox.BackColor = [Color]::FromArgb(248, 248, 255)  # Ghost White
    
    $logBox = New-Object RichTextBox
    $logBox.Location = New-Object Point(10, 25)
    $logBox.Size = New-Object Size(720, 85)
    $logBox.ReadOnly = $true
    $logBox.BackColor = [Color]::FromArgb(25, 25, 25)  # Very Dark Gray
    $logBox.ForeColor = [Color]::FromArgb(0, 255, 127)  # Spring Green
    $logBox.Font = New-Object Font("Consolas", 9)
    $logBox.ScrollBars = "Vertical"
    
    $logGroupBox.Controls.Add($logBox)
    
    # Timer for live updates
    $timer = New-Object Timer
    $timer.Interval = 1000  # Update every second
    
    # === EVENT HANDLERS ===
    
    $addSourceBtn.Add_Click({
        $folderBrowser = New-Object FolderBrowserDialog
        $folderBrowser.Description = "Select Source Folder to Check for Duplicates"
        $folderBrowser.ShowNewFolderButton = $true
        if ($folderBrowser.ShowDialog() -eq [DialogResult]::OK) {
            if (-not $sourceList.Items.Contains($folderBrowser.SelectedPath)) {
                $sourceList.Items.Add($folderBrowser.SelectedPath)
                $sourceCountLabel.Text = "📊 Count: $($sourceList.Items.Count) folders"
            }
        }
    })
    
    $removeSourceBtn.Add_Click({
        while ($sourceList.SelectedItems.Count -gt 0) {
            $sourceList.Items.Remove($sourceList.SelectedItems[0])
        }
        $sourceCountLabel.Text = "📊 Count: $($sourceList.Items.Count) folders"
    })
    
    $addRefBtn.Add_Click({
        $folderBrowser = New-Object FolderBrowserDialog
        $folderBrowser.Description = "Select Reference Folder (Original Files)"
        $folderBrowser.ShowNewFolderButton = $true
        if ($folderBrowser.ShowDialog() -eq [DialogResult]::OK) {
            if (-not $refList.Items.Contains($folderBrowser.SelectedPath)) {
                $refList.Items.Add($folderBrowser.SelectedPath)
                $refCountLabel.Text = "📊 Count: $($refList.Items.Count) folders"
            }
        }
    })
    
    $removeRefBtn.Add_Click({
        while ($refList.SelectedItems.Count -gt 0) {
            $refList.Items.Remove($refList.SelectedItems[0])
        }
        $refCountLabel.Text = "📊 Count: $($refList.Items.Count) folders"
    })
    
    $selectDestBtn.Add_Click({
        $folderBrowser = New-Object FolderBrowserDialog
        $folderBrowser.Description = "Select Destination Folder for Duplicate Files"
        $folderBrowser.ShowNewFolderButton = $true
        if ($folderBrowser.ShowDialog() -eq [DialogResult]::OK) {
            $destPathBox.Text = $folderBrowser.SelectedPath
        }
    })
    
    $startBtn.Add_Click({
        if ($sourceList.Items.Count -eq 0) {
            [MessageBox]::Show("❌ Please add at least one source folder.", "Validation Error", [MessageBoxButtons]::OK, [MessageBoxIcon]::Error)
            return
        }
        
        if ($refList.Items.Count -eq 0) {
            [MessageBox]::Show("❌ Please add at least one reference folder.", "Validation Error", [MessageBoxButtons]::OK, [MessageBoxIcon]::Error)
            return
        }
        
        if ([string]::IsNullOrEmpty($destPathBox.Text)) {
            [MessageBox]::Show("❌ Please select a destination folder.", "Validation Error", [MessageBoxButtons]::OK, [MessageBoxIcon]::Error)
            return
        }
        
        # Reset counters
        $script:totalFilesScanned = 0
        $script:totalFilesMoved = 0
        $script:totalFilesSkipped = 0
        $script:currentFileIndex = 0
        $script:movedFiles = @()
        $script:undoneMoves = @()
        $script:isPaused = $false
        $script:isCancelled = $false
        $script:startTime = Get-Date
        
        $startBtn.Enabled = $false
        $pauseBtn.Enabled = $true
        $cancelBtn.Enabled = $true
        $openLogBtn.Enabled = $false
        $openFolderBtn.Enabled = $false
        $timer.Start()
        
        Add-LogMessage -message "🚀 Starting duplicate file processing..." -logBox $logBox -type "Info"
        
        # Start processing in background
        $sourceFolders = @($sourceList.Items)
        $referenceFolders = @($refList.Items)
        $destinationFolder = $destPathBox.Text
        
        Start-Job -ScriptBlock {
            param($sourceFolders, $referenceFolders, $destinationFolder, $scriptPath)
            
            # Import the script functions in the job
            . $scriptPath
            
            Start-DuplicateProcessing -sourceFolders $sourceFolders -referenceFolders $referenceFolders -destinationFolder $destinationFolder
            
        } -ArgumentList $sourceFolders, $referenceFolders, $destinationFolder, $PSCommandPath
        
        # Start the actual processing
        Start-DuplicateProcessing -sourceFolders $sourceFolders -referenceFolders $referenceFolders -destinationFolder $destinationFolder -guiForm $form -progressBar $progressBar -statusLabel $statusLabel -timeLabel $timeLabel -filesLabel $filesLabel -logBox $logBox -timer $timer -startBtn $startBtn -pauseBtn $pauseBtn -resumeBtn $resumeBtn -undoBtn $undoBtn -redoBtn $redoBtn -cancelBtn $cancelBtn -openLogBtn $openLogBtn -openFolderBtn $openFolderBtn
    })
    
    $pauseBtn.Add_Click({
        $script:isPaused = $true
        $pauseBtn.Enabled = $false
        $resumeBtn.Enabled = $true
        Add-LogMessage -message "⏸️ Processing paused by user." -logBox $logBox -type "Warning"
    })
    
    $resumeBtn.Add_Click({
        $script:isPaused = $false
        $pauseBtn.Enabled = $true
        $resumeBtn.Enabled = $false
        Add-LogMessage -message "▶️ Processing resumed." -logBox $logBox -type "Success"
    })
    
    # FIXED: Undo button functionality
    $undoBtn.Add_Click({
        if ($script:movedFiles.Count -gt 0) {
            $lastMove = $script:movedFiles[-1]
            try {
                # Check if destination file still exists
                if (Test-Path -Path $lastMove.Destination) {
                    # Check if source directory exists, create if needed
                    $sourceDir = [IO.Path]::GetDirectoryName($lastMove.Source)
                    if (-not (Test-Path -Path $sourceDir)) {
                        New-Item -ItemType Directory -Path $sourceDir -Force | Out-Null
                    }
                    
                    Move-Item -Path $lastMove.Destination -Destination $lastMove.Source -Force
                    $script:undoneMoves += $lastMove
                    $script:movedFiles.RemoveAt($script:movedFiles.Count - 1)
                    $script:totalFilesMoved--
                    $redoBtn.Enabled = $true
                    
                    if ($script:movedFiles.Count -eq 0) {
                        $undoBtn.Enabled = $false
                    }
                    
                    Add-LogMessage -message "↶ Undone: $([IO.Path]::GetFileName($lastMove.Source))" -logBox $logBox -type "Success"
                    
                    # Update file counts display
                    $filesLabel.Text = "📊 Scanned: $($script:totalFilesScanned) | ✅ Moved: $($script:totalFilesMoved) | ⏭️ Skipped: $($script:totalFilesSkipped)"
                } else {
                    Add-LogMessage -message "❌ Cannot undo: Destination file no longer exists" -logBox $logBox -type "Error"
                }
            } catch {
                Add-LogMessage -message "❌ Error undoing move: $($_.Exception.Message)" -logBox $logBox -type "Error"
            }
        }
    })
    
    $redoBtn.Add_Click({
        if ($script:undoneMoves.Count -gt 0) {
            $lastUndone = $script:undoneMoves[-1]
            try {
                # Check if source file still exists
                if (Test-Path -Path $lastUndone.Source) {
                    # Check if destination directory exists, create if needed
                    $destDir = [IO.Path]::GetDirectoryName($lastUndone.Destination)
                    if (-not (Test-Path -Path $destDir)) {
                        New-Item -ItemType Directory -Path $destDir -Force | Out-Null
                    }
                    
                    Move-Item -Path $lastUndone.Source -Destination $lastUndone.Destination -Force
                    $script:movedFiles += $lastUndone
                    $script:undoneMoves.RemoveAt($script:undoneMoves.Count - 1)
                    $script:totalFilesMoved++
                    
                    if ($script:undoneMoves.Count -eq 0) {
                        $redoBtn.Enabled = $false
                    }
                    
                    Add-LogMessage -message "↷ Redone: $([IO.Path]::GetFileName($lastUndone.Source))" -logBox $logBox -type "Success"
                    
                    # Update file counts display
                    $filesLabel.Text = "📊 Scanned: $($script:totalFilesScanned) | ✅ Moved: $($script:totalFilesMoved) | ⏭️ Skipped: $($script:totalFilesSkipped)"
                } else {
                    Add-LogMessage -message "❌ Cannot redo: Source file no longer exists" -logBox $logBox -type "Error"
                }
            } catch {
                Add-LogMessage -message "❌ Error redoing move: $($_.Exception.Message)" -logBox $logBox -type "Error"
            }
        }
    })
    
    $cancelBtn.Add_Click({
        $script:isCancelled = $true
        $timer.Stop()
        $startBtn.Enabled = $true
        $pauseBtn.Enabled = $false
        $resumeBtn.Enabled = $false
        $cancelBtn.Enabled = $false
        if ($script:movedFiles.Count -gt 0) {
            $undoBtn.Enabled = $true
        }
        if ($script:duplicateFolder) {
            $openLogBtn.Enabled = $true
            $openFolderBtn.Enabled = $true
        }
        Add-LogMessage -message "⏹️ Processing cancelled by user." -logBox $logBox -type "Warning"
    })
    
    $openLogBtn.Add_Click({
        if ($script:logFilePath -and (Test-Path -Path $script:logFilePath)) {
            Start-Process -FilePath "notepad.exe" -ArgumentList $script:logFilePath
        }
    })
    
    $openFolderBtn.Add_Click({
        if ($script:duplicateFolder -and (Test-Path -Path $script:duplicateFolder)) {
            Start-Process -FilePath "explorer.exe" -ArgumentList $script:duplicateFolder
        }
    })
    
    # FIXED: Timer for live updates
    $timer.Add_Tick({
        $elapsed = (Get-Date) - $script:startTime
        $elapsedStr = "{0:hh\:mm\:ss}" -f $elapsed
        
        # Calculate remaining time based on progress
        if ($script:totalFilesToProcess -gt 0 -and $script:currentFileIndex -gt 0) {
            $avgTimePerFile = $elapsed.TotalSeconds / $script:currentFileIndex
            $remainingFiles = $script:totalFilesToProcess - $script:currentFileIndex
            $remainingTime = [TimeSpan]::FromSeconds($avgTimePerFile * $remainingFiles)
            $remainingStr = "{0:hh\:mm\:ss}" -f $remainingTime
            
            # Update progress bar
            $progressPercent = ($script:currentFileIndex / $script:totalFilesToProcess) * 100
            $progressBar.Value = [Math]::Min([int]$progressPercent, 100)
        } else {
            $remainingStr = "--:--:--"
        }
        
        $timeLabel.Text = "⏱️ Elapsed: $elapsedStr | 🔮 Remaining: $remainingStr"
        $filesLabel.Text = "📊 Scanned: $($script:totalFilesScanned) | ✅ Moved: $($script:totalFilesMoved) | ⏭️ Skipped: $($script:totalFilesSkipped)"
    })
    
    # Add all controls to form
    $form.Controls.AddRange(@($headerPanel, $sourceGroupBox, $refGroupBox, $destGroupBox, $progressGroupBox, $controlGroupBox, $logGroupBox))
    
    # Show the form
    $form.ShowDialog()
}

function Add-LogMessage {
    param (
        [string]$message,
        [RichTextBox]$logBox,
        [string]$type = "Info"
    )
    
    $timestamp = Get-Date -Format "HH:mm:ss"
    $color = switch ($type) {
        "Error" { [Color]::FromArgb(255, 99, 71) }      # Tomato
        "Warning" { [Color]::FromArgb(255, 215, 0) }    # Gold
        "Success" { [Color]::FromArgb(50, 205, 50) }    # Lime Green
        default { [Color]::FromArgb(0, 255, 127) }      # Spring Green
    }
    
    $logBox.Invoke([Action]{
        $logBox.SelectionStart = $logBox.TextLength
        $logBox.SelectionLength = 0
        $logBox.SelectionColor = $color
        $logBox.AppendText("[$timestamp] $message`n")
        $logBox.ScrollToCaret()
        
        # Keep log size manageable
        if ($logBox.Lines.Length -gt 1000) {
            $logBox.Text = $logBox.Text.Substring($logBox.Text.IndexOf("`n") + 1)
        }
    })
    
    # Also write to log file if available
    if ($script:logFilePath) {
        "[$timestamp] $message" | Out-File -FilePath $script:logFilePath -Encoding UTF8 -Append
    }
}

# === Main Processing Function ===
function Start-DuplicateProcessing {
    param (
        [array]$sourceFolders,
        [array]$referenceFolders,
        [string]$destinationFolder,
        [Form]$guiForm,
        [ProgressBar]$progressBar,
        [Label]$statusLabel,
        [Label]$timeLabel,
        [Label]$filesLabel,
        [RichTextBox]$logBox,
        [Timer]$timer,
        [Button]$startBtn,
        [Button]$pauseBtn,
        [Button]$resumeBtn,
        [Button]$undoBtn,
        [Button]$redoBtn,
        [Button]$cancelBtn,
        [Button]$openLogBtn,
        [Button]$openFolderBtn
    )
    
    try {
        Initialize-LogFiles -duplicateFolder $destinationFolder
        Add-LogMessage -message "📝 Log files initialized at: $script:duplicateFolder" -logBox $logBox -type "Success"
        
        # Build reference hash table
        Add-LogMessage -message "🔍 Building reference hash table..." -logBox $logBox
        $referenceHashes = @{}
        $totalReferenceFiles = 0
        
        foreach ($refFolder in $referenceFolders) {
            Add-LogMessage -message "📚 Processing reference folder: $refFolder" -logBox $logBox
            $files = Get-ChildItem -Path $refFolder -File -Recurse -ErrorAction SilentlyContinue
            $totalReferenceFiles += $files.Count
            
            $refFileIndex = 0
            foreach ($file in $files) {
                $refFileIndex++
                $statusLabel.Invoke([Action]{
                    $statusLabel.Text = "🔍 Building reference: $($file.Name) ($refFileIndex/$($files.Count))"
                })
                
                $hash = Get-FileHashFast -filePath $file.FullName
                if ($hash) {
                    $key = "$($file.Length)|$hash"
                    $referenceHashes[$key] = $true
                }
                
                # Allow GUI to update
                [System.Windows.Forms.Application]::DoEvents()
                
                if ($script:isCancelled) {
                    Add-LogMessage -message "⏹️ Reference building cancelled." -logBox $logBox -type "Warning"
                    return
                }
            }
        }
        
        Add-LogMessage -message "✅ Reference hash table built with $($referenceHashes.Count) unique files from $totalReferenceFiles total files" -logBox $logBox -type "Success"
        
        # Count total source files for progress calculation
        Add-LogMessage -message "📊 Counting source files..." -logBox $logBox
        $script:totalFilesToProcess = 0
        foreach ($sourceFolder in $sourceFolders) {
            $files = Get-ChildItem -Path $sourceFolder -File -Recurse -ErrorAction SilentlyContinue
            $script:totalFilesToProcess += $files.Count
        }
        Add-LogMessage -message "📊 Total files to process: $($script:totalFilesToProcess)" -logBox $logBox
        
        $script:currentFileIndex = 0
        
        # Process source folders
        foreach ($sourceFolder in $sourceFolders) {
            Add-LogMessage -message "📁 Processing source folder: $sourceFolder" -logBox $logBox
            
            $files = Get-ChildItem -Path $sourceFolder -File -Recurse -ErrorAction SilentlyContinue
            
            foreach ($file in $files) {
                if ($script:isCancelled) {
                    Add-LogMessage -message "⏹️ Processing cancelled by user." -logBox $logBox -type "Warning"
                    return
                }
                
                # Handle pause
                while ($script:isPaused) {
                    Start-Sleep -Milliseconds 100
                    [System.Windows.Forms.Application]::DoEvents()
                    if ($script:isCancelled) { return }
                }
                
                $script:currentFileIndex++
                $script:totalFilesScanned++
                
                # Update status
                $statusLabel.Invoke([Action]{
                    $statusLabel.Text = "🔍 Processing: $($file.Name) ($($script:currentFileIndex)/$($script:totalFilesToProcess))"
                })
                
                # Allow GUI to update
                [System.Windows.Forms.Application]::DoEvents()
                
                $hash = Get-FileHashFast -filePath $file.FullName
                if ($hash) {
                    $key = "$($file.Length)|$hash"
                    
                    if ($referenceHashes.ContainsKey($key)) {
                        try {
                            # FIXED: Use proper folder structure preservation
                            $destinationPath = Get-DestinationPath -sourceFile $file.FullName -duplicateFolder $script:duplicateFolder -rootFolder $sourceFolder
                            
                            # Check available space
                            if (-not (Check-StorageSpace -destinationPath $destinationPath -fileSize $file.Length -logBox $logBox)) {
                                $script:totalFilesSkipped++
                                Write-CSVLog -action "SKIP" -sourcePath $file.FullName -destinationPath "" -fileSize $file.Length -hash $hash -status "INSUFFICIENT_SPACE"
                                continue
                            }
                            
                            Move-Item -LiteralPath $file.FullName -Destination $destinationPath -Force
                            
                            # Log successful move
                            $script:movedFiles += [PSCustomObject]@{
                                Source = $file.FullName
                                Destination = $destinationPath
                                Timestamp = Get-Date
                            }
                            
                            $script:totalFilesMoved++
                            Add-LogMessage -message "✅ Moved: $($file.Name) -> $(Split-Path -Leaf $destinationPath)" -logBox $logBox -type "Success"
                            Write-CSVLog -action "MOVE" -sourcePath $file.FullName -destinationPath $destinationPath -fileSize $file.Length -hash $hash -status "SUCCESS"
                            
                        } catch {
                            $script:totalFilesSkipped++
                            Add-LogMessage -message "❌ Error moving file: $($file.Name) - $($_.Exception.Message)" -logBox $logBox -type "Error"
                            Write-CSVLog -action "ERROR" -sourcePath $file.FullName -destinationPath "" -fileSize $file.Length -hash $hash -status "ERROR" -errorMessage $_.Exception.Message
                        }
                    } else {
                        # File is not a duplicate, just increment skipped counter
                        $script:totalFilesSkipped++
                    }
                }
            }
        }
        
        # Processing complete
        $progressBar.Invoke([Action]{ $progressBar.Value = 100 })
        $statusLabel.Invoke([Action]{ $statusLabel.Text = "✅ Processing completed successfully!" })
        
        Add-LogMessage -message "🎉 Processing complete!" -logBox $logBox -type "Success"
        Show-Summary -logBox $logBox
        
    } catch {
        Add-LogMessage -message "💥 Critical error: $($_.Exception.Message)" -logBox $logBox -type "Error"
    } finally {
        # Re-enable controls
        $startBtn.Invoke([Action]{ $startBtn.Enabled = $true })
        $pauseBtn.Invoke([Action]{ $pauseBtn.Enabled = $false })
        $resumeBtn.Invoke([Action]{ $resumeBtn.Enabled = $false })
        $cancelBtn.Invoke([Action]{ $cancelBtn.Enabled = $false })
        
        if ($script:movedFiles.Count -gt 0) {
            $undoBtn.Invoke([Action]{ $undoBtn.Enabled = $true })
        }
        
        if ($script:duplicateFolder) {
            $openLogBtn.Invoke([Action]{ $openLogBtn.Enabled = $true })
            $openFolderBtn.Invoke([Action]{ $openFolderBtn.Enabled = $true })
        }
        
        $timer.Stop()
    }
}

# === Main Script Entry Point ===
try {
    Add-LogMessage -message "🚀 Starting Enhanced Duplicate File Mover..." -logBox $null
    Show-SimpleGUI
} catch {
    Write-Error "💥 Failed to start GUI: $($_.Exception.Message)"
    [MessageBox]::Show("Failed to start application: $($_.Exception.Message)", "Startup Error", [MessageBoxButtons]::OK, [MessageBoxIcon]::Error)
}