// Testbench for hsm_top.
// Random (pt, ct) pairs are written to vectors.txt and checked by tools/check_vectors.py.
// Tests T11 and later inject faults by writing internal registers directly (simulation only).
// Run with -Ptb_hsm_top.LAB=0 to test the production build.
// UNLOCK_CODE comes from tools/ip_protect.py (see Makefile), so the Python designer
// tool and the hardware check each other.
`timescale 1ns / 1ps

module tb_hsm_top;
    parameter  LAB      = 1;
    localparam N_RANDOM = 2000;
    localparam [95:0] DNA = 96'h0123_4567_89AB_CDEF_1357_9BDF;
`ifndef UNLOCK_CODE
    `define UNLOCK_CODE 128'h0
`endif
    localparam [127:0] GOOD_CODE = `UNLOCK_CODE;

    reg clk = 0, rst_n = 0;
    always #5 clk = ~clk;   // 100 MHz

    reg  [11:0] awaddr; reg awvalid; wire awready;
    reg  [31:0] wdata;  reg [3:0] wstrb; reg wvalid; wire wready;
    wire [1:0]  bresp;  wire bvalid; reg bready;
    reg  [11:0] araddr; reg arvalid; wire arready;
    wire [31:0] rdata;  wire [1:0] rresp; wire rvalid; reg rready;
    wire        trig;

    hsm_top #(.LAB_BUILD(LAB), .SIM_DNA(DNA)) dut (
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
    task axi_write_strb(input [11:0] a, input [31:0] d, input [3:0] s);
        begin
            @(posedge clk);
            awaddr <= a; awvalid <= 1; wdata <= d; wstrb <= s; wvalid <= 1; bready <= 1;
            fork
                begin : waw  @(posedge clk); while (!awready) @(posedge clk); awvalid <= 0; end
                begin : ww   @(posedge clk); while (!wready)  @(posedge clk); wvalid  <= 0; end
            join
            while (!bvalid) @(posedge clk);
            @(posedge clk); bready <= 0;
        end
    endtask

    task axi_write(input [11:0] a, input [31:0] d);
        axi_write_strb(a, d, 4'hF);
    endtask

    // Data channel first, address several cycles later (allowed by AXI)
    task axi_write_data_first(input [11:0] a, input [31:0] d);
        begin
            @(posedge clk); wdata <= d; wstrb <= 4'hF; wvalid <= 1; bready <= 1;
            @(posedge clk); while (!wready) @(posedge clk); wvalid <= 0;
            repeat (5) @(posedge clk);
            awaddr <= a; awvalid <= 1;
            @(posedge clk); while (!awready) @(posedge clk); awvalid <= 0;
            while (!bvalid) @(posedge clk);
            @(posedge clk); bready <= 0;
        end
    endtask

    task axi_read(input [11:0] a, output [31:0] d);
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
            axi_write(12'h020, v[127:96]); axi_write(12'h024, v[95:64]);
            axi_write(12'h028, v[63:32]);  axi_write(12'h02C, v[31:0]);
        end
    endtask

    task read_dout(output [127:0] v);
        reg [31:0] t;
        begin
            axi_read(12'h030, t); v[127:96] = t; axi_read(12'h034, t); v[95:64] = t;
            axi_read(12'h038, t); v[63:32]  = t; axi_read(12'h03C, t); v[31:0]  = t;
        end
    endtask

    task wait_done(output [31:0] st);
        integer guard;
        begin
            guard = 0;
            axi_read(12'h008, st);
            while (!st[1] && guard < 1000) begin axi_read(12'h008, st); guard = guard + 1; end
            if (guard >= 1000) begin $display("  FAIL DONE timeout"); errors = errors + 1; end
        end
    endtask

    task run_cmd(input [7:0] cmd, input [127:0] in, output [127:0] out, output [31:0] st, output [31:0] ec);
        begin
            write_din(in);
            axi_write(12'h004, {24'h0, cmd});
            wait_done(st);
            axi_read(12'h00C, ec);
            read_dout(out);
        end
    endtask

    // Reset leaves the device LOCKED; wait until the chip ID has been read
    task hw_reset_locked;
        begin
            rst_n = 0; repeat (3) @(posedge clk); rst_n = 1; repeat (100) @(posedge clk);
        end
    endtask

    // Send UNLOCK with a code, wait for the result
    task unlock(input [127:0] code, output [31:0] st, output [31:0] ec);
        begin
            write_din(code); axi_write(12'h004, 32'h10);
            wait_done(st); axi_read(12'h00C, ec);
        end
    endtask

    // Reset + unlock + soft reset: READY with clean flags, as after week 1 reset
    task hw_reset;
        reg [31:0] s, e;
        begin
            hw_reset_locked; unlock(GOOD_CODE, s, e); axi_write(12'h040, 32'h1);
        end
    endtask

    // Expect: ZEROIZED, ERR set, ERRCODE = ERR_FAULT, nothing in DOUT
    task expect_fault(input [8*96-1:0] msg);
        reg [31:0] s, e; reg [127:0] o;
        begin
            axi_read(12'h008, s); axi_read(12'h00C, e); read_dout(o);
            check(s[7:4] == 4'd4 && s[2] && e == 8'h06 && o == 128'h0, msg);
        end
    endtask

    task check(input cond, input [8*96-1:0] msg);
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
    reg [3:0] bad_states [0:3];

    always @(posedge clk) if (trig) trig_cycles = trig_cycles + 1;

    initial begin
        awvalid = 0; wvalid = 0; bready = 0; arvalid = 0; rready = 0;
        awaddr = 0; wdata = 0; wstrb = 0; araddr = 0;
        bad_states[0] = 4'd0; bad_states[1] = 4'd6; bad_states[2] = 4'd7; bad_states[3] = 4'd15;
        $display("Build: LAB_BUILD = %0d", LAB);
        hw_reset;

        $display("T1 ID register");
        axi_read(12'h000, r32); check(r32 == 32'h48534D01, "ID == 0x48534D01");

        $display("T2 GET_INFO");
        run_cmd(8'h01, 128'h0, out, st, ec);
        check(out[127:96] == 32'h48534D01 && out[63:32] == 32'h1 && !st[2], "GET_INFO: ID and slot mask (slot 0 only)");
        check(out[95:64] == (LAB ? 32'h80000007 : 32'h00000007), "GET_INFO: feature bits match the build");

        $display("T3 FIPS-197 C.1 encrypt");
        trig_cycles = 0;
        axi_write(12'h010, 0);
        run_cmd(8'h02, PT, out, st, ec);
        check(out == CT && !st[2], "AES-128(000102..0f, 001122..ff) == 69c4e0d8...c55a");
        axi_read(12'h080, r32);
        check(LAB ? (r32 == 11 && trig_cycles == 10) : (r32 == 0 && trig_cycles == 0),
              "LAB_CYCLES and trigger match the build (lab: 11 / 10, production: 0 / 0)");

        $display("T4 FIPS-197 C.1 decrypt");
        run_cmd(8'h03, CT, out, st, ec);
        check(out == PT && !st[2], "AES-128^-1(CT) == PT");
        axi_read(12'h080, r32); check(r32 == (LAB ? 22 : 0), "LAB_CYCLES (decrypt) matches the build");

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
        axi_write(12'h010, 3);
        run_cmd(8'h02, PT, out, st, ec); check(st[2] && ec == 8'h03, "empty slot -> ERR_SLOT_EMPTY");
        axi_write(12'h010, 0);
        run_cmd(8'h77, PT, out, st, ec); check(st[2] && ec == 8'h01, "unknown opcode -> ERR_UNKNOWN");
        run_cmd(8'h20, PT, out, st, ec); check(st[2] && ec == 8'h05, "SIGN (not yet) -> ERR_NOT_IMPL");

        $display("T7 command while busy");
        write_din(PT);
        axi_write(12'h004, 8'h02);
        axi_write(12'h004, 8'h02);
        axi_read(12'h008, st);
        check(st[0] && st[3] && !st[1] && !st[2], "second command: REJ set, running operation still BUSY without DONE/ERR");
        wait_done(st); axi_read(12'h00C, ec); read_dout(out);
        check(out == CT && !st[2] && ec == 8'h00, "first operation completed with a clean status");

        $display("T8 ZEROIZE");
        axi_write(12'h004, 8'hFF);
        axi_read(12'h008, st); check(st[7:4] == 4'd4 && !st[2], "state = ZEROIZED, no error");
        read_dout(out); check(out == 128'h0, "DOUT cleared");
        run_cmd(8'h02, PT, out, st, ec); check(st[2] && ec == 8'h04 && out == 0, "ENCRYPT -> ERR_ZEROIZED, no output");
        run_cmd(8'h01, PT, out, st, ec); check(st[2] && ec == 8'h04, "GET_INFO also rejected");
        axi_write(12'h040, 32'h1);
        axi_read(12'h008, st); check(st[7:4] == 4'd4, "soft reset does not leave ZEROIZED");

        // T10 runs before T9 because the device must be READY again first
        $display("T10 hardware reset");
        hw_reset;
        run_cmd(8'h02, PT, out, st, ec); check(out == CT && !st[2], "ENCRYPT works again after reset");

        $display("T9 zeroize during an operation");
        write_din(PT);
        axi_write(12'h004, 8'h02);
        axi_write(12'h040, 32'h2);
        repeat (30) @(posedge clk);
        read_dout(out); axi_read(12'h008, st);
        check(out == 128'h0 && st[7:4] == 4'd4, "partial result not released, state ZEROIZED");
        check(dut.u_aes.rk == 128'h0 && dut.u_aes.state == 128'h0, "AES core internal registers cleared");

        // ---------- Week 1 review: unspecified states and inputs ----------
        $display("T11 unspecified hsm_state values (0, 6, 7, 15) force a fault zeroize");
        for (i = 0; i < 4; i = i + 1) begin
            hw_reset;
            @(negedge clk); dut.hsm_state = bad_states[i];
            repeat (3) @(posedge clk);
            expect_fault("state forced to an unspecified value -> ZEROIZED + ERR_FAULT");
        end
        run_cmd(8'h02, PT, out, st, ec); check(st[2] && ec == 8'h04 && out == 0, "ENCRYPT afterwards -> ERR_ZEROIZED");
        axi_write(12'h040, 32'h1); axi_read(12'h008, st); check(st[7:4] == 4'd4, "soft reset cannot recover it");

        $display("T12 AES FSM forced to an illegal value while busy");
        hw_reset; write_din(PT); axi_write(12'h004, 8'h02);
        wait (dut.u_aes.fsm == 3'd1); @(negedge clk); dut.u_aes.fsm = 3'd5;
        repeat (5) @(posedge clk);
        expect_fault("illegal AES state -> fault zeroize");
        check(dut.u_aes.busy == 1'b0 && dut.u_aes.rk == 128'h0 && dut.u_aes.state == 128'h0, "AES core wiped and not left busy");

        $display("T13 AES round counter forced to an illegal value (12)");
        hw_reset; write_din(PT); axi_write(12'h004, 8'h02);
        wait (dut.u_aes.fsm == 3'd1 && dut.u_aes.round == 4'd3); @(negedge clk); dut.u_aes.round = 4'd12;
        repeat (5) @(posedge clk);
        expect_fault("illegal round value -> fault zeroize, no ciphertext released");

        $display("T14 BUSY with no completion (stuck core) trips the watchdog");
        hw_reset; @(negedge clk); dut.hsm_state = 4'd3;
        repeat (80) @(posedge clk);
        expect_fault("BUSY beyond the limit -> fault zeroize");

        $display("T15 opcode upper bits must be zero");
        hw_reset; write_din(PT);
        axi_write(12'h004, 32'h00000102); wait_done(st); axi_read(12'h00C, ec); read_dout(out);
        check(st[2] && ec == 8'h01 && out == 0, "0x00000102 -> ERR_UNKNOWN, not ENCRYPT");
        axi_write(12'h004, 32'h000001FF); wait_done(st); axi_read(12'h00C, ec);
        check(st[7:4] == 4'd2 && ec == 8'h01, "0x000001FF -> ERR_UNKNOWN, not ZEROIZE");

        $display("T16 no address aliasing inside the 4 KB window");
        hw_reset; axi_read(12'h100, r32); check(r32 == 32'h0, "read 0x100 returns 0, not the ID");
        write_din(PT); axi_write(12'h104, 8'h02); repeat (20) @(posedge clk);
        axi_read(12'h008, st); check(st[7:0] == 8'h20, "write to 0x104 is ignored (READY, no flags)");

        $display("T17 a flipped key_valid bit does not enable an empty slot");
        hw_reset; @(negedge clk); dut.key_valid = 8'b0000_0011;
        axi_write(12'h010, 1); run_cmd(8'h02, PT, out, st, ec);
        check(st[2] && ec == 8'h03 && out == 0, "slot 1 -> ERR_SLOT_EMPTY, no zero-key encryption");

        $display("T18 data hygiene");
        hw_reset; axi_write(12'h010, 0); run_cmd(8'h03, CT, out, st, ec);
        axi_read(12'h020, r32); check(r32 == 32'h0, "DIN reads as 0");
        check(dut.din == 128'h0, "DIN wiped after the operation");
        axi_write(12'h004, 8'h77); wait_done(st); read_dout(out);
        check(out == 128'h0, "next command clears the previous result from DOUT");
        run_cmd(8'h03, CT, out, st, ec); axi_write(12'h040, 32'h1); read_dout(out);
        check(out == 128'h0, "soft reset wipes DOUT");

        $display("T19 bus details");
        hw_reset; axi_write_data_first(12'h010, 32'h0);
        write_din(PT); axi_write_data_first(12'h004, 32'h2); wait_done(st); read_dout(out);
        check(out == CT, "write with data before address works");
        axi_write_strb(12'h020, 32'hAABBCCDD, 4'b0001);
        check(dut.din[127:96] == 32'h000000DD, "byte strobe updates only the selected byte");
        axi_read(12'h004, r32); axi_read(12'h040, st);
        check(r32 == 32'h0 && st == 32'h0, "CMD and CTRL read as 0");

        // ---------- Week 2: metering lock and watermark ----------
        $display("T20 reset enters LOCKED");
        hw_reset_locked;
        axi_read(12'h008, st); check(st[7:4] == 4'd1, "state after reset = LOCKED");
        run_cmd(8'h02, PT, out, st, ec); check(st[2] && ec == 8'h07 && out == 0, "ENCRYPT while locked -> ERR_LOCKED, no output");
        run_cmd(8'h01, 128'h0, out, st, ec); check(!st[2] && out[127:96] == 32'h48534D01, "GET_INFO allowed while locked");
        axi_write(12'h040, 32'h1); axi_read(12'h008, st); check(st[7:4] == 4'd1, "soft reset does not leave LOCKED");
        axi_read(12'h090, r32); out[95:64] = r32; axi_read(12'h094, r32); out[63:32] = r32; axi_read(12'h098, r32); out[31:0] = r32;
        axi_read(12'h09C, st);
        check(out[95:0] == DNA && st[0], "CHIP_ID shows the device DNA and is marked valid");

        $display("T21 wrong unlock code");
        unlock(GOOD_CODE ^ 128'h1, st, ec); read_dout(out);
        check(st[2] && ec == 8'h08 && st[7:4] == 4'd1, "-> ERR_BAD_CODE, still LOCKED");
        check(out == 128'h0 && dut.din == 128'h0, "expected code never appears in DOUT, DIN wiped");
        axi_read(12'h09C, st); check(st[2:1] == 2'd1, "failed attempt counted");

        $display("T22 correct code unlocks");
        unlock(GOOD_CODE, st, ec);
        check(!st[2] && st[7:4] == 4'd2, "-> READY");
        axi_read(12'h09C, st); check(st[2:1] == 2'd0, "failure counter cleared");
        run_cmd(8'h02, PT, out, st, ec); check(out == CT && !st[2], "ENCRYPT works after unlock");
        unlock(128'h0, st, ec); check(!st[2] && st[7:4] == 4'd2, "UNLOCK when already READY is a harmless no-op");

        $display("T23 three wrong codes zeroize");
        hw_reset_locked;
        for (i = 0; i < 3; i = i + 1) unlock(128'hBAD, st, ec);
        axi_read(12'h008, st); check(st[7:4] == 4'd4 && dut.key_valid == 8'h0, "third failure -> ZEROIZED, key slots invalid");
        unlock(GOOD_CODE, st, ec); check(st[2] && ec == 8'h04 && st[7:4] == 4'd4, "correct code afterwards -> ERR_ZEROIZED");

        $display("T24 soft reset during the unlock check returns to LOCKED");
        hw_reset_locked; write_din(GOOD_CODE); axi_write(12'h004, 32'h10);
        axi_write(12'h040, 32'h1); repeat (30) @(posedge clk);
        axi_read(12'h008, st); check(st[7:4] == 4'd1, "aborted check -> LOCKED, not READY");

        $display("T25 UNLOCK before the chip ID is read is refused");
        rst_n = 0; repeat (3) @(posedge clk); rst_n = 1;
        write_din(GOOD_CODE); axi_write(12'h004, 32'h10); wait_done(st); axi_read(12'h00C, ec);
        check(st[2] && ec == 8'h07 && st[7:4] == 4'd1, "-> ERR_LOCKED, no attempt used");
        axi_read(12'h09C, st); check(st[2:1] == 2'd0, "failure counter untouched");

        $display("T26 watermark region dump (checked by tools/ip_protect.py verify)");
        f = $fopen("wm_dump.txt", "w");
        begin : wm
            integer nz; nz = 0;
            for (i = 12'h400; i < 12'h800; i = i + 4) begin
                axi_read(i[11:0], r32); $fdisplay(f, "%03h %08h", i[11:0], r32);
                if (r32 != 0) nz = nz + 1;
            end
            check(nz == 32, "exactly 32 marked words in 0x400-0x7FC");
        end
        $fclose(f);
        axi_read(12'h3FC, r32); axi_read(12'h800, st); check(r32 == 0 && st == 0, "outside the region holes still read 0");

        $display("");
        if (errors == 0) $display("RESULT: ALL TESTS PASSED");
        else             $display("RESULT: %0d FAILURES", errors);
        $finish;
    end

    initial begin #50_000_000; $display("TIMEOUT"); $finish; end
endmodule
