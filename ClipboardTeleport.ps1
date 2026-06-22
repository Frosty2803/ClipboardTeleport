<#
.SYNOPSIS
Transfers a file between two machines via clipboard text chunks.

.DESCRIPTION
This script supports sender and receiver modes. The sender reads a file, converts it to base64,
and transfers it in clipboard-friendly chunks. The receiver polls the clipboard, waits for the
ready signal, reads each chunk, verifies it, and writes the reconstructed file to disk.

.PARAMETER Mode
Either 'sender' or 'receiver'. If omitted, the script prompts the user.

.PARAMETER PathToFile
Sender-only. Path to the file to send.

.PARAMETER BaseClipboardLength
Suggested chunk length in characters. Default is 2,000,000.

.PARAMETER OutputPath
Receiver-only. Optional output path for the received file. Defaults to the original filename sent by the sender.
#>
[CmdletBinding()]
param(
    [ValidateSet('sender','receiver')]
    [string]$Mode,

    [string]$PathToFile,

    [ValidateRange(1024, 7000000)]
    [int]$BaseClipboardLength = 2000000,

    [string]$OutputPath,

    [string]$ClipboardFile
)

$script:clipboardBackend =
    if     (Get-Command wl-paste -ErrorAction SilentlyContinue) { 'wl'    }
    elseif (Get-Command xclip   -ErrorAction SilentlyContinue) { 'xclip' }
    elseif (Get-Command xsel    -ErrorAction SilentlyContinue) { 'xsel'  }
    else                                                         { 'pwsh'  }

function Get-ClipboardText {
    if ($ClipboardFile) {
        if (-not (Test-Path -Path $ClipboardFile)) { return '' }
        return Get-Content -Path $ClipboardFile -Raw -ErrorAction Stop
    }
    switch ($script:clipboardBackend) {
        'wl'    { return [string](wl-paste --no-newline 2>$null) }
        'xclip' { return [string](xclip -selection clipboard -o 2>$null) }
        'xsel'  { return [string](xsel --clipboard --output 2>$null) }
        default {
            try   { return ([string](Get-Clipboard -TextFormatType Text -ErrorAction Stop)).TrimEnd() }
            catch { return ([string](Get-Clipboard -ErrorAction Stop)).TrimEnd() }
        }
    }
}

function Set-ClipboardText {
    param([string]$Value)
    if ($ClipboardFile) {
        Set-Content -Path $ClipboardFile -Value $Value -NoNewline -Force -ErrorAction Stop
        return
    }
    switch ($script:clipboardBackend) {
        'wl'    { $Value | wl-copy }
        'xclip' { $Value | xclip -selection clipboard }
        'xsel'  { $Value | xsel --clipboard --input }
        default { Set-Clipboard -Value $Value -ErrorAction Stop }
    }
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

function Read-ConsoleKey {
    return [Console]::ReadKey($true)
}

function Read-ModeFromUser {
    $options = @('sender', 'receiver')
    $selected = 0

    Write-Host 'Choose mode (arrow keys to select, Enter to confirm):' -ForegroundColor Cyan

    $renderMenu = {
        param([bool]$redraw)
        if ($redraw) {
            Write-Host -NoNewline "`e[$($options.Count)A"
        }
        for ($i = 0; $i -lt $options.Count; $i++) {
            $prefix = if ($i -eq $selected) { '  > ' } else { '    ' }
            $color  = if ($i -eq $selected) { 'Green' } else { 'Gray' }
            Write-Host "`e[2K${prefix}$($options[$i])" -ForegroundColor $color
        }
    }

    & $renderMenu $false

    while ($true) {
        $key = Read-ConsoleKey
        switch ($key.Key) {
            'UpArrow'   { $selected = ($selected - 1 + $options.Count) % $options.Count }
            'DownArrow' { $selected = ($selected + 1) % $options.Count }
            'Enter'     { return $options[$selected] }
        }
        & $renderMenu $true
    }
}

function Read-PathFromUser {
    while ($true) {
        $path = Read-Host 'Enter path to file to send'
        if ([string]::IsNullOrWhiteSpace($path)) { continue }
        $resolved = Resolve-Path -Path $path -ErrorAction SilentlyContinue
        if ($resolved) {
            return $resolved.Path
        }
        Write-Host "Path '$path' was not found. Try again." -ForegroundColor Yellow
    }
}

function Break-IfCancelled {
    if ($Host.PrivateData -and $Host.UI.RawUI.KeyAvailable) {
        # no-op placeholder for compatibility; direct cancellation is handled by user closing window.
    }
}

function Get-MessageSeq {
    # All protocol messages have the form CLIPTRANSFER:<TYPE>:<SEQ>:...
    # Returns the sequence number, or -1 if the text is not a recognizable message.
    param([string]$Message)
    $parts = $Message -split ':', 4
    if ($parts.Length -ge 3) {
        $n = 0
        if ([int]::TryParse($parts[2], [ref]$n)) { return $n }
    }
    return -1
}

function Send-MessageAndAwaitAck {
    <#
    Writes $Message to the clipboard and waits until the peer publishes
    CLIPTRANSFER:ACK:<Seq>. Because a shared single-cell clipboard can drop
    updates (one side overwrites the other before it is read), the message is
    periodically re-asserted until the matching ack appears. This makes the
    handshake self-healing against lost updates over laggy clipboards (Citrix).
    #>
    param(
        [string]$Message,
        [int]$Seq,
        [int]$TimeoutSeconds = 180,
        [int]$ResendMilliseconds = 2000,
        [int]$PollMilliseconds = 300
    )

    Set-ClipboardText $Message
    $overall = [System.Diagnostics.Stopwatch]::StartNew()
    $sinceResend = [System.Diagnostics.Stopwatch]::StartNew()

    while ($overall.Elapsed.TotalSeconds -lt $TimeoutSeconds) {
        Start-Sleep -Milliseconds $PollMilliseconds

        $current = ''
        try { $current = Get-ClipboardText } catch { continue }

        if ($current -like 'CLIPTRANSFER:ACK:*' -and (Get-MessageSeq $current) -eq $Seq) {
            return $current
        }

        if ($sinceResend.Elapsed.TotalMilliseconds -ge $ResendMilliseconds) {
            Set-ClipboardText $Message
            $sinceResend.Restart()
        }
    }

    throw "Timed out waiting for acknowledgement of message seq $Seq."
}

function Invoke-ClipboardFileTransfer {
    param(
        [ValidateSet('sender','receiver')]
        [string]$Mode,

        [string]$PathToFile,

        [ValidateRange(1024, 7000000)]
        [int]$BaseClipboardLength = 2000000,

        [string]$OutputPath,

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
        if (-not $PathToFile) {
            $PathToFile = Read-PathFromUser
        }

        if (-not (Test-Path -LiteralPath $PathToFile -PathType Leaf)) {
            throw "The file path '$PathToFile' does not exist or is not a file."
        }

        $filePath = Resolve-Path -Path $PathToFile
        $fileName = Split-Path -Leaf $filePath.Path
        $bytes = [System.IO.File]::ReadAllBytes($filePath.Path)
        $base64 = [System.Convert]::ToBase64String($bytes)
        $totalLength = $base64.Length
        $chunkSize = [Math]::Min($BaseClipboardLength, $totalLength)
        $sent = 0

        Write-Host "Sender mode initialized." -ForegroundColor Cyan
        Write-Host "File: $($filePath.Path)" -ForegroundColor Cyan
        Write-Host "Base64 length: $totalLength" -ForegroundColor Cyan
        Write-Host "Starting chunk size: $chunkSize" -ForegroundColor Cyan

        $startTime = Get-Date

        # Handshake (seq 0): announce total length, chunk size and file name.
        $readyMsg = "CLIPTRANSFER:READY:0:${totalLength}:${chunkSize}:${fileName}"
        Write-Host 'Placed ready signal on clipboard. Waiting for receiver...' -ForegroundColor Green
        [void](Send-MessageAndAwaitAck -Message $readyMsg -Seq 0 -TimeoutSeconds 300)
        Write-Host 'Receiver acknowledged. Beginning transfer...' -ForegroundColor Green

        # Data chunks use seq 1..N. Each carries its own SHA-256 so the receiver
        # only acks intact chunks; an unacked chunk is re-sent (and shrunk if it
        # keeps failing).
        $seq = 1
        while ($sent -lt $totalLength) {
            $attemptSize = [Math]::Min($chunkSize, $totalLength - $sent)
            $payload = $base64.Substring($sent, $attemptSize)
            $hash = Get-HashString $payload
            $msg = "CLIPTRANSFER:DATA:${seq}:${hash}:${payload}"
            Write-Host "Sending chunk ${seq}: length $attemptSize" -ForegroundColor Cyan

            $acked = $false
            while (-not $acked) {
                try {
                    [void](Send-MessageAndAwaitAck -Message $msg -Seq $seq -TimeoutSeconds 30)
                    $acked = $true
                } catch {
                    $newSize = [Math]::Max(1024, [int]([Math]::Floor($chunkSize * 0.9)))
                    if ($newSize -ge $chunkSize) {
                        throw "Chunk seq $seq was not acknowledged and the chunk size is already minimal."
                    }
                    $chunkSize = $newSize
                    $attemptSize = [Math]::Min($chunkSize, $totalLength - $sent)
                    $payload = $base64.Substring($sent, $attemptSize)
                    $hash = Get-HashString $payload
                    $msg = "CLIPTRANSFER:DATA:${seq}:${hash}:${payload}"
                    Write-Host "No acknowledgement; reducing chunk size to $chunkSize and retrying seq $seq." -ForegroundColor Yellow
                }
            }

            $sent += $attemptSize
            Write-Host "Chunk $seq confirmed. Total sent: $sent / $totalLength" -ForegroundColor Green
            $seq++
        }

        # Completion (final seq). Waiting for its ack guarantees the receiver
        # saw DONE before we exit, so the last message is never lost.
        $doneMsg = "CLIPTRANSFER:DONE:${seq}"
        [void](Send-MessageAndAwaitAck -Message $doneMsg -Seq $seq -TimeoutSeconds 60)
        $duration = (Get-Date) - $startTime
        Write-Host "Transfer complete. Sent $totalLength characters in $($seq - 1) chunks." -ForegroundColor Green
        Write-Host "Elapsed time: $($duration.ToString())" -ForegroundColor Green
    } elseif ($Mode -eq 'receiver') {
        Write-Host "Receiver mode initialized." -ForegroundColor Cyan

        $buffer = New-Object System.Collections.Generic.List[string]
        $expectedTotalLength = 0
        $startTime = Get-Date

        # Sequence tracking: process a message only when its seq matches the one
        # we expect next; re-ack a duplicate of the last processed seq (the
        # sender re-sends when our ack was lost). This makes the stream robust to
        # dropped clipboard updates in either direction.
        $expectedSeq = 0
        $lastAckSeq = -1
        $lastAck = ''
        $completed = $false

        Write-Host 'Waiting for sender...' -ForegroundColor Green

        while (-not $completed) {
            $current = ''
            try { $current = Get-ClipboardText } catch { Start-Sleep -Milliseconds 300; continue }

            $seq = Get-MessageSeq $current

            if ($current -like 'CLIPTRANSFER:READY:*' -and $seq -eq $expectedSeq) {
                $parts = $current -split ':', 6
                if ($parts.Length -ge 6) {
                    $expectedTotalLength = [int]$parts[3]
                    $requestedChunkSize = [int]$parts[4]
                    $senderFileName = $parts[5]

                    if (-not $OutputPath) {
                        $OutputPath = Join-Path '.' $senderFileName
                    } else {
                        $pathParent = Split-Path -Path $OutputPath -Parent -ErrorAction SilentlyContinue
                        if ([string]::IsNullOrWhiteSpace($pathParent)) { $pathParent = '.' }
                        $resolvedParent = Resolve-Path -Path $pathParent -ErrorAction SilentlyContinue
                        if ($resolvedParent) {
                            $OutputPath = Join-Path $resolvedParent.Path (Split-Path -Path $OutputPath -Leaf)
                        } else {
                            $OutputPath = Join-Path '.' (Split-Path -Path $OutputPath -Leaf)
                        }
                    }

                    Write-Host "Sender ready. File: $senderFileName, total base64: $expectedTotalLength, chunk: $requestedChunkSize" -ForegroundColor Green
                    Write-Host "Saving to: $OutputPath" -ForegroundColor Green
                    $lastAckSeq = $expectedSeq
                    $lastAck = "CLIPTRANSFER:ACK:${lastAckSeq}"
                    Set-ClipboardText $lastAck
                    $expectedSeq++
                }
            }
            elseif ($current -like 'CLIPTRANSFER:DATA:*' -and $seq -eq $expectedSeq) {
                $parts = $current -split ':', 5
                if ($parts.Length -ge 5) {
                    $hash = $parts[3]
                    $payload = $parts[4]
                    if ((Get-HashString $payload) -eq $hash) {
                        $buffer.Add($payload)
                        Write-Host "Received chunk $seq length $($payload.Length)" -ForegroundColor Cyan
                        $lastAckSeq = $expectedSeq
                        $lastAck = "CLIPTRANSFER:ACK:${lastAckSeq}"
                        Set-ClipboardText $lastAck
                        $expectedSeq++
                    }
                    # Bad hash: do not ack; the sender will re-send this seq.
                }
            }
            elseif ($current -like 'CLIPTRANSFER:DONE:*' -and $seq -eq $expectedSeq) {
                Write-Host 'Sender indicated transfer complete.' -ForegroundColor Green
                $lastAckSeq = $expectedSeq
                $lastAck = "CLIPTRANSFER:ACK:${lastAckSeq}"
                Set-ClipboardText $lastAck
                $completed = $true
            }
            elseif ($seq -eq $lastAckSeq -and $lastAck -and
                    ($current -like 'CLIPTRANSFER:READY:*' -or $current -like 'CLIPTRANSFER:DATA:*' -or $current -like 'CLIPTRANSFER:DONE:*')) {
                # Sender re-sent an already-processed message: our ack was lost. Re-assert it.
                Set-ClipboardText $lastAck
            }

            if (-not $completed) { Start-Sleep -Milliseconds 300 }
        }

        $fullBase64 = $buffer -join ''
        if ($fullBase64.Length -ne $expectedTotalLength -and $expectedTotalLength -gt 0) {
            Write-Host "Warning: expected total length $expectedTotalLength but assembled $($fullBase64.Length)." -ForegroundColor Yellow
        }

        $outputFolder = Split-Path -Path $OutputPath -Parent
        if ($outputFolder -and -not [System.IO.Directory]::Exists($outputFolder)) {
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

        # Tail guard: the sender keeps re-sending DONE until it sees our ack.
        # Linger briefly, re-asserting the final ack, so a dropped final ack
        # doesn't make the sender error out after we already have the file.
        $linger = [System.Diagnostics.Stopwatch]::StartNew()
        while ($linger.Elapsed.TotalSeconds -lt 5) {
            Set-ClipboardText $lastAck
            Start-Sleep -Milliseconds 500
        }
    } else {
        throw "Unknown mode '$Mode'. Use sender or receiver."
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    $callArgs = @{ BaseClipboardLength = $BaseClipboardLength }
    if ($Mode)          { $callArgs.Mode          = $Mode }
    if ($PathToFile)    { $callArgs.PathToFile    = $PathToFile }
    if ($OutputPath)    { $callArgs.OutputPath    = $OutputPath }
    if ($ClipboardFile) { $callArgs.ClipboardFile = $ClipboardFile }
    Invoke-ClipboardFileTransfer @callArgs
}
