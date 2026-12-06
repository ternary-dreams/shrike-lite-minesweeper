# Shrike-Lite Minesweeper

Hardware-accelerated **9×9 Minesweeper** running across the **Renesas ForgeFPGA (`SLG47910V`)**, **Raspberry Pi RP2040 (`MicroPython`)**, and **Windows PowerShell** on the **Vicharak Shrike-Lite** development board — with zero external terminal emulators or host Python packages required.

---

## Live Terminal Preview

```text
+==============================================================+
|  SHRIKE-LITE MINESWEEPER  (RP2040 + ForgeFPGA SLG47910V)     |
+==============================================================+
  State: PLAYING    Mines: 10   Time: 000s   Cursor: (5,5)

          1   2   3   4   5   6   7   8   9 
       +-------------------------------------+
     1 |  #   #   #   #   #   #   1   .   .  |
     2 |  #   #   #   #   #   #   1   .   .  |
     3 |  #   #   #   1   1   1   1   .   .  |
     4 |  #   #   #   1   .   .   .   .   .  |
     5 |  #   #   2   1  [.]  .   .   1   1  |
     6 |  #   #   1   .   .   1   1   2   #  |
     7 |  #   #   2   .   .   2   #   #   #  |
     8 |  #   #   2   .   .   2   #   #   #  |
     9 |  #   #   2   .   .   1   #   #   #  |
       +-------------------------------------+

  Keys: [Arrows/WASD] Move  [Space] Reveal/Chord  [F] Flag  [N] New  [P] Ping RNG  [Q] Quit
  > Sampled 22 SPI bytes from FPGA LFSR (12 rejected >=81).

  ------------------------------------------------------------------------------
  ForgeFPGA RNG : ONLINE (SLG47910V SIG=0xA5)  |  16-bit LFSR Seed: 0x7004
  LFSR Samples  : 0x6E 0x6C 0x9D 0xFB 0x74 0xE4 0x6B 0x5B ...
  Rejection Stat: 22 SPI bytes drawn, 12 rejected (>=81), 0 dup/safe
```

---

## 3-Layer Hardware–Software Architecture

| Layer | Target Silicon / Host | Responsibility & Key Implementation Detail |
| :--- | :--- | :--- |
| **1. Hardware RNG & LED Controller** | **ForgeFPGA (`SLG47910V`)** | Free-running **50 MHz 16-bit maximal-length Galois LFSR** ($x^{16}+x^{14}+x^{13}+x^{11}+1$, period $2^{16}-1 = 65,535$) clocked every `20 ns` so human keypress timing injects genuine phase entropy. Exposes XOR-folded 8-bit samples, atomic 16-bit seed snapshots (`0xC1`/`0xC2`), silicon signature readback (`0x5A` → `0xA5`), and autonomous hardware LED control over a **1 MHz SPI Mode 0 target**. |
| **2. Bitstream Loader & Game Engine** | **RP2040 (`MicroPython`)** | Programs `minesweeper_lfsr.bin` onto the ForgeFPGA on boot via `shrike.flash()`, verifies silicon signature `0xA5`, waits for the player's first move before sampling the 50 MHz LFSR (guaranteeing a safe opening click), applies **zero-bias 7-bit rejection sampling** (discards `sample >= 81` and duplicates) to place 10 mines on the 9×9 grid, runs iterative BFS/stack flood-fill & chording, and streams flicker-free VT100 ANSI frames over USB CDC (`115200 8N1`). |
| **3. Native Terminal Client & Deployer** | **Windows PowerShell (`5.1+` / `7+`)** | Zero external tools (`screen` / `minicom` / `PuTTY` / `pyserial` not needed). Uses native `.NET System.IO.Ports.SerialPort`, `[Console]::ReadKey($true)`, and Win32 `ENABLE_VIRTUAL_TERMINAL_PROCESSING` (`host/minesweeper.ps1`), paired with a pure-PowerShell MicroPython Raw-REPL uploader (`host/deploy.ps1`). |

Full pinout table, LFSR polynomial, and SPI opcode specification: [`docs/hardware_software_contract.md`](docs/hardware_software_contract.md)

---

## Hardware LED Feedback

Both onboard LEDs on the Shrike-Lite provide real-time physical game feedback:

- **ForgeFPGA Blue LED (`GPIO16` / Package Pin 7)**:
  - **Game Over (Mine Detonated)**: Sends SPI opcode `0xEE` — switches `GPIO16` onto a 23-bit FPGA fabric clock divider (`blink_div[22]`), flashing an autonomous **~6 Hz hardware alarm blink** with zero MCU polling.
  - **Victory (Board Cleared)**: Sends SPI opcode `0xAB` — lights the FPGA blue LED **solid ON**.
  - **New Game / Ready**: Sends SPI opcode `0xFF` — turns the FPGA LED **OFF**.
- **RP2040 Green/Amber LED (`GPIO 4`)**:
  - Pulses during SPI hardware RNG bursts (first-click mine generation and live `[P]` LFSR pings).

---

## ForgeFPGA Resource Utilization (`SLG47910V`)

| Resource | Used | Available | Utilization |
| :--- | ---: | ---: | ---: |
| **CLB LUT5s** | 142 | 1,120 | **12.68%** |
| **Flip-Flops (CLB + IOB)** | 85 | 1,120 | **7.59%** |
| **Logic CLBs** | 25 | 140 | **17.86%** |
| **GPIOs** | 6 | 19 | **31.58%** |
| **50 MHz Internal OSC** | 1 | 1 | **100.00%** |

Pre-built MCU bitstream (`46,408` bytes) is included at [`fpga/bitstream/minesweeper_lfsr.bin`](fpga/bitstream/minesweeper_lfsr.bin).

---

## Quick Start (Plug & Play on Windows)

### Prerequisites
- A **Vicharak Shrike-Lite** flashed with the standard [Shrike MicroPython UF2](https://github.com/vicharak-in/shrike) (which provides the built-in `shrike.flash()` FPGA programmer).
- Windows PowerShell (`5.1` built into Windows, or PowerShell `7+`).

### 1. Deploy Bitstream & Firmware Over USB
Plug in the Shrike-Lite over USB and run:
```powershell
.\host\deploy.ps1
```
*(Auto-detects the RP2040 USB CDC COM port, or pass `-PortName COM3` explicitly. Uploads `minesweeper_lfsr.bin` + `firmware/main.py` via MicroPython Raw REPL, verifies exact byte lengths, and soft-reboots into the game.)*

### 2. Launch Minesweeper in PowerShell
```powershell
.\host\minesweeper.ps1
```
*(Or `.\host\minesweeper.ps1 -PortName COM3`.)*

### 3. Controls

| Key | Action |
| :--- | :--- |
| **`Arrow Keys`** or **`W` `A` `S` `D`** | Move cursor across the 9×9 board (wraps around edges) |
| **`Space`** or **`Enter`** | **Reveal** tile under cursor (1st reveal latches live 50 MHz FPGA LFSR entropy; pressing on an already-revealed number with matching adjacent flags **chords** its neighbors) |
| **`F`** | Toggle **Flag** (`F`) on an unrevealed tile |
| **`P`** | **Live-Ping** the ForgeFPGA LFSR over SPI (updates the 16-bit seed & live sample bytes in the footer) |
| **`N`** | Start a **New Game** (resets board & turns off FPGA alarm LED) |
| **`R`** | Force full ANSI screen redraw |
| **`Q`** or **`Ctrl+C`** | Quit client and restore console cursor |

---

## Re-Synthesizing the FPGA Bitstream from Verilog (Optional)

If you modify the Verilog under [`fpga/ffpga/src/`](fpga/ffpga/src/):
1. Open **Renesas Go Configure Software Hub** (ForgeFPGA Workshop).
2. Click **Open Project** and select [`fpga/minesweeper_lfsr.ffpga`](fpga/minesweeper_lfsr.ffpga) — all Shrike-Lite I/O pads (`OSC_CLK`, `GPIO5` active-low reset, `GPIO12..15` SPI0, and `GPIO16` user LED) are pre-mapped.
3. Click **Synthesize** → **Generate Bitstream**.
4. Run `.\host\deploy.ps1` — it automatically picks up `fpga/ffpga/build/bitstream/FPGA_bitstream_MCU.bin`, copies it to `fpga/bitstream/minesweeper_lfsr.bin`, and flashes the board.

---

## Repository Structure

```text
shrike-lite-minesweeper/
├── docs/
│   └── hardware_software_contract.md   # Pinout, LFSR polynomial, SPI opcodes & serial protocol
├── fpga/
│   ├── minesweeper_lfsr.ffpga          # Pre-mapped Go Configure project for SLG47910V
│   ├── bitstream/
│   │   ├── minesweeper_lfsr.bin        # Synthesized 46,408-byte ForgeFPGA MCU bitstream
│   │   └── README.md
│   ├── ffpga/src/
│   │   ├── top.v                       # Top-level SPI command decoder, LED divider & IO pads
│   │   ├── lfsr16_rng.v                # 50 MHz 16-bit maximal-length Galois LFSR
│   │   └── spi_target.v                # Synchronized SPI Mode 0 target
│   └── sim/
│       └── tb_top.v                    # Self-checking Verilog simulation testbench
├── firmware/
│   └── main.py                         # RP2040 MicroPython bitstream loader + Minesweeper engine
└── host/
    ├── deploy.ps1                      # Zero-dependency PowerShell Raw-REPL uploader
    └── minesweeper.ps1                 # Zero-dependency PowerShell ANSI game client
```

---

## License

Released under the [MIT License](LICENSE).
