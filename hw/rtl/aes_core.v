// Iterative AES-128 core: one round per clock cycle.
// Encrypt: 10 cycles. Decrypt: 21 cycles (10 key expansion + 1 + 10 rounds).
// Byte order follows FIPS-197: bits [127:120] are byte 0, s[r][c] = in[r + 4c].
// Illegal FSM states and round values abort the operation and pulse `fault`.
// Otherwise the core is intentionally unprotected; it is the target for later
// fault-injection and side-channel experiments.
`timescale 1ns / 1ps

module aes_core (
    input  wire         clk,
    input  wire         rst_n,     // synchronous, active-low
    input  wire         clear,     // zeroize: wipe all internal state
    input  wire         start,     // one-cycle pulse
    input  wire         decrypt,   // sampled on start
    input  wire [127:0] key,       // sampled on start
    input  wire [127:0] din,       // sampled on start
    output reg          busy,
    output reg          done,      // one-cycle pulse, dout valid
    output reg          fault,     // one-cycle pulse: illegal state detected, operation aborted
    output wire [127:0] dout
);

`include "aes_sbox_funcs.vh"

    // GF(2^8) multiply by 2 ("xtime")
    function automatic [7:0] xt;
        input [7:0] a;
        xt = {a[6:0], 1'b0} ^ (a[7] ? 8'h1B : 8'h00);
    endfunction

    // GF(2^8) multiply by 9, 11, 13, 14 (InvMixColumns)
    function automatic [7:0] m9;  input [7:0] a; m9  = xt(xt(xt(a))) ^ a;                 endfunction
    function automatic [7:0] m11; input [7:0] a; m11 = xt(xt(xt(a))) ^ xt(a) ^ a;         endfunction
    function automatic [7:0] m13; input [7:0] a; m13 = xt(xt(xt(a))) ^ xt(xt(a)) ^ a;     endfunction
    function automatic [7:0] m14; input [7:0] a; m14 = xt(xt(xt(a))) ^ xt(xt(a)) ^ xt(a); endfunction

    function automatic [7:0] getb;
        input [127:0] s; input integer i;
        getb = s[127 - 8*i -: 8];
    endfunction

    function automatic [127:0] sub_bytes;
        input [127:0] s; integer i;
        begin
            for (i = 0; i < 16; i = i + 1)
                sub_bytes[127 - 8*i -: 8] = aes_sbox(getb(s, i));
        end
    endfunction

    function automatic [127:0] inv_sub_bytes;
        input [127:0] s; integer i;
        begin
            for (i = 0; i < 16; i = i + 1)
                inv_sub_bytes[127 - 8*i -: 8] = aes_inv_sbox(getb(s, i));
        end
    endfunction

    // Row r rotates left by r: s'[r][c] = s[r][(c + r) mod 4]
    function automatic [127:0] shift_rows;
        input [127:0] s; integer r, c;
        begin
            for (c = 0; c < 4; c = c + 1)
                for (r = 0; r < 4; r = r + 1)
                    shift_rows[127 - 8*(r + 4*c) -: 8] = getb(s, r + 4*((c + r) % 4));
        end
    endfunction

    // Row r rotates right by r; +4 keeps the modulo operand non-negative
    function automatic [127:0] inv_shift_rows;
        input [127:0] s; integer r, c;
        begin
            for (c = 0; c < 4; c = c + 1)
                for (r = 0; r < 4; r = r + 1)
                    inv_shift_rows[127 - 8*(r + 4*c) -: 8] = getb(s, r + 4*((c + 4 - r) % 4));
        end
    endfunction

    // Each column times the matrix [02 03 01 01] (rotated per row)
    function automatic [127:0] mix_columns;
        input [127:0] s; integer c;
        reg [7:0] a0, a1, a2, a3;
        begin
            for (c = 0; c < 4; c = c + 1) begin
                a0 = getb(s, 4*c); a1 = getb(s, 4*c+1); a2 = getb(s, 4*c+2); a3 = getb(s, 4*c+3);
                mix_columns[127 - 32*c -: 32] = {
                    xt(a0) ^ (xt(a1) ^ a1) ^ a2 ^ a3,
                    a0 ^ xt(a1) ^ (xt(a2) ^ a2) ^ a3,
                    a0 ^ a1 ^ xt(a2) ^ (xt(a3) ^ a3),
                    (xt(a0) ^ a0) ^ a1 ^ a2 ^ xt(a3)
                };
            end
        end
    endfunction

    // Each column times the inverse matrix [0E 0B 0D 09]
    function automatic [127:0] inv_mix_columns;
        input [127:0] s; integer c;
        reg [7:0] a0, a1, a2, a3;
        begin
            for (c = 0; c < 4; c = c + 1) begin
                a0 = getb(s, 4*c); a1 = getb(s, 4*c+1); a2 = getb(s, 4*c+2); a3 = getb(s, 4*c+3);
                inv_mix_columns[127 - 32*c -: 32] = {
                    m14(a0) ^ m11(a1) ^ m13(a2) ^ m9(a3),
                    m9(a0)  ^ m14(a1) ^ m11(a2) ^ m13(a3),
                    m13(a0) ^ m9(a1)  ^ m14(a2) ^ m11(a3),
                    m11(a0) ^ m13(a1) ^ m9(a2)  ^ m14(a3)
                };
            end
        end
    endfunction

    // SubWord(RotWord(w)) used by the key schedule
    function automatic [31:0] sub_rot;
        input [31:0] w;
        sub_rot = {aes_sbox(w[23:16]), aes_sbox(w[15:8]), aes_sbox(w[7:0]), aes_sbox(w[31:24])};
    endfunction

    function automatic [7:0] rcon;
        input [3:0] i;
        case (i)
            4'd1: rcon = 8'h01; 4'd2: rcon = 8'h02; 4'd3: rcon = 8'h04; 4'd4:  rcon = 8'h08;
            4'd5: rcon = 8'h10; 4'd6: rcon = 8'h20; 4'd7: rcon = 8'h40; 4'd8:  rcon = 8'h80;
            4'd9: rcon = 8'h1B; 4'd10: rcon = 8'h36; default: rcon = 8'h00;
        endcase
    endfunction

    // k[i-1] -> k[i]
    function automatic [127:0] next_key;
        input [127:0] k; input [3:0] i;
        reg [31:0] w0, w1, w2, w3, n0, n1, n2, n3;
        begin
            {w0, w1, w2, w3} = k;
            n0 = w0 ^ sub_rot(w3) ^ {rcon(i), 24'h0};
            n1 = w1 ^ n0;
            n2 = w2 ^ n1;
            n3 = w3 ^ n2;
            next_key = {n0, n1, n2, n3};
        end
    endfunction

    // k[i] -> k[i-1] (inverse of next_key)
    function automatic [127:0] prev_key;
        input [127:0] k; input [3:0] i;
        reg [31:0] w0, w1, w2, w3, v0, v1, v2, v3;
        begin
            {w0, w1, w2, w3} = k;
            v3 = w3 ^ w2;
            v2 = w2 ^ w1;
            v1 = w1 ^ w0;
            v0 = w0 ^ sub_rot(v3) ^ {rcon(i), 24'h0};
            prev_key = {v0, v1, v2, v3};
        end
    endfunction

    localparam S_IDLE  = 3'd0,
               S_ENC   = 3'd1,   // encryption rounds 1..10
               S_KEXP  = 3'd2,   // expand k0 -> k10 before decryption
               S_DINIT = 3'd3,   // state = din ^ k10
               S_DEC   = 3'd4;   // decryption rounds 10..1

    (* fsm_encoding = "none" *) reg [2:0] fsm;   // keep our encoding so the illegal-state checks survive synthesis
    reg [3:0]   round;
    reg [127:0] state;
    reg [127:0] rk;      // current round key
    reg [127:0] din_q;   // ciphertext held during key expansion

    assign dout = state;

    wire [127:0] enc_nk = next_key(rk, round);
    wire [127:0] enc_sr = shift_rows(sub_bytes(state));
    wire [127:0] dec_pk = prev_key(rk, round);
    wire [127:0] dec_t  = inv_sub_bytes(inv_shift_rows(state)) ^ dec_pk;

    // Outside S_IDLE the round counter must be 1..10; 0 and 11..15 are never produced.
    wire round_bad = (fsm != S_IDLE) && ((round == 4'd0) || (round > 4'd10));

    always @(posedge clk) begin
        done  <= 1'b0;
        fault <= 1'b0;
        if (!rst_n || clear) begin
            fsm   <= S_IDLE;
            busy  <= 1'b0;
            round <= 4'd0;
            state <= 128'h0;
            rk    <= 128'h0;
            din_q <= 128'h0;
        end else if (round_bad || fsm > S_DEC) begin
            // Unspecified state: wipe everything, release nothing, report it.
            fsm   <= S_IDLE;
            busy  <= 1'b0;
            fault <= 1'b1;
            round <= 4'd0;
            state <= 128'h0;
            rk    <= 128'h0;
            din_q <= 128'h0;
        end else begin
            case (fsm)
            S_IDLE: if (start) begin
                busy  <= 1'b1;
                rk    <= key;
                round <= 4'd1;
                if (!decrypt) begin
                    state <= din ^ key;
                    fsm   <= S_ENC;
                end else begin
                    din_q <= din;
                    fsm   <= S_KEXP;
                end
            end

            S_ENC: begin
                state <= (round == 4'd10) ? (enc_sr ^ enc_nk)
                                          : (mix_columns(enc_sr) ^ enc_nk);
                rk    <= enc_nk;
                if (round == 4'd10) begin
                    fsm   <= S_IDLE;
                    busy  <= 1'b0;
                    done  <= 1'b1;
                    rk    <= 128'h0;   // do not leave key material in flip-flops
                    round <= 4'd0;
                end else
                    round <= round + 4'd1;
            end

            S_KEXP: begin
                rk <= enc_nk;
                if (round == 4'd10) fsm <= S_DINIT;
                else                round <= round + 4'd1;
            end

            S_DINIT: begin
                state <= din_q ^ rk;
                din_q <= 128'h0;
                round <= 4'd10;
                fsm   <= S_DEC;
            end

            S_DEC: begin
                state <= (round == 4'd1) ? dec_t : inv_mix_columns(dec_t);
                rk    <= dec_pk;
                if (round == 4'd1) begin
                    fsm   <= S_IDLE;
                    busy  <= 1'b0;
                    done  <= 1'b1;
                    rk    <= 128'h0;
                    round <= 4'd0;
                end else
                    round <= round - 4'd1;
            end

            default: fsm <= S_IDLE;   // unreachable: illegal values are handled above
            endcase
        end
    end

endmodule
