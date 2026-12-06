// Reads the 96-bit device DNA once after reset.
// Vivado defines SYNTHESIS, so hardware uses the DNA_PORTE2 primitive; simulation
// uses a small model of the same shift register with the value SIM_DNA.
`timescale 1ns / 1ps

module device_dna #(
    parameter [95:0] SIM_DNA = 96'h0123_4567_89AB_CDEF_1357_9BDF
)(
    input  wire        clk,
    input  wire        rst_n,
    output reg  [95:0] dna,
    output reg         valid
);
    // cnt 0 (also during reset): load; 1..96: shift one bit each
    reg  [6:0] cnt;
    wire       rd = (cnt == 7'd0);
    wire       sh = (cnt >= 7'd1) && (cnt <= 7'd96);
    wire       dout;

`ifdef SYNTHESIS
    DNA_PORTE2 #(.SIM_DNA_VALUE(SIM_DNA)) u_dna (
        .CLK(clk), .DIN(1'b0), .READ(rd), .SHIFT(sh), .DOUT(dout)
    );
`else
    reg [95:0] sr;
    always @(posedge clk)
        if (rd)      sr <= SIM_DNA;
        else if (sh) sr <= {1'b0, sr[95:1]};
    assign dout = sr[0];
`endif

    always @(posedge clk) begin
        if (!rst_n) begin
            cnt <= 7'd0; dna <= 96'h0; valid <= 1'b0;
        end else if (!valid) begin
            cnt <= cnt + 7'd1;
            if (sh) dna <= {dout, dna[95:1]};   // bit 0 comes out first
            if (cnt == 7'd96) valid <= 1'b1;
        end
    end
endmodule
