<#
.SYNOPSIS
    Native Windows PowerShell Client for Shrike-Lite Minesweeper.
.DESCRIPTION
    Zero external dependencies (no PuTTY, screen, minicom, or pyserial).
    Uses .NET System.IO.Ports.SerialPort + [Console]::ReadKey($true) + Windows
    Virtual Terminal ANSI mode to stream the 9x9 Minesweeper board and live
    ForgeFPGA (SLG47910V) LFSR hardware entropy telemetry over USB CDC.
.PARAMETER PortName
    Serial COM port of Shrike-Lite (auto-detects USB CDC port if omitted).
#>
param (
    [string]$PortName = "",
    [int]$BaudRate = 115200
)

$ErrorActionPreference = "Stop"

# ----------------------------------------------------------------------------
# 1. Enable Windows Console Virtual Terminal Processing (ANSI Escape Support)
# ----------------------------------------------------------------------------
$vtCode = @"
using System;
using System.Runtime.InteropServices;
public static class Win32VtConsole {
    private const int STD_OUTPUT_HANDLE = -11;
    private const uint ENABLE_VIRTUAL_TERMINAL_PROCESSING = 0x0004;
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr GetStdHandle(int nStdHandle);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetConsoleMode(IntPtr hConsoleHandle, out uint lpMode);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool SetConsoleMode(IntPtr hConsoleHandle, uint dwMode);

    public static void EnableAnsi() {
        IntPtr handle = GetStdHandle(STD_OUTPUT_HANDLE);
        uint mode;
        if (GetConsoleMode(handle, out mode)) {
            SetConsoleMode(handle, mode | ENABLE_VIRTUAL_TERMINAL_PROCESSING);
        }
    }
}
"@

try {
    if (-not ("Win32VtConsole" -as [type])) {
        Add-Type -TypeDefinition $vtCode -Language CSharp -ErrorAction SilentlyContinue
    }
    [Win32VtConsole]::EnableAnsi()
} catch {
    # Windows Terminal / modern conhost already supports VT sequences
}

[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

# ----------------------------------------------------------------------------
# 2. Auto-Detect Shrike-Lite / RP2040 COM Port if Not Provided
# ----------------------------------------------------------------------------
if ([string]::IsNullOrWhiteSpace($PortName)) {
    $ports = [System.IO.Ports.SerialPort]::GetPortNames() | Sort-Object
    if ($ports.Count -eq 0) {
        Write-Host "[ERROR] No COM ports detected! Plug in your Shrike-Lite over USB and try again." -ForegroundColor Red
        exit 1
    }
    # Prefer RP2040 / MicroPython USB Serial Device (VID_2E8A) if WMI sees it
    $rpPort = Get-CimInstance Win32_PnPEntity -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match '\(COM\d+\)' -and ($_.DeviceID -match 'VID_2E8A' -or $_.Name -match 'USB Serial') } |
        Select-Object -First 1
    if ($rpPort -and ($rpPort.Name -match '\((COM\d+)\)')) {
        $PortName = $Matches[1]
    } else {
        $PortName = $ports[-1]
    }
}

Write-Host "Connecting to Shrike-Lite Minesweeper on $PortName @ $BaudRate baud..." -ForegroundColor Cyan

# ----------------------------------------------------------------------------
# 3. Open USB CDC Serial Port (DTR + RTS required for RP2040 USB CDC!)
# ----------------------------------------------------------------------------
$port = New-Object System.IO.Ports.SerialPort $PortName, $BaudRate, ([System.IO.Ports.Parity]::None), 8, ([System.IO.Ports.StopBits]::One)
$port.Encoding = [System.Text.Encoding]::UTF8
$port.DtrEnable = $true
$port.RtsEnable = $true
$port.ReadTimeout = 50
$port.WriteTimeout = 200

try {
    $port.Open()
} catch {
    Write-Host "[ERROR] Could not open $PortName : $($_.Exception.Message)" -ForegroundColor Red
    Write-Host "Available COM ports: $([System.IO.Ports.SerialPort]::GetPortNames() -join ', ')" -ForegroundColor Yellow
    exit 1
}

try {
    [Console]::TreatControlCAsInput = $true
    Clear-Host

    # Request immediate full ANSI redraw from RP2040
    Start-Sleep -Milliseconds 120
    $port.Write("R")

    :MainLoop while ($port.IsOpen) {
        # --- Stream ANSI Escape Frames from RP2040 to Console ---
        if ($port.BytesToRead -gt 0) {
            $incoming = $port.ReadExisting()
            if ($incoming.Length -gt 0) {
                [Console]::Write($incoming)
            }
        }

        # --- Non-Blocking Keyboard Input via [Console]::ReadKey($true) ---
        while ([Console]::KeyAvailable) {
            $keyInfo = [Console]::ReadKey($true)

            # Quit on Q or Ctrl+C
            if ($keyInfo.Key -eq [ConsoleKey]::Q -or
                (($keyInfo.Modifiers -band [ConsoleModifiers]::Control) -and $keyInfo.Key -eq [ConsoleKey]::C)) {
                break MainLoop
            }

            $outCmd = $null
            switch ($keyInfo.Key) {
                ([ConsoleKey]::UpArrow)    { $outCmd = "U" }
                ([ConsoleKey]::DownArrow)  { $outCmd = "D" }
                ([ConsoleKey]::LeftArrow)  { $outCmd = "L" }
                ([ConsoleKey]::RightArrow) { $outCmd = "M" }
                ([ConsoleKey]::W)          { $outCmd = "w" }
                ([ConsoleKey]::S)          { $outCmd = "s" }
                ([ConsoleKey]::A)          { $outCmd = "a" }
                ([ConsoleKey]::D)          { $outCmd = "d" }
                ([ConsoleKey]::Spacebar)   { $outCmd = " " }
                ([ConsoleKey]::Enter)      { $outCmd = " " }
                ([ConsoleKey]::F)          { $outCmd = "f" }
                ([ConsoleKey]::C)          { $outCmd = "c" }
                ([ConsoleKey]::N)          { $outCmd = "n" }
                ([ConsoleKey]::P)          { $outCmd = "p" }
                ([ConsoleKey]::R)          { $outCmd = "R" }
            }

            if ($null -ne $outCmd) {
                $port.Write($outCmd)
            }
        }

        Start-Sleep -Milliseconds 12
    }
} finally {
    # Restore normal cursor visibility & console state (PowerShell 5.1 + 7 compatible ESC)
    $esc = [char]27
    [Console]::Write("$esc[?25h$esc[0m`r`n")
    [Console]::TreatControlCAsInput = $false
    if ($port -and $port.IsOpen) {
        $port.Close()
    }
    Write-Host "Disconnected from Shrike-Lite ($PortName)." -ForegroundColor Yellow
}
