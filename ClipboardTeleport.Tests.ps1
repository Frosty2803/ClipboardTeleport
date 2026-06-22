$scriptDir = Split-Path -Path $MyInvocation.MyCommand.Path -Parent
$scriptPath = Join-Path $scriptDir 'ClipboardTeleport.ps1'

if (-not (Get-Module -ListAvailable -Name Pester)) {
    Write-Error "Pester is not installed. Install it with: Install-Module -Name Pester -Scope CurrentUser -Force"
    exit 1
}

Import-Module Pester -ErrorAction Stop

Describe 'ClipboardTeleport helper functions' {
    BeforeAll {
        . (Resolve-Path $scriptPath)
    }

    BeforeEach {
        Remove-Variable ClipboardFile -ErrorAction SilentlyContinue
    }

    It 'computes SHA256 hash text correctly' {
        $expected = ([System.BitConverter]::ToString((New-Object System.Security.Cryptography.SHA256Managed).ComputeHash([System.Text.Encoding]::UTF8.GetBytes('hello')))).Replace('-', '').ToLowerInvariant()
        Get-HashString 'hello' | Should -Be $expected
    }

    It 'waits until clipboard text changes' {
        $responses = [System.Collections.Generic.Queue[string]]::new()
        $responses.Enqueue('same')
        $responses.Enqueue('changed')

        Mock Get-ClipboardText {
            if ($responses.Count -gt 1) {
                $responses.Dequeue()
            } else {
                $responses.Peek()
            }
        }

        Wait-UntilClipboardChanges -Previous 'same' -TimeoutSeconds 5 -PollMilliseconds 10 | Should -Be 'changed'
    }

    It 'returns sender when Enter is pressed with no navigation' {
        Mock Read-ConsoleKey {
            [System.ConsoleKeyInfo]::new([char]13, [System.ConsoleKey]::Enter, $false, $false, $false)
        }

        Read-ModeFromUser | Should -Be 'sender'
    }

    It 'returns receiver when DownArrow then Enter is pressed' {
        $keys = [System.Collections.Generic.Queue[System.ConsoleKeyInfo]]::new()
        $keys.Enqueue([System.ConsoleKeyInfo]::new([char]0,  [System.ConsoleKey]::DownArrow, $false, $false, $false))
        $keys.Enqueue([System.ConsoleKeyInfo]::new([char]13, [System.ConsoleKey]::Enter,     $false, $false, $false))

        Mock Read-ConsoleKey { $keys.Dequeue() }

        Read-ModeFromUser | Should -Be 'receiver'
    }

    It 'reads path from user and resolves it' {
        $resolved = [pscustomobject]@{ Path = 'C:\temp\test.zip' }
        Mock Read-Host { 'C:\temp\test.zip' }
        Mock Resolve-Path { $resolved }

        Read-PathFromUser | Should -Be 'C:\temp\test.zip'
    }

    It 'uses a file-backed clipboard when ClipboardFile is set' {
        $clipboardFile = Join-Path $scriptDir 'ClipboardTeleport.temp.clip'
        Remove-Item -Path $clipboardFile -ErrorAction SilentlyContinue
        $global:ClipboardFile = $clipboardFile

        Set-ClipboardText 'clipboard-content'
        Get-ClipboardText | Should -Be 'clipboard-content'

        Remove-Item -Path $clipboardFile -Force -ErrorAction SilentlyContinue
    }
}

Describe 'ClipboardTeleport end-to-end transfer' {
    It 'transfers a file between a sender shell and a receiver shell via ClipboardFile' {
        $clipboardFile = Join-Path $scriptDir 'e2e-test.clip'
        $sourceFile    = Join-Path $scriptDir 'e2e-source.tmp'
        $receivedFile  = Join-Path $scriptDir 'e2e-received.tmp'
        $testBytes     = [System.Text.Encoding]::UTF8.GetBytes('Hello, ClipboardTeleport! End-to-end test.')

        [System.IO.File]::WriteAllBytes($sourceFile, $testBytes)
        Remove-Item $clipboardFile, $receivedFile -ErrorAction SilentlyContinue

        $receiverJob = Start-Job -ScriptBlock {
            param($sp, $cf, $op)
            . $sp
            Invoke-ClipboardFileTransfer -Mode receiver -ClipboardFile $cf -OutputPath $op
        } -ArgumentList $scriptPath, $clipboardFile, $receivedFile

        Start-Sleep -Milliseconds 300

        $senderJob = Start-Job -ScriptBlock {
            param($sp, $pf, $cf)
            . $sp
            Invoke-ClipboardFileTransfer -Mode sender -PathToFile $pf -ClipboardFile $cf -BaseClipboardLength 4096
        } -ArgumentList $scriptPath, $sourceFile, $clipboardFile

        try {
            $null = Wait-Job -Job $senderJob, $receiverJob -Timeout 30

            Write-Host '--- sender output ---' -ForegroundColor Cyan
            $senderJob.ChildJobs[0].Information  | ForEach-Object { Write-Host $_.MessageData }
            $senderJob.ChildJobs[0].Error        | ForEach-Object { Write-Host "ERROR: $_" -ForegroundColor Red }

            Write-Host '--- receiver output ---' -ForegroundColor Cyan
            $receiverJob.ChildJobs[0].Information | ForEach-Object { Write-Host $_.MessageData }
            $receiverJob.ChildJobs[0].Error       | ForEach-Object { Write-Host "ERROR: $_" -ForegroundColor Red }

            $senderJob.State   | Should -Be 'Completed'
            $receiverJob.State | Should -Be 'Completed'
            Test-Path $receivedFile | Should -BeTrue
            [System.IO.File]::ReadAllBytes($receivedFile) | Should -Be $testBytes
        } finally {
            Stop-Job   $senderJob, $receiverJob -ErrorAction SilentlyContinue
            Remove-Job $senderJob, $receiverJob -Force -ErrorAction SilentlyContinue
            Remove-Item $sourceFile, $clipboardFile, $receivedFile -ErrorAction SilentlyContinue
        }
    }

    It 'transfers a multi-chunk binary file across many sequence numbers' {
        $clipboardFile = Join-Path $scriptDir 'e2e-multi.clip'
        $sourceFile    = Join-Path $scriptDir 'e2e-multi-source.bin'
        $receivedFile  = Join-Path $scriptDir 'e2e-multi-received.bin'

        # ~6 KB of pseudo-random bytes => base64 ~8 KB; with a 1024-char chunk
        # the transfer spans roughly 8 sequence numbers.
        $rng = [System.Random]::new(1234)
        $testBytes = New-Object byte[] 6144
        $rng.NextBytes($testBytes)

        [System.IO.File]::WriteAllBytes($sourceFile, $testBytes)
        Remove-Item $clipboardFile, $receivedFile -ErrorAction SilentlyContinue

        $receiverJob = Start-Job -ScriptBlock {
            param($sp, $cf, $op)
            . $sp
            Invoke-ClipboardFileTransfer -Mode receiver -ClipboardFile $cf -OutputPath $op
        } -ArgumentList $scriptPath, $clipboardFile, $receivedFile

        Start-Sleep -Milliseconds 300

        $senderJob = Start-Job -ScriptBlock {
            param($sp, $pf, $cf)
            . $sp
            Invoke-ClipboardFileTransfer -Mode sender -PathToFile $pf -ClipboardFile $cf -BaseClipboardLength 1024
        } -ArgumentList $scriptPath, $sourceFile, $clipboardFile

        try {
            $null = Wait-Job -Job $senderJob, $receiverJob -Timeout 60

            Write-Host '--- sender output ---' -ForegroundColor Cyan
            $senderJob.ChildJobs[0].Information  | ForEach-Object { Write-Host $_.MessageData }
            $senderJob.ChildJobs[0].Error        | ForEach-Object { Write-Host "ERROR: $_" -ForegroundColor Red }

            Write-Host '--- receiver output ---' -ForegroundColor Cyan
            $receiverJob.ChildJobs[0].Information | ForEach-Object { Write-Host $_.MessageData }
            $receiverJob.ChildJobs[0].Error       | ForEach-Object { Write-Host "ERROR: $_" -ForegroundColor Red }

            $senderJob.State   | Should -Be 'Completed'
            $receiverJob.State | Should -Be 'Completed'
            Test-Path $receivedFile | Should -BeTrue
            [System.IO.File]::ReadAllBytes($receivedFile) | Should -Be $testBytes
        } finally {
            Stop-Job   $senderJob, $receiverJob -ErrorAction SilentlyContinue
            Remove-Job $senderJob, $receiverJob -Force -ErrorAction SilentlyContinue
            Remove-Item $sourceFile, $clipboardFile, $receivedFile -ErrorAction SilentlyContinue
        }
    }
}
