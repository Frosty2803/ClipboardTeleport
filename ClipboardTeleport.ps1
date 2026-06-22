<#
.SYNOPSIS
Transfers a zip archive between two machines via clipboard text chunks.

.DESCRIPTION
This script supports sender and receiver modes. The sender reads a zip file, converts it to base64,
and transfers it in clipboard-friendly chunks. The receiver polls the clipboard, waits for the
ready signal, reads each chunk, verifies it, and writes the reconstructed zip to disk.

.PARAMETER Mode
Either 'sender' or 'receiver'. If omitted, the script prompts the user.

.PARAMETER PathToZip
Sender-only. Path to the zip file to send.

.PARAMETER BaseClipboardLength
Suggested chunk length in characters. Default is 2,000,000.

.PARAMETER OutputPath
Receiver-only. Optional output path for the received zip file. Defaults to 'ReceivedFromClipboard.zip'.
#>
[CmdletBinding()]
param(
    [ValidateSet('sender','receiver')]
    [string]$Mode,

    [string]$PathToZip,

    [ValidateRange(1024, 7000000)]
    [int]$BaseClipboardLength = 2000000,

    [string]$OutputPath = "ReceivedFromClipboard.zip",

    [string]$ClipboardFile
)

function Get-ClipboardText {
    try {
        if ($ClipboardFile) {
            if (-not (Test-Path -Path $ClipboardFile)) {
                return ''
            }
            return Get-Content -Path $ClipboardFile -Raw -ErrorAction Stop
        }

        return Get-Clipboard -TextFormatType Text -ErrorAction Stop
    } catch {
        if ($ClipboardFile) {
            return Get-Content -Path $ClipboardFile -Raw -ErrorAction Stop
        }
        return Get-Clipboard -ErrorAction Stop
    }
}

function Set-ClipboardText {
    param([string]$Value)
    if ($ClipboardFile) {
        Set-Content -Path $ClipboardFile -Value $Value -NoNewline -Force -ErrorAction Stop
        return
    }

    Set-Clipboard -Value $Value -ErrorAction Stop
}

function Get-HashString {
    param([string]$Text)
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($Text)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $hashBytes = $sha.ComputeHash($bytes)
    [System.BitConverter]::ToString($hashBytes).Replace('-', '').ToLowerInvariant()
}

function Wait-UntilClipboardChanges {
    param(
        [string]$Previous,
        [int]$TimeoutSeconds = 60,
        [int]$PollMilliseconds = 300
    )

    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    while ($stopwatch.Elapsed.TotalSeconds -lt $TimeoutSeconds) {
        try {
            $current = Get-ClipboardText
        } catch {
            Start-Sleep -Milliseconds $PollMilliseconds
            continue
        }

        if ($current -ne $Previous) {
            return $current
        }

        Start-Sleep -Milliseconds $PollMilliseconds
    }

    throw "Clipboard did not change within $TimeoutSeconds seconds."
}

function Read-ModeFromUser {
    while ($true) {
        $answer = Read-Host 'Choose mode: sender or receiver'
        if ($answer -match '^(sender|receiver)$') {
            return $answer
        }
        Write-Host 'Please enter either sender or receiver.' -ForegroundColor Yellow
    }
}

function Read-PathFromUser {
    while ($true) {
        $path = Read-Host 'Enter path to zip file to send'
        if ([string]::IsNullOrWhiteSpace($path)) { continue }
        $resolved = Resolve-Path -Path $path -ErrorAction SilentlyContinue
        if ($resolved) {
            return $resolved.Path
        }
        Write-Host "Path '$path' was not found. Try again." -ForegroundColor Yellow
    }
}

function Read-OutputPathFromUser {
    $value = Read-Host "Enter output path for received zip file [$OutputPath]"
    if ([string]::IsNullOrWhiteSpace($value)) {
        return $OutputPath
    }
    return $value
}

function Break-IfCancelled {
    if ($Host.PrivateData -and $Host.UI.RawUI.KeyAvailable) {
        # no-op placeholder for compatibility; direct cancellation is handled by user closing window.
    }
}

function Invoke-ClipboardZipTransfer {
    param(
        [ValidateSet('sender','receiver')]
        [string]$Mode,

        [string]$PathToZip,

        [ValidateRange(1024, 7000000)]
        [int]$BaseClipboardLength = 2000000,

        [string]$OutputPath = "ReceivedFromClipboard.zip",

        [string]$ClipboardFile
    )

    if ($ClipboardFile) {
        Set-Variable -Name ClipboardFile -Value $ClipboardFile -Scope Script
    } else {
        Remove-Variable -Name ClipboardFile -Scope Script -ErrorAction SilentlyContinue
    }

    if (-not $Mode) {
        $Mode = Read-ModeFromUser
    }

    if ($Mode -eq 'sender') {
    if (-not $PathToZip) {
        $PathToZip = Read-PathFromUser
    }

    if (-not (Test-Path -LiteralPath $PathToZip -PathType Leaf)) {
        throw "The file path '$PathToZip' does not exist or is not a file."
    }

    $zipPath = Resolve-Path -Path $PathToZip
    $bytes = [System.IO.File]::ReadAllBytes($zipPath.Path)
    $base64 = [System.Convert]::ToBase64String($bytes)
    $totalLength = $base64.Length
    $chunkSize = [Math]::Min($BaseClipboardLength, $totalLength)
    $sent = 0
    $chunkIndex = 0

    Write-Host "Sender mode initialized." -ForegroundColor Cyan
    Write-Host "Zip file: $($zipPath.Path)" -ForegroundColor Cyan
    Write-Host "Base64 length: $totalLength" -ForegroundColor Cyan
    Write-Host "Starting chunk size: $chunkSize" -ForegroundColor Cyan

    $controlReady = "CLIPTRANSFER:READY:${totalLength}:${chunkSize}"
    Set-ClipboardText $controlReady
    Write-Host 'Placed ready signal on clipboard. Waiting for receiver acknowledgment...' -ForegroundColor Green

    $startTime = Get-Date
    $lastClipboard = $controlReady
    while ($true) {
        $clipboardText = Wait-UntilClipboardChanges -Previous $lastClipboard -TimeoutSeconds 120
        if ($clipboardText -eq 'CLIPTRANSFER:RECEIVER_READY') {
            Write-Host 'Receiver acknowledged readiness. Beginning transfer...' -ForegroundColor Green
            $lastClipboard = $clipboardText
            break
        }
        $lastClipboard = $clipboardText
    }

    while ($sent -lt $totalLength) {
        $attemptSize = [Math]::Min($chunkSize, $totalLength - $sent)
        $chunk = $base64.Substring($sent, $attemptSize)
        $chunkIndex++
        Write-Host "Sending chunk ${chunkIndex}: length $attemptSize" -ForegroundColor Cyan
        Set-ClipboardText $chunk

        $ack = $null
        $waitStart = Get-Date
        while ($true) {
            $clipboardText = Wait-UntilClipboardChanges -Previous $chunk -TimeoutSeconds 120
            if ($clipboardText -like 'CLIPTRANSFER:RECEIVED:*') {
                $ack = $clipboardText
                break
            }
            # If the receiver resets to ready or done unexpectedly, continue waiting.
            $chunk = $clipboardText
        }

        if (-not $ack) {
            throw 'Failed to receive acknowledgement from receiver.'
        }

        $ackParts = $ack.Split(':')
        if ($ackParts.Length -lt 4) {
            Write-Host "Invalid acknowledgement format: $ack" -ForegroundColor Yellow
            $chunkSize = [Math]::Max(1024, [int]([Math]::Floor($chunkSize * 0.9)))
            Write-Host "Reducing chunk size to $chunkSize and retrying." -ForegroundColor Yellow
            continue
        }

        $receivedLength = [int]$ackParts[2]
        $receivedHash = $ackParts[3]
        $computedHash = Get-HashString $chunk

        if ($receivedLength -eq $attemptSize -and $receivedHash -eq $computedHash) {
            $sent += $attemptSize
            Write-Host "Chunk $chunkIndex confirmed. Total sent: $sent / $totalLength" -ForegroundColor Green
            $lastClipboard = $ack
            continue
        }

        Write-Host "Receiver reported mismatch (expected $attemptSize, got $receivedLength or hash mismatch)." -ForegroundColor Yellow
        $chunkSize = [Math]::Max(1024, [int]([Math]::Floor($chunkSize * 0.9)))
        Write-Host "Reducing chunk size to $chunkSize and retrying current chunk." -ForegroundColor Yellow
    }

    Set-ClipboardText 'CLIPTRANSFER:DONE'
    $duration = (Get-Date) - $startTime
    Write-Host "Transfer complete. Sent $totalLength characters in $chunkIndex chunks." -ForegroundColor Green
    Write-Host "Elapsed time: $($duration.ToString())" -ForegroundColor Green
} elseif ($Mode -eq 'receiver') {
    if (-not $OutputPath -or [string]::IsNullOrWhiteSpace($OutputPath)) {
        $OutputPath = Read-OutputPathFromUser
    } else {
        $pathParent = Split-Path -Path $OutputPath -Parent -ErrorAction SilentlyContinue
        if ([string]::IsNullOrWhiteSpace($pathParent)) {
            $pathParent = '.'
        }

        $resolvedParent = Resolve-Path -Path $pathParent -ErrorAction SilentlyContinue
        if ($resolvedParent) {
            $OutputPath = Join-Path $resolvedParent.Path (Split-Path -Path $OutputPath -Leaf)
        } else {
            $OutputPath = Join-Path '.' (Split-Path -Path $OutputPath -Leaf)
        }

        if (-not $OutputPath) { $OutputPath = 'ReceivedFromClipboard.zip' }
    }

    Write-Host "Receiver mode initialized. Output file: $OutputPath" -ForegroundColor Cyan

    $buffer = New-Object System.Collections.Generic.List[string]
    $lastClipboard = ''
    $waitingForReady = $true
    $expectedTotalLength = 0
    $startTime = Get-Date
    Write-Host 'Waiting for sender ready signal...' -ForegroundColor Green

    while ($true) {
        $clipboardText = Wait-UntilClipboardChanges -Previous $lastClipboard -TimeoutSeconds 120
        if ($clipboardText -like 'CLIPTRANSFER:READY:*') {
            $readyParts = $clipboardText.Split(':')
            if ($readyParts.Length -ge 4) {
                $expectedTotalLength = [int]$readyParts[2]
                $requestedChunkSize = [int]$readyParts[3]
                Write-Host "Sender ready. Total base64 length: $expectedTotalLength, initial chunk: $requestedChunkSize" -ForegroundColor Green
                Set-ClipboardText 'CLIPTRANSFER:RECEIVER_READY'
                $waitingForReady = $false
                $lastClipboard = 'CLIPTRANSFER:RECEIVER_READY'
                break
            }
        }
        $lastClipboard = $clipboardText
    }

    while ($true) {
        $clipboardText = Wait-UntilClipboardChanges -Previous $lastClipboard -TimeoutSeconds 180
        $lastClipboard = $clipboardText

        if ($clipboardText -eq 'CLIPTRANSFER:DONE') {
            Write-Host 'Sender indicated transfer complete.' -ForegroundColor Green
            break
        }

        if ($clipboardText -like 'CLIPTRANSFER:*') {
            continue
        }

        $chunk = $clipboardText
        $length = $chunk.Length
        $hash = Get-HashString $chunk
        $buffer.Add($chunk)

        Write-Host "Received chunk length $length, hash $hash" -ForegroundColor Cyan
        Set-ClipboardText "CLIPTRANSFER:RECEIVED:${length}:${hash}"
        $lastClipboard = "CLIPTRANSFER:RECEIVED:${length}:${hash}"
    }

    $fullBase64 = $buffer -join ''
    if ($fullBase64.Length -ne $expectedTotalLength -and $expectedTotalLength -gt 0) {
        Write-Host "Warning: expected total length $expectedTotalLength but assembled $($fullBase64.Length)." -ForegroundColor Yellow
    }

    $outputFolder = Split-Path -Path $OutputPath -Parent
    if (-not [System.IO.Directory]::Exists($outputFolder)) {
        [System.IO.Directory]::CreateDirectory($outputFolder) | Out-Null
    }

    try {
        $binary = [System.Convert]::FromBase64String($fullBase64)
        [System.IO.File]::WriteAllBytes($OutputPath, $binary)
        $duration = (Get-Date) - $startTime
        Write-Host "Received file written to $OutputPath" -ForegroundColor Green
        Write-Host "Total base64 length: $($fullBase64.Length)" -ForegroundColor Green
        Write-Host "Elapsed time: $($duration.ToString())" -ForegroundColor Green
    } catch {
        throw "Failed to decode or write output file: $($_.Exception.Message)"
    }
} else {
    throw "Unknown mode '$Mode'. Use sender or receiver."
}
}

# Direct invocation example (uncomment to enable auto-run):
# if ($Mode -or $PathToZip) {
#     Invoke-ClipboardZipTransfer -Mode $Mode -PathToZip $PathToZip -BaseClipboardLength $BaseClipboardLength -OutputPath $OutputPath -ClipboardFile $ClipboardFile
# }
