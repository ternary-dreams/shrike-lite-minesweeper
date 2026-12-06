# ============================================================================
# Shrike-Lite Minesweeper -- RP2040 MicroPython Firmware (main.py)
# ============================================================================
# Responsibilities:
#   1. Programs ForgeFPGA (SLG47910V) on boot with "minesweeper_lfsr.bin".
#   2. Drives SPI0 Mode 0 (1 MHz) on GP0..GP3 + hardware reset on GP14.
#   3. Verifies custom FPGA LFSR signature (0x5A -> 0xA5), latches 16-bit
#      hardware LFSR seed snapshots (0xC1 / 0xC2), and pulls live 7-bit
#      samples with strict rejection sampling (< 81, unique, first-click safe)
#      to place 10 mines on a 9x9 grid.
#   4. Runs full Minesweeper logic (iterative flood-fill, flagging, chording,
#      win/loss detection, hardware LED status on both RP2040 & ForgeFPGA).
#   5. Streams flicker-free ANSI VT100 frames over USB CDC (115200) to Windows
#      PowerShell with a live FPGA LFSR Seed & Sample verification footer.
# ============================================================================

import sys

try:
    import machine
    import utime as time_mod
    import uselect
    ON_HARDWARE = True
except ImportError:
    # Host Python compatibility for local unit / frame testing
    import time as time_mod
    ON_HARDWARE = False


# --- Constants & Grid Configuration ---
GRID_W = 9
GRID_H = 9
NUM_CELLS = GRID_W * GRID_H  # 81
NUM_MINES = 10

BITSTREAM_FILE = "minesweeper_lfsr.bin"

# FPGA SPI Command Opcodes (matches fpga/ffpga/src/top.v)
CMD_SAMPLE_RNG   = 0x00
CMD_PING_SIG     = 0x5A
EXPECTED_SIG     = 0xA5
CMD_LATCH_SEED   = 0xC1
CMD_READ_SEED_LO = 0xC2
CMD_LED_ON       = 0xAB
CMD_LED_OFF      = 0xFF
CMD_LED_BLINK    = 0xEE


def ticks_ms():
    if ON_HARDWARE:
        return time_mod.ticks_ms()
    return int(time_mod.time() * 1000)


def ticks_diff(now, start):
    if ON_HARDWARE:
        return time_mod.ticks_diff(now, start)
    return now - start


def sleep_ms(ms):
    if ON_HARDWARE:
        time_mod.sleep_ms(ms)
    else:
        time_mod.sleep(ms / 1000.0)


# ============================================================================
# ForgeFPGA Hardware Interface (SPI0 + Bitstream Loader)
# ============================================================================
class ForgeFPGARng:
    def __init__(self):
        self.bitstream_loaded = False
        self.sig_verified = False
        self.status_msg = "UNINITIALIZED"
        self.last_seed_16 = 0x0000
        self.last_samples = []      # First N raw bytes drawn for footer proof
        self.last_live_ping = []    # Latest [P] live sample check
        self.total_bytes_drawn = 0
        self.rejected_over_80 = 0
        self.rejected_dup_safe = 0

        if ON_HARDWARE:
            self.mcu_led = machine.Pin(4, machine.Pin.OUT, value=0)
            self.fpga_rst = machine.Pin(14, machine.Pin.OUT, value=1)
            self.fpga_cs = machine.Pin(1, machine.Pin.OUT, value=1)
            self.spi = None
            self._init_hardware()
        else:
            # Deterministic Galois LFSR software twin ONLY for host PC unit tests
            self._sim_lfsr = 0xACE1
            self.sig_verified = True
            self.bitstream_loaded = True
            self.status_msg = "HOST-SIM"

    def _init_hardware(self):
        # 1. Program ForgeFPGA bitstream via Vicharak's built-in shrike module
        shrike_mod = None
        try:
            import shrike as shrike_mod
        except ImportError:
            try:
                import shrike_fpga as shrike_mod
            except ImportError:
                shrike_mod = None

        if shrike_mod is not None:
            try:
                # Verify bitstream file exists on RP2040 flash first
                import os
                os.stat(BITSTREAM_FILE)
                shrike_mod.flash(BITSTREAM_FILE)
                self.bitstream_loaded = True
            except OSError:
                self.bitstream_loaded = False
                self.status_msg = "MISSING minesweeper_lfsr.bin"
            except Exception as exc:
                self.bitstream_loaded = False
                self.status_msg = "FLASH ERR: {}".format(exc)
        else:
            self.status_msg = "NO SHRIKE MOD"

        # 2. Initialize SPI0 at 1 MHz Mode 0 (Pins: SCK=2, MOSI=3, MISO=0, CS=1)
        self.fpga_cs.value(1)
        self.spi = machine.SPI(
            0,
            baudrate=1_000_000,
            polarity=0,
            phase=0,
            bits=8,
            firstbit=machine.SPI.MSB,
            sck=machine.Pin(2),
            mosi=machine.Pin(3),
            miso=machine.Pin(0),
        )

        # 3. Pulse FPGA logic reset (GPIO 14 -> FPGA PIN 18 / GPIO5, active low)
        self.reset_fpga_logic()

    def reset_fpga_logic(self):
        if not ON_HARDWARE:
            self._sim_lfsr = 0xACE1
            return
        self.fpga_rst.value(0)
        sleep_ms(20)
        self.fpga_rst.value(1)
        sleep_ms(20)
        # Verify signature (0x5A -> 0xA5 on next transfer)
        self._spi_xfer(CMD_PING_SIG)
        sig = self._spi_xfer(CMD_SAMPLE_RNG)
        if sig == EXPECTED_SIG:
            self.sig_verified = True
            self.status_msg = "ONLINE (SLG47910V SIG=0xA5)"
            self.set_fpga_led("off")
        else:
            self.sig_verified = False
            if self.bitstream_loaded:
                self.status_msg = "SIG MISMATCH (GOT 0x{:02X})".format(sig)

    def _sim_step(self, steps=17):
        for _ in range(steps):
            lsb = self._sim_lfsr & 1
            self._sim_lfsr >>= 1
            if lsb:
                self._sim_lfsr ^= 0xB400
            if self._sim_lfsr == 0:
                self._sim_lfsr = 0xACE1

    def _spi_xfer(self, tx_byte):
        if not ON_HARDWARE:
            self._sim_step(37)
            if tx_byte == CMD_PING_SIG:
                return EXPECTED_SIG
            return (self._sim_lfsr & 0xFF) ^ ((self._sim_lfsr >> 8) & 0xFF)

        tx = bytes([tx_byte & 0xFF])
        rx = bytearray(1)
        self.fpga_cs.value(0)
        self.spi.write_readinto(tx, rx)
        self.fpga_cs.value(1)
        return rx[0]

    def set_mcu_led(self, on):
        if ON_HARDWARE:
            self.mcu_led.value(1 if on else 0)

    def set_fpga_led(self, mode):
        """mode: 'off' (0xFF), 'on' (0xAB), or 'blink' (0xEE)"""
        if not ON_HARDWARE or not self.sig_verified:
            return
        if mode == "on":
            self._spi_xfer(CMD_LED_ON)
        elif mode == "blink":
            self._spi_xfer(CMD_LED_BLINK)
        else:
            self._spi_xfer(CMD_LED_OFF)

    def read_seed_snapshot(self):
        """Atomically latches the 16-bit LFSR state on the FPGA and reads it."""
        if not ON_HARDWARE:
            self._sim_step(53)
            return self._sim_lfsr
        if not self.sig_verified:
            return 0x0000
        self._spi_xfer(CMD_LATCH_SEED)      # Latches 16-bit state, queues MSB
        msb = self._spi_xfer(CMD_READ_SEED_LO)  # Receives MSB, queues LSB
        lsb = self._spi_xfer(CMD_SAMPLE_RNG)    # Receives LSB, returns to RNG stream
        return ((msb & 0xFF) << 8) | (lsb & 0xFF)

    def draw_raw_byte(self):
        """Draws one live 8-bit LFSR sample from ForgeFPGA over SPI."""
        if ON_HARDWARE and self.sig_verified:
            return self._spi_xfer(CMD_SAMPLE_RNG)
        elif not ON_HARDWARE:
            return self._spi_xfer(CMD_SAMPLE_RNG)
        else:
            # Hardware fallback if user hasn't uploaded bitstream yet (explicitly flagged in UI!)
            import urandom
            return urandom.getrandbits(8)

    def live_ping_samples(self, count=4):
        """Fetches fresh LFSR state + sample bytes on demand ([P] key)."""
        self.set_mcu_led(True)
        if ON_HARDWARE:
            # Re-verify signature dynamically in case FPGA was just flashed
            self._spi_xfer(CMD_PING_SIG)
            sig = self._spi_xfer(CMD_SAMPLE_RNG)
            self.sig_verified = (sig == EXPECTED_SIG)
            if self.sig_verified:
                self.status_msg = "ONLINE (SLG47910V SIG=0xA5)"
        self.last_seed_16 = self.read_seed_snapshot()
        samples = []
        for _ in range(count):
            samples.append(self.draw_raw_byte())
        self.last_live_ping = samples
        self.set_mcu_led(False)
        return self.last_seed_16, samples

    def generate_mines(self, count, total_cells, safe_idx):
        """
        Places `count` mines in `0..total_cells-1` excluding `safe_idx`
        using strict rejection sampling on 7-bit FPGA LFSR samples:
          - Raw 8-bit sample masked to 7 bits (0..127)
          - Discard if candidate >= 81 (zero modulo bias!)
          - Discard if candidate == safe_idx or already contains a mine
        """
        self.set_mcu_led(True)
        self.last_seed_16 = self.read_seed_snapshot()
        self.last_samples = []
        self.total_bytes_drawn = 0
        self.rejected_over_80 = 0
        self.rejected_dup_safe = 0

        mines = set()
        # Safety cap if SPI bus ever reads stuck 0xFF/0x00 when bitstream missing
        max_attempts = 2000

        while len(mines) < count and self.total_bytes_drawn < max_attempts:
            raw = self.draw_raw_byte()
            self.total_bytes_drawn += 1
            if len(self.last_samples) < 10:
                self.last_samples.append(raw)

            candidate = raw & 0x7F  # 7-bit sample in [0..127]
            if candidate >= total_cells:
                self.rejected_over_80 += 1
                continue
            if candidate == safe_idx or candidate in mines:
                self.rejected_dup_safe += 1
                continue

            mines.add(candidate)

        # Emergency fallback ONLY if SPI line is physically stuck (e.g. all 0x00 / 0xFF)
        if len(mines) < count:
            self.sig_verified = False
            self.status_msg = "SPI STUCK -> SW FALLBACK"
            idx = 0
            while len(mines) < count:
                cand = (idx * 19 + 7) % total_cells
                if cand != safe_idx and cand not in mines:
                    mines.add(cand)
                idx += 1

        self.set_mcu_led(False)
        return mines


# ============================================================================
# Minesweeper 9x9 Game Engine
# ============================================================================
class MinesweeperGame:
    STATE_READY = "READY"      # Waiting for first reveal (LFSR running @ 50 MHz!)
    STATE_PLAYING = "PLAYING"
    STATE_WON = "WON"
    STATE_LOST = "LOST"

    def __init__(self, rng):
        self.rng = rng
        self.reset_game()

    def reset_game(self):
        self.mines = [False] * NUM_CELLS
        self.adj = [0] * NUM_CELLS
        self.revealed = [False] * NUM_CELLS
        self.flagged = [False] * NUM_CELLS
        self.cursor_r = GRID_H // 2
        self.cursor_c = GRID_W // 2
        self.state = self.STATE_READY
        self.flags_placed = 0
        self.cells_revealed = 0
        self.exploded_idx = -1
        self.start_ms = 0
        self.elapsed_sec = 0
        self.banner_note = "Move cursor & press SPACE -- 1st click latches 50MHz FPGA LFSR!"
        self.rng.set_fpga_led("off")

    def _idx(self, r, c):
        return r * GRID_W + c

    def _neighbors(self, idx):
        r = idx // GRID_W
        c = idx % GRID_W
        res = []
        for dr in (-1, 0, 1):
            nr = r + dr
            if nr < 0 or nr >= GRID_H:
                continue
            for dc in (-1, 0, 1):
                if dr == 0 and dc == 0:
                    continue
                nc = c + dc
                if 0 <= nc < GRID_W:
                    res.append(nr * GRID_W + nc)
        return res

    def _populate_board(self, safe_idx):
        mine_indices = self.rng.generate_mines(NUM_MINES, NUM_CELLS, safe_idx)
        for m in mine_indices:
            self.mines[m] = True

        for idx in range(NUM_CELLS):
            if self.mines[idx]:
                self.adj[idx] = -1
            else:
                cnt = 0
                for nb in self._neighbors(idx):
                    if self.mines[nb]:
                        cnt += 1
                self.adj[idx] = cnt

    def update_timer(self):
        if self.state == self.STATE_PLAYING:
            diff = ticks_diff(ticks_ms(), self.start_ms)
            sec = max(0, min(999, diff // 1000))
            if sec != self.elapsed_sec:
                self.elapsed_sec = sec
                return True
        return False

    def move_cursor(self, dr, dc):
        self.cursor_r = (self.cursor_r + dr) % GRID_H
        self.cursor_c = (self.cursor_c + dc) % GRID_W

    def toggle_flag(self):
        if self.state in (self.STATE_WON, self.STATE_LOST):
            return
        idx = self._idx(self.cursor_r, self.cursor_c)
        if self.revealed[idx]:
            return
        if self.flagged[idx]:
            self.flagged[idx] = False
            self.flags_placed -= 1
            self.banner_note = "Flag removed at ({}, {}).".format(
                self.cursor_r + 1, self.cursor_c + 1
            )
        else:
            if self.flags_placed >= NUM_MINES:
                self.banner_note = "All 10 flags placed! Unflag a cell first."
                return
            self.flagged[idx] = True
            self.flags_placed += 1
            self.banner_note = "Flagged ({}, {}). Mines left: {}.".format(
                self.cursor_r + 1, self.cursor_c + 1, NUM_MINES - self.flags_placed
            )

    def _flood_reveal(self, start_idx):
        """Iterative BFS/stack flood-fill to keep RP2040 stack usage tiny."""
        stack = [start_idx]
        while stack:
            curr = stack.pop()
            if self.revealed[curr] or self.flagged[curr]:
                continue
            self.revealed[curr] = True
            if self.mines[curr]:
                self.exploded_idx = curr
                self.state = self.STATE_LOST
                self.update_timer()
                self.rng.set_fpga_led("blink")
                self.banner_note = "BOOM! Mine detonated at ({}, {})! Press [N] for New Game.".format(
                    (curr // GRID_W) + 1, (curr % GRID_W) + 1
                )
                return

            self.cells_revealed += 1
            if self.adj[curr] == 0:
                for nb in self._neighbors(curr):
                    if not self.revealed[nb] and not self.flagged[nb]:
                        stack.append(nb)

    def _check_victory(self):
        if self.state == self.STATE_PLAYING and self.cells_revealed == (NUM_CELLS - NUM_MINES):
            self.state = self.STATE_WON
            self.update_timer()
            # Auto-flag all remaining mines
            for i in range(NUM_CELLS):
                if self.mines[i] and not self.flagged[i]:
                    self.flagged[i] = True
            self.flags_placed = NUM_MINES
            self.rng.set_fpga_led("on")
            self.banner_note = "CLEARED IN {}s! ForgeFPGA LED ON! Press [N] to play again.".format(
                self.elapsed_sec
            )

    def reveal_or_chord(self):
        if self.state in (self.STATE_WON, self.STATE_LOST):
            return

        idx = self._idx(self.cursor_r, self.cursor_c)
        if self.flagged[idx]:
            self.banner_note = "Cell is flagged! Press [F] to unflag before revealing."
            return

        # First reveal of the game: sample ForgeFPGA LFSR now!
        if self.state == self.STATE_READY:
            self._populate_board(safe_idx=idx)
            self.state = self.STATE_PLAYING
            self.start_ms = ticks_ms()
            self.elapsed_sec = 0
            self._flood_reveal(idx)
            self.banner_note = "Sampled {} SPI bytes from FPGA LFSR ({} rejected >=81).".format(
                self.rng.total_bytes_drawn, self.rng.rejected_over_80
            )
            self._check_victory()
            return

        # If already revealed with a number > 0, support chording!
        if self.revealed[idx]:
            needed = self.adj[idx]
            if needed > 0:
                nbs = self._neighbors(idx)
                adj_flags = sum(1 for nb in nbs if self.flagged[nb])
                if adj_flags == needed:
                    for nb in nbs:
                        if not self.revealed[nb] and not self.flagged[nb]:
                            self._flood_reveal(nb)
                            if self.state == self.STATE_LOST:
                                return
                    self.banner_note = "Chord reveal at ({}, {}).".format(
                        self.cursor_r + 1, self.cursor_c + 1
                    )
                    self._check_victory()
                else:
                    self.banner_note = "Chord needs {} adjacent flags (have {}).".format(
                        needed, adj_flags
                    )
            return

        # Standard single/flood reveal
        self._flood_reveal(idx)
        if self.state == self.STATE_PLAYING:
            self.banner_note = "Revealed ({}, {}). Safe cells: {}/{}.".format(
                self.cursor_r + 1, self.cursor_c + 1,
                self.cells_revealed, NUM_CELLS - NUM_MINES
            )
            self._check_victory()


# ============================================================================
# ANSI Escape Frame Renderer (Optimized for Windows PowerShell)
# ============================================================================
# Standard VT100 SGR sequences
ESC = "\x1b"
RST = "\x1b[0m"
BOLD = "\x1b[1m"
DIM = "\x1b[2m"

FG_GRAY    = "\x1b[90m"
FG_RED     = "\x1b[91m"
FG_GREEN   = "\x1b[92m"
FG_YELLOW  = "\x1b[93m"
FG_BLUE    = "\x1b[94m"
FG_MAGENTA = "\x1b[95m"
FG_CYAN    = "\x1b[96m"
FG_WHITE   = "\x1b[97m"

BG_CURSOR  = "\x1b[48;5;238m"
BG_BOOM    = "\x1b[41m\x1b[97m\x1b[1m"

NUM_COLORS = {
    1: "\x1b[94m\x1b[1m",  # Bright Blue
    2: "\x1b[92m\x1b[1m",  # Bright Green
    3: "\x1b[91m\x1b[1m",  # Bright Red
    4: "\x1b[95m\x1b[1m",  # Magenta
    5: "\x1b[33m\x1b[1m",  # Amber/Red-Brown
    6: "\x1b[96m\x1b[1m",  # Cyan
    7: "\x1b[97m\x1b[1m",  # White
    8: "\x1b[90m\x1b[1m",  # Gray
}


def format_cell(game, r, c):
    idx = r * GRID_W + c
    is_cur = (r == game.cursor_r and c == game.cursor_c)
    game_over = game.state in (MinesweeperGame.STATE_WON, MinesweeperGame.STATE_LOST)

    # Determine inner glyph + color
    if game.state == MinesweeperGame.STATE_LOST and idx == game.exploded_idx:
        return BG_BOOM + "[*]" + RST

    if game.flagged[idx]:
        if game.state == MinesweeperGame.STATE_LOST and not game.mines[idx]:
            glyph = FG_RED + BOLD + "X" + RST     # Wrong flag shown on loss
        else:
            glyph = FG_YELLOW + BOLD + "F" + RST  # Active Flag
    elif not game.revealed[idx]:
        if game.state == MinesweeperGame.STATE_LOST and game.mines[idx]:
            glyph = FG_RED + BOLD + "*" + RST     # Unflagged mine revealed on loss
        else:
            glyph = FG_GRAY + "#" + RST           # Unrevealed tile
    else:
        n = game.adj[idx]
        if n == 0:
            glyph = DIM + "." + RST
        else:
            glyph = NUM_COLORS.get(n, FG_WHITE) + str(n) + RST

    if is_cur and not game_over:
        return BG_CURSOR + FG_CYAN + BOLD + "[" + RST + BG_CURSOR + glyph + BG_CURSOR + FG_CYAN + BOLD + "]" + RST
    elif is_cur:
        return FG_CYAN + BOLD + "[" + RST + glyph + FG_CYAN + BOLD + "]" + RST
    else:
        return " " + glyph + " "


def render_ansi_frame(game, clear_all=False):
    rng = game.rng
    out = []
    if clear_all:
        out.append("\x1b[2J")
    # Cursor home + hide cursor for flicker-free redraw
    out.append("\x1b[H\x1b[?25l")

    # Header Banner
    out.append(FG_CYAN + BOLD + "+==============================================================+" + RST + "\x1b[K\r\n")
    out.append(FG_CYAN + BOLD + "|" + RST + "  " + FG_YELLOW + BOLD + "SHRIKE-LITE MINESWEEPER" + RST +
               "  " + FG_GRAY + "(RP2040 + ForgeFPGA SLG47910V)" + RST + "     " + FG_CYAN + BOLD + "|" + RST + "\x1b[K\r\n")
    out.append(FG_CYAN + BOLD + "+==============================================================+" + RST + "\x1b[K\r\n")

    # Status Bar (State, Mines Remaining, Timer, Cursor)
    mines_left = NUM_MINES - game.flags_placed
    if game.state == MinesweeperGame.STATE_WON:
        st_str = FG_GREEN + BOLD + "VICTORY!" + RST
    elif game.state == MinesweeperGame.STATE_LOST:
        st_str = FG_RED + BOLD + "GAME OVER" + RST
    elif game.state == MinesweeperGame.STATE_PLAYING:
        st_str = FG_CYAN + BOLD + "PLAYING " + RST
    else:
        st_str = FG_YELLOW + BOLD + "READY   " + RST

    out.append(
        "  State: {}   Mines: {}{:02d}{}   Time: {}{:03d}s{}   Cursor: ({},{})\x1b[K\r\n".format(
            st_str,
            FG_RED + BOLD, mines_left, RST,
            FG_YELLOW + BOLD, game.elapsed_sec, RST,
            game.cursor_r + 1, game.cursor_c + 1
        )
    )
    out.append("\x1b[K\r\n")

    # Column Headers
    out.append("         " + FG_GRAY + " 1   2   3   4   5   6   7   8   9 " + RST + "\x1b[K\r\n")
    out.append("       " + FG_CYAN + "+-------------------------------------+" + RST + "\x1b[K\r\n")

    # 9x9 Board Rows
    for r in range(GRID_H):
        row_cells = " ".join(format_cell(game, r, c) for c in range(GRID_W))
        out.append(
            "     " + FG_GRAY + str(r + 1) + RST + " " + FG_CYAN + "| " + RST +
            row_cells +
            FG_CYAN + " |" + RST + "\x1b[K\r\n"
        )

    out.append("       " + FG_CYAN + "+-------------------------------------+" + RST + "\x1b[K\r\n")
    out.append("\x1b[K\r\n")

    # Controls + Live Note
    out.append(
        "  " + FG_WHITE + BOLD + "Keys:" + RST +
        " [Arrows/WASD] Move  [Space] Reveal/Chord  [F] Flag  [N] New  [P] Ping RNG  [Q] Quit\x1b[K\r\n"
    )
    out.append("  " + FG_YELLOW + "> " + game.banner_note[:72] + RST + "\x1b[K\r\n")
    out.append("\x1b[K\r\n")

    # Hardware Entropy Verification Footer (Proof that ForgeFPGA LFSR generated the mines!)
    fpga_badge = (FG_GREEN + BOLD + rng.status_msg + RST) if rng.sig_verified else (FG_RED + BOLD + rng.status_msg + RST)
    if rng.last_samples:
        samp_hex = " ".join("0x{:02X}".format(b) for b in rng.last_samples[:8])
        if rng.total_bytes_drawn > 8:
            samp_hex += " ..."
        seed_str = "0x{:04X}".format(rng.last_seed_16)
        stats_str = "{} SPI bytes drawn, {} rejected (>=81), {} dup/safe".format(
            rng.total_bytes_drawn, rng.rejected_over_80, rng.rejected_dup_safe
        )
    elif rng.last_live_ping:
        samp_hex = " ".join("0x{:02X}".format(b) for b in rng.last_live_ping) + " (live ping)"
        seed_str = "0x{:04X}".format(rng.last_seed_16)
        stats_str = "50 MHz 16-bit Galois LFSR running; awaiting 1st move"
    else:
        samp_hex = "(press SPACE on board or [P] to sample FPGA LFSR)"
        seed_str = "0x---- (free-running @ 50 MHz)"
        stats_str = "Rejection threshold: 7-bit sample < 81 (0 modulo bias)"

    out.append(FG_GRAY + "  ------------------------------------------------------------------------------" + RST + "\x1b[K\r\n")
    out.append("  " + FG_MAGENTA + BOLD + "ForgeFPGA RNG :" + RST + " " + fpga_badge + "  |  16-bit LFSR Seed: " + FG_CYAN + BOLD + seed_str + RST + "\x1b[K\r\n")
    out.append("  " + FG_MAGENTA + BOLD + "LFSR Samples  :" + RST + " " + FG_GREEN + samp_hex + RST + "\x1b[K\r\n")
    out.append("  " + FG_MAGENTA + BOLD + "Rejection Stat:" + RST + " " + FG_GRAY + stats_str + RST + "\x1b[K\r\n")
    out.append("\x1b[J")  # Clear any leftover lines below footer

    return "".join(out)


# ============================================================================
# Main Event Loop (USB CDC Serial Stream)
# ============================================================================
def process_key(game, ch):
    """Processes a single command character from PowerShell; returns (dirty, clear_all)."""
    if ch in ("w", "W", "k", "K", "U"):
        game.move_cursor(-1, 0)
        return True, False
    elif ch in ("s", "S", "j", "J", "D"):
        # Note: 's'/'S' moves down; 'D' is sent by PowerShell for Down-Arrow
        game.move_cursor(1, 0)
        return True, False
    elif ch in ("a", "A", "h", "H", "L"):
        game.move_cursor(0, -1)
        return True, False
    elif ch in ("d", "l", "M"):
        # 'd' moves right; 'M' is sent by PowerShell for Right-Arrow
        game.move_cursor(0, 1)
        return True, False
    elif ch in (" ", "\r", "\n", "e", "E", "c", "C"):
        game.reveal_or_chord()
        return True, False
    elif ch in ("f", "F"):
        game.toggle_flag()
        return True, False
    elif ch in ("n", "N"):
        game.reset_game()
        return True, True
    elif ch in ("p", "P"):
        seed, samples = game.rng.live_ping_samples(4)
        s_str = " ".join("0x{:02X}".format(b) for b in samples)
        game.banner_note = "Live FPGA LFSR Ping -> Seed 0x{:04X}, Bytes: {}".format(seed, s_str)
        return True, False
    elif ch in ("r", "R", "\x0c"):
        return True, True
    return False, False


def main():
    rng = ForgeFPGARng()
    game = MinesweeperGame(rng)

    poller = uselect.poll()
    poller.register(sys.stdin, uselect.POLLIN)

    # Initial frame broadcast when USB serial opens
    sys.stdout.write(render_ansi_frame(game, clear_all=True))

    esc_state = 0  # Minimal ANSI arrow-key state machine if raw terminal connects directly

    while True:
        dirty = False
        clear_all = False

        while poller.poll(0):
            ch = sys.stdin.read(1)
            if not ch:
                break

            # Support direct ANSI escape sequences (\x1b[A/B/C/D) as well as single-byte keys
            if esc_state == 0:
                if ch == "\x1b":
                    esc_state = 1
                else:
                    d, c = process_key(game, ch)
                    dirty = dirty or d
                    clear_all = clear_all or c
            elif esc_state == 1:
                if ch == "[":
                    esc_state = 2
                else:
                    esc_state = 0
            elif esc_state == 2:
                esc_state = 0
                if ch == "A":
                    game.move_cursor(-1, 0)
                    dirty = True
                elif ch == "B":
                    game.move_cursor(1, 0)
                    dirty = True
                elif ch == "C":
                    game.move_cursor(0, 1)
                    dirty = True
                elif ch == "D":
                    game.move_cursor(0, -1)
                    dirty = True

        if game.update_timer():
            dirty = True

        if dirty:
            sys.stdout.write(render_ansi_frame(game, clear_all=clear_all))

        sleep_ms(25)


if __name__ == "__main__":
    if ON_HARDWARE:
        main()
