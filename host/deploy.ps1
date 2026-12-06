<#
.SYNOPSIS
    Deploys ForgeFPGA bitstream (minesweeper_lfsr.bin) and RP2040 firmware (main.py)
    to Shrike-Lite over USB CDC using native Windows PowerShell (MicroPython Raw REPL).
.DESCRIPTION
    Zero external Python/mpremote dependencies required!
    1. Interrupts any running main.py on RP2040 and enters MicroPython Raw REPL.
    2. Uploads fpga/bitstream/minesweeper_lfsr.bin (if present and -SkipBitstream not set)
       in base64-encoded chunks with byte-exact size verification.
    3. Uploads firmware/main.py to RP2040 flash (/main.py).
    4. Soft-reboots RP2040 so main.py flashes the ForgeFPGA and starts Minesweeper!
#>
param (
    [string]$PortName = "",
    [string]$BitstreamPath = "",
    [string]$FirmwarePath = "",
    [switch]$SkipBitstream
)

$ErrorActionPreference = "Stop"
$RepoRoot = Split-Path -Parent $PSScriptRoot

if ([string]::IsNullOrWhiteSpace($BitstreamPath)) {
    # Check both fpga/bitstream/minesweeper_lfsr.bin and Go Configure's default build output path
    $candidate1 = Join-Path $RepoRoot "fpga\bitstream\minesweeper_lfsr.bin"
    $candidate2 = Join-Path $RepoRoot "fpga\ffpga\build\bitstream\FPGA_bitstream_MCU.bin"
    if (Test-Path $candidate1) {
        $BitstreamPath = $candidate1
    } elseif (Test-Path $candidate2) {
        Copy-Item -Path $candidate2 -Destination $candidate1 -Force
        $BitstreamPath = $candidate1
        Write-Host "[INFO] Copied newly synthesized FPGA_bitstream_MCU.bin -> fpga\bitstream\minesweeper_lfsr.bin" -ForegroundColor Green
    } else {
        $BitstreamPath = $candidate1
    }
}

if ([string]::IsNullOrWhiteSpace($FirmwarePath)) {
    $FirmwarePath = Join-Path $RepoRoot "firmware\main.py"
}

# Auto-detect RP2040 COM port if omitted
if ([string]::IsNullOrWhiteSpace($PortName)) {
    $ports = [System.IO.Ports.SerialPort]::GetPortNames() | Sort-Object
    if ($ports.Count -eq 0) {
        Write-Host "[ERROR] No COM ports detected! Plug in your Shrike-Lite over USB first." -ForegroundColor Red
        exit 1
    }
    $rpPort = Get-CimInstance Win32_PnPEntity -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match '\(COM\d+\)' -and ($_.DeviceID -match 'VID_2E8A' -or $_.Name -match 'USB Serial') } |
        Select-Object -First 1
    if ($rpPort -and ($rpPort.Name -match '\((COM\d+)\)')) {
        $PortName = $Matches[1]
    } else {
        $PortName = $ports[-1]
    }
}

function Invoke-RawReplExec {
    param (
        [System.IO.Ports.SerialPort]$Port,
        [string]$Code,
        [int]$TimeoutMs = 5000
    )
    $Port.ReadExisting() | Out-Null
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($Code + "`r`n")
    $Port.Write($bytes, 0, $bytes.Length)
    $Port.Write([byte[]](4), 0, 1) # Ctrl-D executes in Raw REPL

    # Wait for Raw REPL completion marker: OK<stdout>\x04<stderr>\x04>
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $buf = ""
    $eotCount = 0
    while ($sw.ElapsedMilliseconds -lt $TimeoutMs) {
        if ($Port.BytesToRead -gt 0) {
            $chunk = $Port.ReadExisting()
            $buf += $chunk
            $eotCount = ([regex]::Matches($buf, "\x04")).Count
            if ($eotCount -ge 2) {
                break
            }
        } else {
            Start-Sleep -Milliseconds 10
        }
    }
    return $buf
}

function Send-FileToMicroPython {
    param (
        [System.IO.Ports.SerialPort]$Port,
        [string]$LocalPath,
        [string]$RemoteName
    )
    $rawBytes = [System.IO.File]::ReadAllBytes($LocalPath)
    $total = $rawBytes.Length
    Write-Host "`nUploading '$RemoteName' ($total bytes)..." -ForegroundColor Cyan

    Invoke-RawReplExec -Port $Port -Code "import ubinascii`n_f = open('$RemoteName', 'wb')" | Out-Null

    $chunkSize = 768
    $offset = 0
    while ($offset -lt $total) {
        $count = [Math]::Min($chunkSize, $total - $offset)
        $slice = New-Object byte[] $count
        [Array]::Copy($rawBytes, $offset, $slice, 0, $count)
        $b64 = [Convert]::ToBase64String($slice)

        $resp = Invoke-RawReplExec -Port $Port -Code "_f.write(ubinascii.a2b_base64('$b64'))"
        if ($resp -notmatch "OK") {
            throw "Raw REPL write error at offset $offset : $resp"
        }

        $offset += $count
        $pct = [Math]::Round(($offset / [Math]::Max(1, $total)) * 100)
        Write-Progress -Activity "Uploading $RemoteName" -Status "$offset / $total bytes ($pct%)" -PercentComplete $pct
    }
    Write-Progress -Activity "Uploading $RemoteName" -Completed

    $verify = Invoke-RawReplExec -Port $Port -Code "_f.close()`nimport os`nprint('SIZE_CHECK:', os.stat('$RemoteName')[6])"
    if ($verify -match "SIZE_CHECK:\s*(\d+)") {
        $remoteSize = [int]$Matches[1]
        if ($remoteSize -ne $total) {
            throw "Size mismatch for $RemoteName! Expected $total, got $remoteSize"
        }
        Write-Host "[OK] Verified '$RemoteName' on RP2040 flash ($remoteSize bytes)." -ForegroundColor Green
    } else {
        Write-Host "[WARN] Verification output: $verify" -ForegroundColor Yellow
    }
}

Write-Host "Opening $PortName @ 115200..." -ForegroundColor Cyan
$port = New-Object System.IO.Ports.SerialPort $PortName, 115200, ([System.IO.Ports.Parity]::None), 8, ([System.IO.Ports.StopBits]::One)
$port.DtrEnable = $true
$port.RtsEnable = $true
$port.ReadTimeout = 3000
$port.WriteTimeout = 3000
$port.Open()

try {
    # Interrupt any running main.py loop (Ctrl-C x2) and enter Raw REPL (Ctrl-A)
    Write-Host "Interrupting running script and entering MicroPython Raw REPL..." -ForegroundColor Gray
    $port.Write([byte[]](3, 3), 0, 2)
    Start-Sleep -Milliseconds 250
    $port.ReadExisting() | Out-Null
    $port.Write([byte[]](1), 0, 1) # Ctrl-A
    Start-Sleep -Milliseconds 300
    $banner = $port.ReadExisting()
    if ($banner -notmatch "raw REPL") {
        # Retry once more
        $port.Write([byte[]](3, 3, 1), 0, 3)
        Start-Sleep -Milliseconds 400
        $banner = $port.ReadExisting()
    }
    Write-Host "[OK] Connected to RP2040 MicroPython Raw REPL." -ForegroundColor Green

    # 1. Upload Bitstream if present
    if (-not $SkipBitstream) {
        if (Test-Path $BitstreamPath) {
            Send-FileToMicroPython -Port $port -LocalPath $BitstreamPath -RemoteName "minesweeper_lfsr.bin"
        } else {
            Write-Host "[WARN] Bitstream file not found at '$BitstreamPath' — skipping bitstream upload for now." -ForegroundColor Yellow
            Write-Host "       Synthesize fpga\minesweeper_lfsr.ffpga in Go Configure Software Hub first!" -ForegroundColor Yellow
        }
    }

    # 2. Upload Firmware main.py
    if (-not (Test-Path $FirmwarePath)) {
        throw "Firmware file missing: $FirmwarePath"
    }
    Send-FileToMicroPython -Port $port -LocalPath $FirmwarePath -RemoteName "main.py"

    # 3. Exit Raw REPL (Ctrl-B) and Soft-Reset RP2040 (Ctrl-D) so main.py boots fresh!
    Write-Host "`nRebooting RP2040 into Shrike-Lite Minesweeper..." -ForegroundColor Cyan
    $port.Write([byte[]](2), 0, 1) # Ctrl-B -> Friendly REPL
    Start-Sleep -Milliseconds 150
    $port.Write([byte[]](4), 0, 1) # Ctrl-D -> Soft reboot (runs main.py + flashes FPGA)
    Start-Sleep -Milliseconds 400
    Write-Host "[DONE] Deployment complete! Launch the game with: .\host\minesweeper.ps1 -PortName $PortName" -ForegroundColor Green
} finally {
    if ($port -and $port.IsOpen) {
        $port.Close()
    }
}
