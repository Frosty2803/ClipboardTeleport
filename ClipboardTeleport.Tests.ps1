$scriptDir = Split-Path -Path $MyInvocation.MyCommand.Path -Parent
$scriptPath = Join-Path $scriptDir 'ClipboardTeleport.ps1'

. $scriptPath

Describe 'ClipboardTeleport helper functions' {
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

    It 'reads mode from user after invalid response' {
        $responses = [System.Collections.Generic.Queue[string]]::new()
        $responses.Enqueue('bad')
        $responses.Enqueue('receiver')

        Mock Read-Host {
            $responses.Dequeue()
        }

        Read-ModeFromUser | Should -Be 'receiver'
    }

    It 'reads path from user and resolves it' {
        $resolved = [pscustomobject]@{ Path = 'C:\temp\test.zip' }
        Mock Read-Host { 'C:\temp\test.zip' }
        Mock Resolve-Path { $resolved }

        Read-PathFromUser | Should -Be 'C:\temp\test.zip'
    }

    It 'returns the configured output path when user enters blank' {
        $global:OutputPath = 'ReceivedFromClipboard.zip'
        Mock Read-Host { '' }

        Read-OutputPathFromUser | Should -Be 'ReceivedFromClipboard.zip'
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
    It 'transfers a zip archive via file-backed clipboard and reconstructs it' {
        $testFolder = Join-Path $env:TEMP "ClipboardTeleportTest_$([guid]::NewGuid())"
        New-Item -Path $testFolder -ItemType Directory | Out-Null

        try {
            $inputFile = Join-Path $testFolder 'message.txt'
            Set-Content -Path $inputFile -Value 'This is a clipboard transfer test.' -Encoding UTF8

            $zipPath = Join-Path $testFolder 'input.zip'
            $zipSourceFolder = Join-Path $testFolder 'zip-source'
            New-Item -Path $zipSourceFolder -ItemType Directory | Out-Null
            Copy-Item -Path $inputFile -Destination $zipSourceFolder

            Add-Type -AssemblyName System.IO.Compression.FileSystem
            [System.IO.Compression.ZipFile]::CreateFromDirectory($zipSourceFolder, $zipPath)

            $receivedZip = Join-Path $testFolder 'received.zip'
            $clipboardFile = Join-Path $testFolder 'clipboard.txt'

            $senderJob = Start-Job -ScriptBlock {
                param($scriptPath, $zipPath, $clipboardFile)
                . $scriptPath
                Invoke-ClipboardZipTransfer -Mode sender -PathToZip $zipPath -BaseClipboardLength 512 -ClipboardFile $clipboardFile
            } -ArgumentList $scriptPath, $zipPath, $clipboardFile

            $receiverJob = Start-Job -ScriptBlock {
                param($scriptPath, $receivedZip, $clipboardFile)
                . $scriptPath
                Invoke-ClipboardZipTransfer -Mode receiver -OutputPath $receivedZip -ClipboardFile $clipboardFile
            } -ArgumentList $scriptPath, $receivedZip, $clipboardFile

            $all = Wait-Job -Job $senderJob, $receiverJob -Timeout 120
            $all | Where-Object { $_.State -ne 'Completed' } | Should -BeEmpty

            Receive-Job -Job $senderJob | Out-Null
            Receive-Job -Job $receiverJob | Out-Null

            $senderJob.ChildJobs[0].JobStateInfo.State | Should -Be 'Completed'
            $receiverJob.ChildJobs[0].JobStateInfo.State | Should -Be 'Completed'

            $expectedHash = (Get-FileHash -Path $zipPath -Algorithm SHA256).Hash
            $actualHash = (Get-FileHash -Path $receivedZip -Algorithm SHA256).Hash
            $actualHash | Should -Be $expectedHash
        } finally {
            if (Test-Path -Path $testFolder) {
                Remove-Item -Path $testFolder -Recurse -Force
            }
        }
    }
}
