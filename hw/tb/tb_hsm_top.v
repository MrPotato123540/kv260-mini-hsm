// Testbench for hsm_top.
// Random (pt, ct) pairs are written to vectors.txt and checked by tools/check_vectors.py.
`timescale 1ns / 1ps

module tb_hsm_top;
    localparam N_RANDOM = 2000;

    reg clk = 0, rst_n = 0;
    always #5 clk = ~clk;   // 100 MHz

    reg  [7:0]  awaddr; reg awvalid; wire awready;
    reg  [31:0] wdata;  reg [3:0] wstrb; reg wvalid; wire wready;
    wire [1:0]  bresp;  wire bvalid; reg bready;
    reg  [7:0]  araddr; reg arvalid; wire arready;
    wire [31:0] rdata;  wire [1:0] rresp; wire rvalid; reg rready;
    wire        trig;

    hsm_top #(.LAB_BUILD(1)) dut (
        .s_axi_aclk(clk), .s_axi_aresetn(rst_n),
        .s_axi_awaddr(awaddr), .s_axi_awvalid(awvalid), .s_axi_awready(awready),
        .s_axi_wdata(wdata), .s_axi_wstrb(wstrb), .s_axi_wvalid(wvalid), .s_axi_wready(wready),
        .s_axi_bresp(bresp), .s_axi_bvalid(bvalid), .s_axi_bready(bready),
        .s_axi_araddr(araddr), .s_axi_arvalid(arvalid), .s_axi_arready(arready),
        .s_axi_rdata(rdata), .s_axi_rresp(rresp), .s_axi_rvalid(rvalid), .s_axi_rready(rready),
        .lab_trigger(trig)
    );

    integer errors = 0;

    // ---------------- AXI4-Lite master ----------------
    task axi_write(input [7:0] a, input [31:0] d);
        begin
            @(posedge clk);
            awaddr <= a; awvalid <= 1; wdata <= d; wstrb <= 4'hF; wvalid <= 1; bready <= 1;
            fork
                begin : waw  @(posedge clk); while (!awready) @(posedge clk); awvalid <= 0; end
                begin : ww   @(posedge clk); while (!wready)  @(posedge clk); wvalid  <= 0; end
            join
            while (!bvalid) @(posedge clk);
            @(posedge clk); bready <= 0;
        end
    endtask

    task axi_read(input [7:0] a, output [31:0] d);
        begin
            @(posedge clk);
            araddr <= a; arvalid <= 1; rready <= 1;
            @(posedge clk); while (!arready) @(posedge clk);
            arvalid <= 0;
            while (!rvalid) @(posedge clk);
            d = rdata;
            @(posedge clk); rready <= 0;
        end
    endtask

    // ---------------- HSM helpers ----------------
    task write_din(input [127:0] v);
        begin
            axi_write(8'h20, v[127:96]); axi_write(8'h24, v[95:64]);
            axi_write(8'h28, v[63:32]);  axi_write(8'h2C, v[31:0]);
        end
    endtask

    task read_dout(output [127:0] v);
        reg [31:0] t;
        begin
            axi_read(8'h30, t); v[127:96] = t; axi_read(8'h34, t); v[95:64] = t;
            axi_read(8'h38, t); v[63:32]  = t; axi_read(8'h3C, t); v[31:0]  = t;
        end
    endtask

    task wait_done(output [31:0] st);
        integer guard;
        begin
            guard = 0;
            axi_read(8'h08, st);
            while (!st[1] && guard < 1000) begin axi_read(8'h08, st); guard = guard + 1; end
            if (guard >= 1000) begin $display("  FAIL DONE timeout"); errors = errors + 1; end
        end
    endtask

    task run_cmd(input [7:0] cmd, input [127:0] in, output [127:0] out, output [31:0] st, output [31:0] ec);
        begin
            write_din(in);
            axi_write(8'h04, {24'h0, cmd});
            wait_done(st);
            axi_read(8'h0C, ec);
            read_dout(out);
        end
    endtask

    task check(input cond, input [8*64-1:0] msg);
        begin
            if (cond) $display("  OK   %0s", msg);
            else begin $display("  FAIL %0s", msg); errors = errors + 1; end
        end
    endtask

    // ---------------- Tests ----------------
    localparam [127:0] PT = 128'h00112233445566778899aabbccddeeff;   // FIPS-197 C.1
    localparam [127:0] CT = 128'h69c4e0d86a7b0430d8cdb78070b4c55a;

    reg [127:0] out, pt, ct, back;
    reg [31:0]  st, ec, r32;
    integer i, f, trig_cycles;

    always @(posedge clk) if (trig) trig_cycles = trig_cycles + 1;

    initial begin
        awvalid = 0; wvalid = 0; bready = 0; arvalid = 0; rready = 0;
        awaddr = 0; wdata = 0; wstrb = 0; araddr = 0;
        repeat (5) @(posedge clk); rst_n = 1; repeat (2) @(posedge clk);

        $display("T1 ID register");
        axi_read(8'h00, r32); check(r32 == 32'h48534D01, "ID == 0x48534D01");

        $display("T2 GET_INFO");
        run_cmd(8'h01, 128'h0, out, st, ec);
        check(out[127:96] == 32'h48534D01 && out[63:32] == 32'h1 && !st[2], "GET_INFO: ID and slot mask (slot 0 only)");
        check(out[95:64] == 32'h80000003, "GET_INFO: features = ENC|DEC|LAB");

        $display("T3 FIPS-197 C.1 encrypt");
        trig_cycles = 0;
        axi_write(8'h10, 0);
        run_cmd(8'h02, PT, out, st, ec);
        check(out == CT && !st[2], "AES-128(000102..0f, 001122..ff) == 69c4e0d8...c55a");
        axi_read(8'h80, r32); $display("       LAB_CYCLES (encrypt) = %0d, trigger high = %0d cycles", r32, trig_cycles);

        $display("T4 FIPS-197 C.1 decrypt");
        run_cmd(8'h03, CT, out, st, ec);
        check(out == PT && !st[2], "AES-128^-1(CT) == PT");
        axi_read(8'h80, r32); $display("       LAB_CYCLES (decrypt) = %0d", r32);

        $display("T5 %0d random round trips", N_RANDOM);
        f = $fopen("vectors.txt", "w");
        begin : rnd
            integer bad; bad = 0;
            for (i = 0; i < N_RANDOM; i = i + 1) begin
                pt = {$random, $random, $random, $random};
                run_cmd(8'h02, pt, ct, st, ec);
                $fdisplay(f, "%032h %032h", pt, ct);
                run_cmd(8'h03, ct, back, st, ec);
                if (back !== pt || ct === pt) bad = bad + 1;
            end
            check(bad == 0, "DECRYPT(ENCRYPT(x)) == x for all blocks");
        end
        $fclose(f);

        $display("T6 error codes");
        axi_write(8'h10, 3);
        run_cmd(8'h02, PT, out, st, ec); check(st[2] && ec == 8'h03, "empty slot -> ERR_SLOT_EMPTY");
        axi_write(8'h10, 0);
        run_cmd(8'h77, PT, out, st, ec); check(st[2] && ec == 8'h01, "unknown opcode -> ERR_UNKNOWN");
        run_cmd(8'h20, PT, out, st, ec); check(st[2] && ec == 8'h05, "SIGN (not yet) -> ERR_NOT_IMPL");

        $display("T7 command while busy");
        write_din(PT);
        axi_write(8'h04, 8'h02);
        axi_write(8'h04, 8'h02);
        axi_read(8'h0C, ec); check(ec == 8'h02, "second command -> ERR_BUSY");
        wait_done(st); read_dout(out);
        check(out == CT, "first operation still completed correctly");

        $display("T8 ZEROIZE");
        axi_write(8'h04, 8'hFF);
        axi_read(8'h08, st); check(st[7:4] == 4'd4, "state = ZEROIZED");
        read_dout(out); check(out == 128'h0, "DOUT cleared");
        run_cmd(8'h02, PT, out, st, ec); check(st[2] && ec == 8'h04 && out == 0, "ENCRYPT -> ERR_ZEROIZED, no output");
        run_cmd(8'h01, PT, out, st, ec); check(st[2] && ec == 8'h04, "GET_INFO also rejected");
        axi_write(8'h40, 32'h1);
        axi_read(8'h08, st); check(st[7:4] == 4'd4, "soft reset does not leave ZEROIZED");

        // T10 runs before T9 because the device must be READY again first
        $display("T10 hardware reset");
        rst_n = 0; repeat (3) @(posedge clk); rst_n = 1; repeat (2) @(posedge clk);
        run_cmd(8'h02, PT, out, st, ec); check(out == CT && !st[2], "ENCRYPT works again after reset");

        $display("T9 zeroize during an operation");
        write_din(PT);
        axi_write(8'h04, 8'h02);
        axi_write(8'h40, 32'h2);
        repeat (30) @(posedge clk);
        read_dout(out); axi_read(8'h08, st);
        check(out == 128'h0 && st[7:4] == 4'd4, "partial result not released, state ZEROIZED");
        check(dut.u_aes.rk == 128'h0 && dut.u_aes.state == 128'h0, "AES core internal registers cleared");

        $display("");
        if (errors == 0) $display("RESULT: ALL TESTS PASSED");
        else             $display("RESULT: %0d FAILURES", errors);
        $finish;
    end

    initial begin #50_000_000; $display("TIMEOUT"); $finish; end
endmodule
