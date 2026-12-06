// Mini HSM top level: AXI4-Lite register block + command FSM around aes_core.
//
// Register map (byte offsets, 32-bit access, 4 KB window):
//   0x000 ID          R    0x48534D01 ("HSM", version 1)
//   0x004 CMD         W    command opcode in [7:0], [31:8] must be 0; starts on write
//   0x008 STATUS      R    [0] BUSY [1] DONE [2] ERR [3] REJ [7:4] FSM state
//   0x00C ERRCODE     R    error code of the last accepted command
//   0x010 SLOT        R/W  [2:0] key slot
//   0x020-0x02C DIN   W    128-bit input  (DIN0 = most significant word), reads as 0
//   0x030-0x03C DOUT  R    128-bit output (DOUT0 = most significant word)
//   0x040 CTRL        W    [0] soft reset (also wipes DIN/DOUT) [1] zeroize
//   0x080 LAB_CYCLES  R    cycles of last command (LAB_BUILD=1 only)
//   0x090-0x098 CHIP_ID R  96-bit device DNA (0x090 = most significant word)
//   0x09C METER       R    [0] CHIP_ID valid [2:1] failed unlock attempts
//   0x400-0x7FC       R    watermark region (see hsm_ip.vh); other holes read 0
//
// Rules: key slots are never readable; reset enters LOCKED and only UNLOCK with
// the chip's code reaches READY; any state outside LOCKED/UNLOCK/READY/BUSY/
// ZEROIZED, a stuck AES core or a core fault zeroizes the device with ERR_FAULT;
// ZEROIZED is left only by hardware reset.
`timescale 1ns / 1ps

module hsm_top #(
    parameter [127:0] KEY0      = 128'h000102030405060708090a0b0c0d0e0f, // fixed key for week 1
    parameter         LAB_BUILD = 1,                                     // 1: measurement helpers, 0: production
    parameter [95:0]  SIM_DNA   = 96'h0123_4567_89AB_CDEF_1357_9BDF      // chip ID in simulation only
)(
    input  wire        s_axi_aclk,
    input  wire        s_axi_aresetn,
    input  wire [11:0] s_axi_awaddr,
    input  wire        s_axi_awvalid,
    output reg         s_axi_awready,
    input  wire [31:0] s_axi_wdata,
    input  wire [3:0]  s_axi_wstrb,
    input  wire        s_axi_wvalid,
    output reg         s_axi_wready,
    output reg  [1:0]  s_axi_bresp,
    output reg         s_axi_bvalid,
    input  wire        s_axi_bready,
    input  wire [11:0] s_axi_araddr,
    input  wire        s_axi_arvalid,
    output reg         s_axi_arready,
    output reg  [31:0] s_axi_rdata,
    output reg  [1:0]  s_axi_rresp,
    output reg         s_axi_rvalid,
    input  wire        s_axi_rready,
    output wire        lab_trigger     // high while AES runs (LAB_BUILD=1 only)
);

    wire clk   = s_axi_aclk;
    wire rst_n = s_axi_aresetn;

    localparam [31:0] HSM_ID = 32'h48534D01;

    `include "hsm_ip.vh"      // METER_KEY and wm_word(), from tools/ip_protect.py

    localparam [7:0] CMD_GET_INFO = 8'h01, CMD_ENCRYPT = 8'h02, CMD_DECRYPT = 8'h03,
                     CMD_UNLOCK   = 8'h10, CMD_ZEROIZE = 8'hFF;

    localparam [7:0] ERR_NONE       = 8'h00,
                     ERR_UNKNOWN    = 8'h01,
                     ERR_BUSY       = 8'h02,   // reported by software from STATUS.REJ
                     ERR_SLOT_EMPTY = 8'h03,
                     ERR_ZEROIZED   = 8'h04,
                     ERR_NOT_IMPL   = 8'h05,
                     ERR_FAULT      = 8'h06,
                     ERR_LOCKED     = 8'h07,   // command not allowed before UNLOCK
                     ERR_BAD_CODE   = 8'h08;   // wrong unlock code

    localparam [3:0] ST_RESET = 4'd0, ST_LOCKED = 4'd1, ST_READY = 4'd2,
                     ST_BUSY  = 4'd3, ST_ZEROIZED = 4'd4, ST_UNLOCK = 4'd5;

    localparam [1:0] MAX_FAILS = 2'd3;   // third wrong code zeroizes

    // Longest legal operation is 22 cycles (decrypt); anything far beyond is a fault.
    localparam [31:0] BUSY_LIMIT = 32'd64;

    // ------------------------------------------------------------------
    // AXI4-Lite write channel: address and data may arrive in any order.
    // When both are captured, a one-cycle wr_en pulse is produced.
    // ------------------------------------------------------------------
    reg  [11:0] aw_addr_q;
    reg         aw_have, w_have;
    reg  [31:0] w_data_q;
    reg  [3:0]  w_strb_q;
    reg         wr_en;
    reg  [11:0] wr_addr;
    reg  [31:0] wr_data;
    reg  [3:0]  wr_strb;

    always @(posedge clk) begin
        wr_en <= 1'b0;
        if (!rst_n) begin
            s_axi_awready <= 1'b0; s_axi_wready <= 1'b0;
            s_axi_bvalid  <= 1'b0; s_axi_bresp  <= 2'b00;
            aw_have <= 1'b0; w_have <= 1'b0;
            aw_addr_q <= 12'h0; w_data_q <= 32'h0; w_strb_q <= 4'h0;
            wr_addr <= 12'h0; wr_data <= 32'h0; wr_strb <= 4'h0;
        end else begin
            s_axi_awready <= 1'b0;
            s_axi_wready  <= 1'b0;

            if (s_axi_awvalid && !aw_have && !s_axi_awready && !s_axi_bvalid) begin
                s_axi_awready <= 1'b1;
                aw_addr_q     <= s_axi_awaddr;
                aw_have       <= 1'b1;
            end
            if (s_axi_wvalid && !w_have && !s_axi_wready && !s_axi_bvalid) begin
                s_axi_wready <= 1'b1;
                w_data_q     <= s_axi_wdata;
                w_strb_q     <= s_axi_wstrb;
                w_have       <= 1'b1;
            end
            if (aw_have && w_have && !s_axi_bvalid) begin
                wr_en   <= 1'b1;
                wr_addr <= aw_addr_q;
                wr_data <= w_data_q;
                wr_strb <= w_strb_q;
                aw_have <= 1'b0;
                w_have  <= 1'b0;
                s_axi_bvalid <= 1'b1;
                s_axi_bresp  <= 2'b00;
            end
            if (s_axi_bvalid && s_axi_bready)
                s_axi_bvalid <= 1'b0;
        end
    end

    function automatic [31:0] apply_strb;
        input [31:0] old; input [31:0] new_v; input [3:0] strb;
        integer b;
        begin
            for (b = 0; b < 4; b = b + 1)
                apply_strb[8*b +: 8] = strb[b] ? new_v[8*b +: 8] : old[8*b +: 8];
        end
    endfunction

    // ------------------------------------------------------------------
    // Registers and command FSM
    // ------------------------------------------------------------------
    (* fsm_encoding = "none" *) reg [3:0] hsm_state;   // keep our encoding so the legality check survives synthesis
    reg          st_done, st_err, st_rej;
    reg  [7:0]   err_code;
    reg  [2:0]   slot;
    reg  [127:0] din;
    reg  [127:0] dout;
    reg  [7:0]   key_valid;
    reg  [31:0]  cycle_cnt, last_cycles;
    reg  [1:0]   fail_cnt;

    wire [95:0]  dna;
    wire         dna_valid;
    device_dna #(.SIM_DNA(SIM_DNA)) u_dna (.clk(clk), .rst_n(rst_n), .dna(dna), .valid(dna_valid));

    reg          aes_start, aes_decrypt, aes_clear;
    reg  [127:0] aes_key;
    wire [127:0] aes_in;
    wire         aes_busy, aes_done, aes_fault;
    wire [127:0] aes_dout;

    aes_core u_aes (
        .clk(clk), .rst_n(rst_n), .clear(aes_clear),
        .start(aes_start), .decrypt(aes_decrypt),
        .key(aes_key), .din(aes_in),
        .busy(aes_busy), .done(aes_done), .fault(aes_fault), .dout(aes_dout)
    );

    // While checking an unlock code the core encrypts {0, DNA}; DIN holds the code.
    assign aes_in = (hsm_state == ST_UNLOCK) ? {32'h0, dna} : din;
    wire running  = (hsm_state == ST_BUSY) || (hsm_state == ST_UNLOCK);

    // Only slot 0 exists in week 1
    wire [127:0] slot_key = (slot == 3'd0) ? KEY0 : 128'h0;

    wire is_cmd_write  = wr_en && (wr_addr == 12'h004);
    wire is_ctrl_write = wr_en && (wr_addr == 12'h040);
    wire zeroize_req   = (is_cmd_write  && wr_data == {24'h0, CMD_ZEROIZE}) ||
                         (is_ctrl_write && wr_strb[0] && wr_data[1]);
    wire soft_reset    =  is_ctrl_write && wr_strb[0] && wr_data[0];

    // Every value outside these five is an unspecified state (bit flip, fault,
    // power-up without reset) and must never behave like READY.
    wire state_legal = (hsm_state == ST_LOCKED) || (hsm_state == ST_UNLOCK) ||
                       (hsm_state == ST_READY)  || (hsm_state == ST_BUSY)   ||
                       (hsm_state == ST_ZEROIZED);
    wire busy_stuck  = running && (cycle_cnt >= BUSY_LIMIT);
    wire fault       = !state_legal || busy_stuck || aes_fault;

    task automatic set_error;
        input [7:0] code;
        begin
            st_err   <= 1'b1;
            st_done  <= 1'b1;
            err_code <= code;
        end
    endtask

    always @(posedge clk) begin
        aes_start <= 1'b0;
        aes_clear <= 1'b0;

        if (!rst_n) begin
            hsm_state   <= ST_LOCKED;
            st_done     <= 1'b0;
            st_err      <= 1'b0;
            st_rej      <= 1'b0;
            err_code    <= ERR_NONE;
            slot        <= 3'd0;
            din         <= 128'h0;
            dout        <= 128'h0;
            key_valid   <= 8'b0000_0001;
            aes_decrypt <= 1'b0;
            aes_key     <= 128'h0;
            cycle_cnt   <= 32'h0;
            last_cycles <= 32'h0;
            fail_cnt    <= 2'd0;
        end else begin
            if (running) cycle_cnt <= cycle_cnt + 32'd1;

            if (wr_en) case (wr_addr)
                12'h010: if (wr_strb[0]) slot <= wr_data[2:0];
                12'h020: din[127:96] <= apply_strb(din[127:96], wr_data, wr_strb);
                12'h024: din[95:64]  <= apply_strb(din[95:64],  wr_data, wr_strb);
                12'h028: din[63:32]  <= apply_strb(din[63:32],  wr_data, wr_strb);
                12'h02C: din[31:0]   <= apply_strb(din[31:0],   wr_data, wr_strb);
                default: ;
            endcase

            // Handled outside the priority chain so a completion is never lost
            // when a command write arrives in the same cycle. Writes below win.
            if (hsm_state == ST_BUSY && aes_done) begin
                dout        <= aes_dout;
                din         <= 128'h0;          // input no longer needed
                aes_key     <= 128'h0;
                last_cycles <= cycle_cnt;
                st_done     <= 1'b1;
                hsm_state   <= ST_READY;
            end

            // Unlock check finished. The expected code stays inside: DOUT is not written.
            if (hsm_state == ST_UNLOCK && aes_done) begin
                din     <= 128'h0;
                aes_key <= 128'h0;
                st_done <= 1'b1;
                if (aes_dout == din) begin
                    fail_cnt  <= 2'd0;
                    hsm_state <= ST_READY;
                end else begin
                    fail_cnt <= fail_cnt + 2'd1;
                    st_err   <= 1'b1;
                    err_code <= ERR_BAD_CODE;
                    if (fail_cnt + 2'd1 >= MAX_FAILS) begin
                        hsm_state <= ST_ZEROIZED;
                        key_valid <= 8'h00;
                    end else
                        hsm_state <= ST_LOCKED;
                end
            end

            // Priority 1: zeroize, requested or forced by a fault
            if (zeroize_req || fault) begin
                hsm_state <= ST_ZEROIZED;
                key_valid <= 8'h00;
                aes_clear <= 1'b1;
                aes_key   <= 128'h0;
                din       <= 128'h0;
                dout      <= 128'h0;
                st_done   <= 1'b1;
                st_rej    <= 1'b0;
                st_err    <= fault;
                err_code  <= fault ? ERR_FAULT : ERR_NONE;
            end
            // Priority 2: soft reset; never leaves LOCKED or ZEROIZED
            else if (soft_reset) begin
                if (running) begin
                    aes_clear <= 1'b1;
                    hsm_state <= (hsm_state == ST_UNLOCK) ? ST_LOCKED : ST_READY;
                end
                st_done  <= 1'b0;
                st_err   <= 1'b0;
                st_rej   <= 1'b0;
                err_code <= ERR_NONE;
                din      <= 128'h0;
                dout     <= 128'h0;
                aes_key  <= 128'h0;
            end
            // Priority 3: command
            else if (is_cmd_write) begin
                if (running)
                    st_rej <= 1'b1;             // rejected; the running operation keeps its status
                else begin
                    st_done  <= 1'b0;
                    st_err   <= 1'b0;
                    st_rej   <= 1'b0;
                    err_code <= ERR_NONE;
                    dout     <= 128'h0;         // never show an old result for a new command
                    if (hsm_state == ST_ZEROIZED)
                        set_error(ERR_ZEROIZED);
                    else if (wr_data[31:8] != 24'h0)
                        set_error(ERR_UNKNOWN);
                    else if (hsm_state == ST_LOCKED && wr_data[7:0] != CMD_GET_INFO && wr_data[7:0] != CMD_UNLOCK)
                        set_error(ERR_LOCKED);
                    else case (wr_data[7:0])
                        CMD_UNLOCK: begin
                            if (hsm_state == ST_READY)
                                st_done <= 1'b1;        // already unlocked: no-op
                            else if (!dna_valid)
                                set_error(ERR_LOCKED);  // chip ID not read yet, try again
                            else begin
                                aes_key     <= METER_KEY;
                                aes_decrypt <= 1'b0;
                                aes_start   <= 1'b1;
                                cycle_cnt   <= 32'h0;
                                hsm_state   <= ST_UNLOCK;
                            end
                        end
                        CMD_GET_INFO: begin
                            dout    <= {HSM_ID,
                                        (LAB_BUILD ? 32'h8000_0000 : 32'h0) | 32'h0000_0007, // bit0 ENC, bit1 DEC, bit2 METER, bit31 LAB
                                        {24'h0, key_valid},
                                        32'h0};
                            st_done <= 1'b1;
                        end
                        CMD_ENCRYPT, CMD_DECRYPT: begin
                            // Two independent checks: a single flipped key_valid bit
                            // must not turn an empty slot into a usable (all-zero) key.
                            if (slot != 3'd0 || !key_valid[slot])
                                set_error(ERR_SLOT_EMPTY);
                            else begin
                                aes_key     <= slot_key;
                                aes_decrypt <= (wr_data[7:0] == CMD_DECRYPT);
                                aes_start   <= 1'b1;
                                cycle_cnt   <= 32'h0;
                                hsm_state   <= ST_BUSY;
                            end
                        end
                        8'h20, 8'h30, 8'h31, 8'h32, 8'h40, 8'h41:   // planned for later weeks
                            set_error(ERR_NOT_IMPL);
                        default:
                            set_error(ERR_UNKNOWN);
                    endcase
                end
            end
        end
    end

    // ------------------------------------------------------------------
    // AXI4-Lite read channel (DIN, CMD and CTRL are write-only and read as 0)
    // ------------------------------------------------------------------
    reg [31:0] rd_mux;
    always @(*) begin
        case (s_axi_araddr)
            12'h000: rd_mux = HSM_ID;
            12'h008: rd_mux = {24'h0, hsm_state, st_rej, st_err, st_done, running};
            12'h00C: rd_mux = {24'h0, err_code};
            12'h010: rd_mux = {29'h0, slot};
            12'h030: rd_mux = dout[127:96];
            12'h034: rd_mux = dout[95:64];
            12'h038: rd_mux = dout[63:32];
            12'h03C: rd_mux = dout[31:0];
            12'h080: rd_mux = LAB_BUILD ? last_cycles : 32'h0;
            12'h090: rd_mux = dna[95:64];
            12'h094: rd_mux = dna[63:32];
            12'h098: rd_mux = dna[31:0];
            12'h09C: rd_mux = {29'h0, fail_cnt, dna_valid};
            default: rd_mux = wm_word(s_axi_araddr);
        endcase
    end

    always @(posedge clk) begin
        if (!rst_n) begin
            s_axi_arready <= 1'b0;
            s_axi_rvalid  <= 1'b0;
            s_axi_rdata   <= 32'h0;
            s_axi_rresp   <= 2'b00;
        end else begin
            s_axi_arready <= 1'b0;
            if (s_axi_arvalid && !s_axi_arready && !s_axi_rvalid) begin
                s_axi_arready <= 1'b1;
                s_axi_rdata   <= rd_mux;
                s_axi_rresp   <= 2'b00;
                s_axi_rvalid  <= 1'b1;
            end
            if (s_axi_rvalid && s_axi_rready)
                s_axi_rvalid <= 1'b0;
        end
    end

    generate
        if (LAB_BUILD) begin : g_lab
            assign lab_trigger = aes_busy;
        end else begin : g_prod
            assign lab_trigger = 1'b0;
        end
    endgenerate

endmodule
