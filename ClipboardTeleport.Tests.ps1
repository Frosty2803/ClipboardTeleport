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
