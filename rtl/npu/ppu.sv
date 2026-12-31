`timescale 1ns / 1ps

// Post-processing unit: bias, requantization and ReLU for one 4 x 4 tile (spec 2026-12-23, section 8).
// One lane with one 32-bit multiplier: it takes the 16 accumulators one per cycle and packs the 16
// int8 results into one DTCM quad. mac_engine reads the parameters and writes the quad; this block
// touches no memory.
//
// For accumulator idx = 4*i + j (row i = neuron, column j = image), all mod 2^32 until the shift:
//   stage 1   sum   = acc[idx] + bias[i]
//   stage 2   prod  = low 32 bits of sum * m
//   stage 3   y     = clamp((prod + 2^(s-1)) >>> s, 0, 127), stored in quad byte 4*j + i
// The low 32 bits of a product are the same for signed and unsigned operands, so stage 2 needs no
// sign. Byte 4*j + i is the IBUF format (spec 6.2: word j = image j, lane i = input i), so the next
// layer loads the quad with LOAD_INPUT as it is.
//
// Handshake: start is 1 for one cycle while no operation is running. acc, bias, m and s must hold
// from that cycle until done. Timing, with start in cycle 0:
//   cycle        0     1     2     3    ...   15    16    17    18
//   stage 1 in  idx0  idx1  idx2  idx3  ...  idx15
//   stage 3           .     idx0  idx1  ...  idx13 idx14 idx15
//   done                                                         1   (one cycle, quad valid)
// quad then holds until the next operation reaches stage 3. s must be 1..31; mac_engine checks it.
//
// Clock and reset: clk is mac_engine's clk_mac. Reset is asynchronous, active low (D18). sum_q and
// prod_q are not reset: they are used only under their reset valid bits.
module ppu
  import npu_pkg::*;
(
    input  logic                               clk,
    input  logic                               rst_n,

    input  logic                               start,
    input  logic [PE_ROWS*PE_COLS-1:0][31:0]   acc,     // acc[4*i + j], as from pe_array
    input  logic [PE_ROWS-1:0][31:0]           bias,    // one per row i
    input  logic [31:0]                        m,
    input  logic [4:0]                         s,       // 1..31

    output logic                               done,
    output logic [PORT_B_W-1:0]                quad
);
    localparam int unsigned IDX_W = RD_IDX_W;                            // 4: idx = {i, j}
    localparam logic [IDX_W-1:0] LAST_IDX = IDX_W'(PE_ROWS * PE_COLS - 1);

    // ---- sequencing: idx 0 goes in with start, idx 1..15 in the 15 cycles after it --------------
    logic             run_q;                              // issuing idx 1..15
    logic [IDX_W-1:0] idx_q;                              // 0 while idle
    logic             issue;                              // stage 1 takes acc[idx_q] this cycle
    logic             v1_q, v2_q;                         // stage 1 / stage 2 registers are valid
    logic [IDX_W-1:0] idx1_q, idx2_q;

    assign issue = start || run_q;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            run_q  <= 1'b0;
            idx_q  <= '0;
            v1_q   <= 1'b0;
            v2_q   <= 1'b0;
            idx1_q <= '0;
            idx2_q <= '0;
            done   <= 1'b0;
        end else begin
            if (issue) begin
                run_q <= (idx_q != LAST_IDX);
                idx_q <= idx_q + 1'b1;                    // wraps to 0 after the last one
            end
            v1_q   <= issue;
            idx1_q <= idx_q;
            v2_q   <= v1_q;
            idx2_q <= idx1_q;
            done   <= v2_q && (idx2_q == LAST_IDX);
        end
    end

    // ---- stages 1 and 2 ------------------------------------------------------------------------
    logic [31:0] sum_q, prod_q;

    always_ff @(posedge clk) begin
        if (issue) sum_q  <= acc[idx_q] + bias[idx_q[IDX_W-1:2]];        // idx[3:2] = row i
        if (v1_q)  prod_q <= sum_q * m;
    end

    // ---- stage 3: round, shift, clamp, pack ----------------------------------------------------
    logic signed [31:0] rounded, shifted;
    logic [7:0]         y;

    assign rounded = prod_q + ((32'd1 << s) >> 1);        // 2^(s-1); s = 0 would add 0
    assign shifted = rounded >>> s;

    always_comb begin
        if (shifted < 0)        y = 8'd0;                 // ReLU
        else if (shifted > 127) y = 8'd127;
        else                    y = shifted[7:0];
    end

    // idx2_q = {i, j}; the byte 4*j + i is {j, i}
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n)    quad <= '0;
        else if (v2_q) quad[{idx2_q[1:0], idx2_q[3:2], 3'b000} +: 8] <= y;
    end
endmodule
