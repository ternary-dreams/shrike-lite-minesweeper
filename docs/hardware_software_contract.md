# Hardware-Software Contract: Shrike-Lite Minesweeper

This document freezes the boundary and communication protocol across all three layers of **Shrike-Lite Minesweeper**:
1. **ForgeFPGA (`SLG47910V`)** — True hardware entropy / pseudo-random generator via a free-running 50 MHz 16-bit maximal-length Galois LFSR + SPI Mode 0 target.
2. **RP2040 (`MicroPython`)** — FPGA bitstream programmer, rejection-sampling mine placer, 9×9 Minesweeper game engine (flood-fill, chord, flagging, first-click safety), and ANSI escape frame renderer over USB CDC.
3. **Windows PowerShell (`host/minesweeper.ps1`)** — Zero-dependency native `.NET System.IO.Ports.SerialPort` + `[Console]::ReadKey($true)` terminal client.

---

## 1. Physical Interconnect (Shrike-Lite PCB)

| Signal | RP2040 Pin | ForgeFPGA Package Pin | ForgeFPGA Logical Port | Top-Level Verilog Port | Direction |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **FPGA_PWR** | `GPIO 12` | `PWR` | Power Switch | *(handled by `shrike.flash`)* | RP2040 → FPGA |
| **FPGA_EN** | `GPIO 13` | `EN` | Enable | *(handled by `shrike.flash`)* | RP2040 → FPGA |
| **SPI_MISO** | `GPIO 0` (SPI0 RX) | `PIN 6` | `GPIO15` (`IOB_xy[0:23]`) | `spi_miso` / `spi_miso_en` | FPGA → RP2040 |
| **SPI_SS_N** | `GPIO 1` (Manual CS) | `PIN 4` | `GPIO13` (`IOB_xy[0:10]`) | `spi_ss_n` | RP2040 → FPGA |
| **SPI_SCK** | `GPIO 2` (SPI0 SCK) | `PIN 3` | `GPIO12` (`IOB_xy[0:9]`) | `spi_sck` | RP2040 → FPGA |
| **SPI_MOSI** | `GPIO 3` (SPI0 TX) | `PIN 5` | `GPIO14` (`IOB_xy[0:22]`) | `spi_mosi` | RP2040 → FPGA |
| **FPGA_RST_N** | `GPIO 14` | `PIN 18` | `GPIO5` (`IOB_xy[31:4]`) | `rst_n` (Active-Low) | RP2040 → FPGA |
| **FPGA_LED** | *(Onboard Blue LED)* | `PIN 7` | `GPIO16` (`IOB_xy[31:6]`) | `led` / `led_en` | FPGA Output |
| **MCU_LED** | `GPIO 4` | — | — | — | RP2040 Output |
| **SYS_CLK** | — | Internal 50 MHz OSC | `OSC_CLK` / `OSC_EN` | `clk` / `clk_en` | FPGA Internal |

---

## 2. Layer 1 — ForgeFPGA (`SLG47910V`) Hardware RNG Contract

### Free-Running 16-bit Maximal-Length Galois LFSR
- **Clock**: 50 MHz internal oscillator (`clk`), running continuously on every clock edge (`20 ns` period).
- **Polynomial**: $x^{16} + x^{14} + x^{13} + x^{11} + 1$ (`16'hB400` feedback mask), maximal period $2^{16} - 1 = 65,535$ non-zero states.
- **Reset Seed**: `16'hACE1` on `rst_n == 0` (with an additional hardware self-heal guard ensuring state `16'h0000` immediately jumps to `16'hACE1`).
- **Human Timing Entropy**: Because the 50 MHz LFSR cycles through all 65,535 states ~763 times per second completely asynchronously to the user's `New Game` / first-move keypress over USB, the exact microsecond of user input selects an unpredictable slice of the LFSR trajectory.

### SPI Mode 0 Register / Command Protocol (`1 MHz`, `CPOL=0`, `CPHA=0`, `MSB First`)
Each SPI transaction is an atomic 1-byte (`CS_N` low → 8 SCK pulses → `CS_N` high) full-duplex exchange.
- **Default MISO behavior**: At every `o_tx_data_hold` boundary (when `CS_N` asserts low), if no special readback is pending, the FPGA loads a **freshly decorrelated 8-bit LFSR sample** (`lfsr_reg[7:0] ^ lfsr_reg[15:8]`) onto MISO.
- **MOSI Commands** (evaluated when 8 bits complete on `rx_valid_pulse`, preparing `next_tx` or toggling hardware state):

| MOSI Byte | Command Name | Action & Next MISO Response |
| :--- | :--- | :--- |
| `0x00` (or `0xR1`) | `CMD_SAMPLE_RNG` | Default sample fetch: MISO immediately returns live 8-bit folded LFSR byte (`lfsr[7:0] ^ lfsr[15:8]`). |
| `0x5A` | `CMD_PING_SIG` | Queues fixed hardware signature `0xA5` for the **next** SPI byte transfer (verifies custom Minesweeper LFSR bitstream is active vs. unconnected bus). |
| `0xC1` | `CMD_LATCH_SEED` | Captures an atomic 16-bit snapshot of `lfsr_reg`; queues `seed_snapshot[15:8]` (high byte) for the next transfer. |
| `0xC2` | `CMD_READ_SEED_LO` | Queues `seed_snapshot[7:0]` (low byte of the latched 16-bit LFSR state) for the next transfer. |
| `0xAB` | `CMD_LED_ON` | Drives onboard ForgeFPGA LED (`GPIO16`) **HIGH** (used on Win / Mine Activity). |
| `0xFF` | `CMD_LED_OFF` | Drives onboard ForgeFPGA LED (`GPIO16`) **LOW**. |
| `0xEE` | `CMD_LED_BLINK` | Enables hardware 4 Hz blink mode on ForgeFPGA LED (used when a mine detonates!). |

---

## 3. Layer 2 — RP2040 (`MicroPython`) Game Engine Contract

### Boot & Bitstream Loading
1. Calls `shrike.flash("minesweeper_lfsr.bin")` on startup to program the `SLG47910V` over the internal SPI config bus.
2. Pulses `GPIO 14` (`rst_n`) low for `20 ms`, then high, initializing the FPGA LFSR and SPI target.
3. Verifies hardware signature by sending `0x5A` followed by `0x00` and confirming `0xA5` is returned (sets `FPGA_RNG: VERIFIED (0xA5)` in the UI footer; if missing, clearly flags `BITSTREAM MISSING / FALLBACK` and refuses to fake hardware verification).

### Rejection-Sampled Mine Placement (9×9 Grid, 10 Mines)
- Triggered on **first cell reveal** (guarantees the player's first revealed cell is never a mine) or upon `New Game` after first reveal:
  1. Latches the current 16-bit FPGA LFSR state via `0xC1` / `0xC2` (`FPGA LFSR Seed: 0xXXXX`).
  2. Repeatedly clocks single-byte SPI reads (`0x00`), masking to 7 bits (`sample = raw_byte & 0x7F`, range `0..127`).
  3. **Rejection rule**:
     - Discard if `sample >= 81` (eliminates modulo bias across the 81 cells `0..80`).
     - Discard if `sample == safe_first_idx` (first-click protection) or if `sample` already contains a mine.
  4. Records the raw hex stream of accepted/sampled FPGA bytes (`Samples: 0x4A 0x13 ...`) and total SPI bytes drawn + rejected count so anyone watching the demo can verify genuine hardware LFSR entropy in the PowerShell footer.

### Game Mechanics
- **Grid**: `9 × 9` (`81` cells), `10` mines.
- **Flood Fill**:Iterative queue/stack BFS/DFS (avoids MicroPython recursion depth limits) expanding `0`-adjacent-mine regions and their numbered border.
- **Flagging & Chording**: Toggle flags (`F`) with remaining mine counter (`10 - flags`); chord reveal (`C` or `Space` on an already-revealed number when adjacent flags equal its number).
- **Win / Loss Hardware Feedback**:
  - Each FPGA RNG burst pulses the RP2040 LED (`GPIO 4`).
  - Winning turns the FPGA LED (`GPIO16`) solid ON (`0xAB`).
  - Hitting a mine switches the FPGA LED into hardware 4 Hz alarm blink (`0xEE`).

### USB CDC Serial Stream Protocol (`115200 8N1`)
- **Host → RP2040** (Single ASCII bytes, non-blocking `uselect.poll` on `sys.stdin`):
  - `W` / `A` / `S` / `D` (or `U` / `L` / `D` / `R` mapped from Arrow keys by PowerShell): Move cursor on 9×9 grid (with wrap-around).
  - ` ` (Space) or `E`: Reveal cell under cursor (or chord if already revealed).
  - `F`: Toggle flag `?`/`⚑` on unrevealed cell.
  - `N`: Start a new game (leaves mines unplaced until first reveal so user timing injects fresh 50 MHz LFSR entropy).
  - `P`: Live-ping the FPGA LFSR right now (fetches 4 fresh live LFSR bytes + 16-bit state snapshot and updates the telemetry footer live!).
  - `R`: Redraw full ANSI frame (sent automatically when PowerShell connects).
- **RP2040 → Host**:
  - Streams self-contained **VT100 / ANSI escape frames** (`\x1b[H` cursor home, `\x1b[?25l` hide cursor, box-drawing 9×9 colorized board, game timer, and a 3-line **ForgeFPGA Hardware Telemetry Footer** showing `FPGA Status`, `16-bit LFSR Seed`, `Raw Sample Bytes`, and `Rejection Sampling Stats`).

---

## 4. Layer 3 — Windows PowerShell (`host/minesweeper.ps1`) Contract

- Zero external dependencies (no `putty`, `minicom`, `screen`, or Python serial packages required to play).
- Enables Windows Console Virtual Terminal Processing (`ENABLE_VIRTUAL_TERMINAL_PROCESSING` via Win32 P/Invoke fallback + `$OutputEncoding = [Text.Encoding]::UTF8`) so ANSI colors and Unicode/ASCII borders render crisply in Windows PowerShell 5.1 and Windows Terminal.
- Opens `System.IO.Ports.SerialPort` (`115200, None, 8, One`, `DtrEnable = $true`, `RtsEnable = $true` — required by RP2040 USB CDC!).
- Reads keystrokes via `[Console]::ReadKey($true)` without echo, translates Arrow keys / `WASD` / `Space` / `Enter` / `F` / `N` / `P` / `Q` into single-byte commands sent immediately over serial, and writes incoming ANSI frames straight to `[Console]::Write(...)`.
