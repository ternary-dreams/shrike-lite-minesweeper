// ============================================================================
// Module: spi_target
// Target: Renesas ForgeFPGA SLG47910V
// Description:
//   Synchronized SPI Mode 0 (CPOL=0, CPHA=0, 8-bit, MSB-first) target interface
//   sampled by the 50 MHz FPGA fabric clock. Compatible with RP2040 SPI0 at 1 MHz.
// ============================================================================

module spi_target #(
    parameter CPOL  = 1'b0,
    parameter CPHA  = 1'b0,
    parameter WIDTH = 8,
    parameter LSB   = 1'b0
) (
    input                  i_clk,
    input                  i_rst_n,
    input                  i_enable,
    // Physical SPI Signals
    input                  i_ss_n,
    input                  i_sck,
    input                  i_mosi,
    output                 o_miso,
    output                 o_miso_oe,
    // RX Internal Interface (RP2040 -> FPGA)
    output reg [WIDTH-1:0] o_rx_data,
    output reg             o_rx_data_valid,
    // TX Internal Interface (FPGA -> RP2040)
    input      [WIDTH-1:0] i_tx_data,
    output                 o_tx_data_hold
);

    reg               [2:0] r_ss_n_sync, r_sck_sync;
    reg [$clog2(WIDTH-1):0] r_transmision_count;
    reg         [WIDTH-1:0] r_miso_data;
    wire                    w_sck_r_edge, w_sck_f_edge, w_sck_edge, w_sck_edge_op;

    // Synchronize SPI select and clock into 50 MHz clk domain
    always @(posedge i_clk or negedge i_rst_n) begin
        if (!i_rst_n) begin
            r_ss_n_sync <= 3'b111;
        end else if (i_enable) begin
            r_ss_n_sync <= {r_ss_n_sync[1:0], i_ss_n};
        end else begin
            r_ss_n_sync <= 3'b111;
        end
    end

    always @(posedge i_clk or negedge i_rst_n) begin
        if (!i_rst_n) begin
            r_sck_sync <= 3'b000;
        end else if (i_enable) begin
            r_sck_sync <= {r_sck_sync[1:0], i_sck};
        end else begin
            r_sck_sync <= 3'b000;
        end
    end

    assign w_sck_r_edge  = ~r_sck_sync[2] &  r_sck_sync[1];
    assign w_sck_f_edge  =  r_sck_sync[2] & ~r_sck_sync[1];
    assign w_sck_edge    = (CPHA ^ CPOL) ? w_sck_f_edge : w_sck_r_edge;
    assign w_sck_edge_op = (CPHA ^ CPOL) ? w_sck_r_edge : w_sck_f_edge;

    // Track bit index within 8-bit frame
    always @(posedge i_clk or negedge i_rst_n) begin
        if (!i_rst_n) begin
            r_transmision_count <= 'h0;
        end else if (!i_enable || r_ss_n_sync[1]) begin
            r_transmision_count <= 'h0;
        end else if (w_sck_edge) begin
            if (r_transmision_count == WIDTH - 1) begin
                r_transmision_count <= 'h0;
            end else begin
                r_transmision_count <= r_transmision_count + 1'b1;
            end
        end
    end

    // Shift in MOSI data
    always @(posedge i_clk or negedge i_rst_n) begin
        if (!i_rst_n) begin
            o_rx_data <= 'h0;
        end else if (w_sck_edge) begin
            if (LSB) begin
                o_rx_data <= {i_mosi, o_rx_data[WIDTH-1:1]};
            end else begin
                o_rx_data <= {o_rx_data[WIDTH-2:0], i_mosi};
            end
        end
    end

    // Pulse o_rx_data_valid when final bit of byte is sampled
    always @(posedge i_clk or negedge i_rst_n) begin
        if (!i_rst_n) begin
            o_rx_data_valid <= 1'b0;
        end else if (r_ss_n_sync[1] || (r_transmision_count == 0 && w_sck_edge)) begin
            o_rx_data_valid <= 1'b0;
        end else if (w_sck_edge && r_transmision_count == WIDTH - 1) begin
            o_rx_data_valid <= 1'b1;
        end
    end

    // Latch i_tx_data when SS_N asserts low (Mode 0) or at byte rollover
    assign o_tx_data_hold = (~CPHA & r_ss_n_sync[2] & ~r_ss_n_sync[1]) |
                            (r_transmision_count == 0 & w_sck_edge_op);

    // Shift out MISO data
    always @(posedge i_clk or negedge i_rst_n) begin
        if (!i_rst_n) begin
            r_miso_data <= 'h0;
        end else if (o_tx_data_hold) begin
            r_miso_data <= i_tx_data;
        end else if (w_sck_edge_op) begin
            if (LSB) begin
                r_miso_data <= r_miso_data >> 1;
            end else begin
                r_miso_data <= r_miso_data << 1;
            end
        end
    end

    assign o_miso    = (LSB) ? r_miso_data[0] : r_miso_data[WIDTH-1];
    assign o_miso_oe = ~r_ss_n_sync[2];

endmodule
