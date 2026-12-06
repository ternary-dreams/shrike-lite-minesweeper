// ============================================================================
// Module: lfsr16_rng
// Target: Renesas ForgeFPGA SLG47910V (50 MHz internal oscillator)
// Description:
//   Free-running 16-bit maximal-length Galois LFSR:
//     Polynomial: x^16 + x^14 + x^13 + x^11 + 1 (feedback mask 16'hB400)
//     Period:     2^16 - 1 = 65,535 states (~1.31 ms per full cycle @ 50 MHz)
//   Advances every 20 ns clock cycle continuously so human USB/keypress timing
//   injects genuine asynchronous phase entropy when the RP2040 samples over SPI.
// ============================================================================

module lfsr16_rng (
    input  wire        i_clk,
    input  wire        i_rst_n,
    output reg  [15:0] o_lfsr_state,
    output wire [7:0]  o_rand_byte
);

    wire feedback = o_lfsr_state[0];

    always @(posedge i_clk or negedge i_rst_n) begin
        if (!i_rst_n) begin
            o_lfsr_state <= 16'hACE1;
        end else if (o_lfsr_state == 16'h0000) begin
            // Lockup guard against all-zero state
            o_lfsr_state <= 16'hACE1;
        end else begin
            // Galois LFSR right-shift with taps at bits 16, 14, 13, 11 (1-indexed)
            o_lfsr_state <= {
                feedback,
                o_lfsr_state[15],
                o_lfsr_state[14] ^ feedback,
                o_lfsr_state[13] ^ feedback,
                o_lfsr_state[12],
                o_lfsr_state[11] ^ feedback,
                o_lfsr_state[10:1]
            };
        end
    end

    // Fold upper and lower bytes via XOR for balanced 8-bit sample output
    assign o_rand_byte = o_lfsr_state[7:0] ^ o_lfsr_state[15:8];

endmodule
