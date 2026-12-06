// ============================================================================
// Module: top (Shrike-Lite Minesweeper Hardware RNG + Status Controller)
// Target: Renesas ForgeFPGA SLG47910V on Vicharak Shrike-Lite
// Pin Map (matches Shrike-Lite PCB):
//   clk          <- OSC_CLK (50 MHz internal oscillator)
//   clk_en       -> OSC_EN  (Always 1'b1)
//   rst_n        <- GPIO5   (PIN 18, driven by RP2040 GPIO 14, Active Low)
//   spi_sck      <- GPIO12  (PIN 3,  driven by RP2040 GPIO 2)
//   spi_ss_n     <- GPIO13  (PIN 4,  driven by RP2040 GPIO 1)
//   spi_mosi     <- GPIO14  (PIN 5,  driven by RP2040 GPIO 3)
//   spi_miso     -> GPIO15  (PIN 6,  read by   RP2040 GPIO 0)
//   spi_miso_en  -> GPIO15_OE
//   led          -> GPIO16  (PIN 7,  Onboard ForgeFPGA Blue User LED)
//   led_en       -> GPIO16_OE
// ============================================================================

(* top *) module top (
    (* iopad_external_pin, clkbuf_inhibit *) input  clk,         // 50 MHz Internal OSC
    (* iopad_external_pin *)                 output clk_en,      // Oscillator Enable
    (* iopad_external_pin *)                 input  rst_n,       // Active-Low Reset (RP2040 GP14)

    // Physical SPI Target Bus
    (* iopad_external_pin *)                 input  spi_ss_n,    // Chip Select (Active Low, RP2040 GP1)
    (* iopad_external_pin *)                 input  spi_sck,     // SPI Clock (RP2040 GP2)
    (* iopad_external_pin *)                 input  spi_mosi,    // SPI MOSI  (RP2040 GP3)
    (* iopad_external_pin *)                 output spi_miso,    // SPI MISO  (RP2040 GP0)
    (* iopad_external_pin *)                 output spi_miso_en, // MISO Tri-State Output Enable

    // Onboard FPGA Status LED (GPIO16)
    (* iopad_external_pin *)                 output led,         // FPGA User LED
    (* iopad_external_pin *)                 output led_en       // LED Output Enable
);

    assign clk_en = 1'b1;
    assign led_en = 1'b1;

    // ------------------------------------------------------------------------
    // 1. Free-Running 50 MHz 16-bit Maximal-Length Galois LFSR
    // ------------------------------------------------------------------------
    wire [15:0] lfsr_state;
    wire [7:0]  rand_byte;

    lfsr16_rng u_lfsr16 (
        .i_clk        (clk),
        .i_rst_n      (rst_n),
        .o_lfsr_state (lfsr_state),
        .o_rand_byte  (rand_byte)
    );

    // ------------------------------------------------------------------------
    // 2. SPI Command & Telemetry State Machine
    // ------------------------------------------------------------------------
    // Commands from RP2040 over MOSI:
    //   0x00 : Stream live LFSR random byte on next MISO frame (default)
    //   0x5A : Ping signature -> queues 0xA5 on next MISO frame
    //   0xC1 : Latch 16-bit LFSR seed -> queues seed[15:8] on next MISO frame
    //   0xC2 : Read latched seed low  -> queues seed[7:0]  on next MISO frame
    //   0xAB : Set FPGA LED solid ON  (Win / Active indicator)
    //   0xFF : Set FPGA LED OFF       (Idle / Playing)
    //   0xEE : Set FPGA LED 4 Hz alarm blink (Mine exploded!)

    wire [7:0] rx_data_wire;
    wire       rx_valid_pulse;
    wire       tx_hold_pulse;

    reg  [15:0] seed_snapshot;
    reg  [7:0]  override_byte;
    reg         override_pending;

    // LED Mode: 2'b00 = OFF, 2'b01 = SOLID ON, 2'b10 = 4 Hz ALARM BLINK
    reg  [1:0]  led_mode;
    reg  [22:0] blink_div; // 2^23 / 50 MHz ~= 0.167 s half-period (~3 Hz blink)

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            blink_div <= 23'd0;
        end else begin
            blink_div <= blink_div + 23'd1;
        end
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            seed_snapshot    <= 16'hACE1;
            override_byte    <= 8'h00;
            override_pending <= 1'b0;
            led_mode         <= 2'b00;
        end else begin
            // Clear pending override right after spi_target latches it onto MISO
            if (tx_hold_pulse && override_pending) begin
                override_pending <= 1'b0;
            end

            // Decode completed MOSI command byte
            if (rx_valid_pulse) begin
                case (rx_data_wire)
                    8'h5A: begin
                        override_byte    <= 8'hA5;
                        override_pending <= 1'b1;
                    end
                    8'hC1: begin
                        seed_snapshot    <= lfsr_state;
                        override_byte    <= lfsr_state[15:8];
                        override_pending <= 1'b1;
                    end
                    8'hC2: begin
                        override_byte    <= seed_snapshot[7:0];
                        override_pending <= 1'b1;
                    end
                    8'hAB: begin
                        led_mode         <= 2'b01;
                    end
                    8'hFF: begin
                        led_mode         <= 2'b00;
                    end
                    8'hEE: begin
                        led_mode         <= 2'b10;
                    end
                    default: begin
                        // 0x00 or any other byte leaves override_pending = 0
                        // so live LFSR rand_byte streams directly onto MISO
                    end
                endcase
            end
        end
    end

    wire [7:0] tx_mux = override_pending ? override_byte : rand_byte;

    assign led = (led_mode == 2'b01) ? 1'b1 :
                 (led_mode == 2'b10) ? blink_div[22] :
                 1'b0;

    // ------------------------------------------------------------------------
    // 3. SPI Mode 0 Target Instance
    // ------------------------------------------------------------------------
    spi_target #(
        .CPOL  (1'b0),
        .CPHA  (1'b0),
        .WIDTH (8),
        .LSB   (1'b0)
    ) u_spi_target (
        .i_clk           (clk),
        .i_rst_n         (rst_n),
        .i_enable        (1'b1),
        .i_ss_n          (spi_ss_n),
        .i_sck           (spi_sck),
        .i_mosi          (spi_mosi),
        .o_miso          (spi_miso),
        .o_miso_oe       (spi_miso_en),
        .o_rx_data       (rx_data_wire),
        .o_rx_data_valid (rx_valid_pulse),
        .i_tx_data       (tx_mux),
        .o_tx_data_hold  (tx_hold_pulse)
    );

endmodule
