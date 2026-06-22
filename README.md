# ClipboardTeleport

A PowerShell utility for transferring a zip archive between two machines using the clipboard.

This is useful when direct file exchange is blocked or copy/paste is restricted for large files. The script converts the zip file to Base64 text, sends it in clipboard chunks, and reconstructs the zip on the receiver side.

## Files

- `ClipboardTeleport.ps1` — main script for sender and receiver modes.
- `ClipboardTeleport.Tests.ps1` — Pester test suite for helper functions and full transfer flow.

## Requirements

- PowerShell 7+ / PowerShell Core
- `Get-Clipboard` and `Set-Clipboard` must be available on both hosts (standard in PowerShell on Windows and supported on PowerShell Core).
- Clipboard access on both systems.

## Usage

### Sender mode

Run the script on the machine that has the zip file:

```powershell
.\\ClipboardTeleport.ps1 -Mode sender -PathToZip .\archive.zip
```

Optionally specify the initial chunk length:

```powershell
.\\ClipboardTeleport.ps1 -Mode sender -PathToZip .\archive.zip -BaseClipboardLength 1500000
```

If `-Mode` is omitted, the script prompts for `sender` or `receiver`.

### Receiver mode

Run the script on the receiving machine:

```powershell
.\\ClipboardTeleport.ps1 -Mode receiver
```

The script prompts for the output path by default, or you can pass one explicitly:

```powershell
.\\ClipboardTeleport.ps1 -Mode receiver -OutputPath .\ReceivedArchive.zip
```

## Testing

This repository includes a Pester suite for unit tests and an end-to-end transfer test.

Run the tests with PowerShell 7+:

```powershell
pwsh -Command "Invoke-Pester -Path .\ClipboardTeleport.Tests.ps1"
```

If `Invoke-Pester` is not installed, add the `Pester` module first:

```powershell
Install-Module -Name Pester -Scope CurrentUser -Force
```

The test suite uses a file-backed clipboard provider so it can run without modifying the host clipboard.

## How it works

1. The sender reads the zip file and converts it to a Base64 string.
2. The sender places a ready signal on the clipboard and waits for the receiver to acknowledge.
3. The sender writes chunks of Base64 text to the clipboard.
4. The receiver polls the clipboard and computes a hash for each chunk.
5. The receiver returns the chunk hash and length back to the clipboard.
6. The sender verifies the acknowledgement and moves to the next chunk.
7. When the transfer is complete, the sender writes a done signal.
8. The receiver decodes the assembled Base64 text into the original zip.

## Tips

- Start the receiver first, then start the sender.
- If clipboard transfer fails on a chunk, the sender reduces the chunk size and retries.
- This approach is best for environments where standard file transfer methods are blocked, but clipboard copy/paste is still allowed.

## Notes

- This script is designed for text clipboard transfer only.
- Ensure the clipboard is not modified manually while the transfer is in progress.
- If you need to share this repository, push the `README.md` and script to GitHub.
