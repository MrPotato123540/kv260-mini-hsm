# 3. `hw/rtl/aes_core.v`: the AES-128 engine

**What it does:** encrypts or decrypts one 128-bit block with a 128-bit key. Encryption
takes 10 clock cycles, decryption 21.

**Where it sits:** `hsm_top.v` instantiates it as `u_aes` and is the only module that talks
to it. The core knows nothing about AXI, registers or key slots; it just computes AES.

This document first introduces the Verilog needed to read the file, then explains the
architecture, and then walks through the code block by block. The mathematics behind each
function is in [1. The mathematics of AES-128](01-aes-math.md).

**Contents**

- [3.1 Verilog in ten minutes](#31-verilog-in-ten-minutes)
- [3.2 Architecture: why "iterative"](#32-architecture-why-iterative)
- [3.3 Header and ports](#33-header-and-ports)
- [3.4 Byte arithmetic functions](#34-byte-arithmetic-functions)
- [3.5 Byte access, SubBytes and ShiftRows](#35-byte-access-subbytes-and-shiftrows)
- [3.6 MixColumns and InvMixColumns](#36-mixcolumns-and-invmixcolumns)
- [3.7 Key schedule functions](#37-key-schedule-functions)
- [3.8 States, registers and the four round wires](#38-states-registers-and-the-four-round-wires)
- [3.9 The clocked block: the state machine](#39-the-clocked-block-the-state-machine)
- [3.10 Cycle-by-cycle timelines](#310-cycle-by-cycle-timelines)
- [3.11 Security notes](#311-security-notes)

---

## 3.1 Verilog in ten minutes

Verilog is a *hardware description language*. It looks a little like C, but it describes a
circuit, not a list of instructions. Keeping these ideas in mind makes every line of this file
readable.

**Everything runs at the same time.** In C, line 2 runs after line 1. In Verilog, every
`assign`, every `always` block and every module instance becomes a piece of hardware, and all
of them work in parallel, all the time.

**`module` and ports.** A `module` is a hardware block with inputs and outputs, like a chip
with pins. Its port list says which signals go in and which come out.

**Bit vectors.** `wire [127:0] din` is a bundle of 128 wires. The number before the colon is
the index of the leftmost (most significant) bit, the number after it the rightmost.
`din[7:0]` selects the lowest eight bits.

**Number literals.** `8'h1B` means "an 8-bit number written in hexadecimal, value 1B".
`4'd10` is "4 bits, decimal 10". `1'b0` is "1 bit, binary 0". `128'h0` is 128 zero bits.

**`wire` and `reg`.**
- A `wire` is a connection. It has no memory; its value is whatever drives it right now.
- A `reg` is a variable that gets its value inside an `always` block or a function. Inside a
  clocked `always` block, a `reg` becomes a **flip-flop**: a one-bit memory cell that captures
  its input at the clock edge and holds it until the next edge.

**Combinational and sequential logic.**
- *Combinational* logic computes its output directly from its inputs, like a calculator with
  no memory. `assign` statements and `function`s are combinational.
- *Sequential* logic has memory and changes only on a clock edge. `always @(posedge clk)`
  describes sequential logic: everything inside happens at the rising edge (`posedge`) of
  `clk`.

**`<=` versus `=`.**
- `<=` (*non-blocking* assignment) is used in clocked blocks. All right-hand sides are
  evaluated with the values from just before the clock edge, and all left-hand sides are
  updated together afterwards. So `a <= b; b <= a;` swaps `a` and `b`, exactly as two real
  flip-flops would.
- If the same `reg` gets several `<=` assignments in one clock edge, **the last one wins**.
  This file uses that rule on purpose to give signals a default value at the top of a block.
- `=` (*blocking* assignment) updates immediately, like in C. It is used inside functions,
  which describe combinational logic.

**Concatenation.** `{a, b}` joins vectors: if `a` is 8 bits and `b` is 24 bits, `{a, b}` is 32
bits with `a` on the left. On the left side of an assignment it splits instead:
`{w0, w1, w2, w3} = k;` cuts a 128-bit `k` into four 32-bit pieces.

**Indexed part-select.** `s[start -: 8]` selects 8 bits counting *down* from `start`;
`s[start +: 8]` selects 8 bits counting *up*. Plain `s[hi:lo]` cannot be used when the bounds
are computed from a variable, because Verilog requires the width of a selection to be a
constant, and `-:` / `+:` make the width explicit.

**Loops are unrolled.** A `for` loop in a function does not run repeatedly over time. The
synthesis tool copies its body once per iteration and builds all copies side by side. A loop
of 16 iterations becomes 16 parallel circuits.

**`localparam`** defines a named constant inside a module, like `const` or an `enum` in C.

---

## 3.2 Architecture: why "iterative"

AES-128 has 10 rounds. There are two classic ways to build it in hardware:

| Approach | Hardware | Time per block |
|---|---|---|
| Fully unrolled | 10 copies of the round logic in a row | 1 cycle (or 1 per block in a pipeline) |
| **Iterative** (this core) | 1 copy of the round logic + registers | 10 cycles |

The iterative design builds the logic of a *single* round and sends the block through it
once per clock cycle, storing the intermediate result in the `state` register. It uses
roughly a tenth of the logic. Speed does not matter for an HSM that receives one block at a
time over a slow register bus, and this structure has a second advantage: power analysis
literature (week 4) almost always targets exactly this architecture, where the `state`
register is overwritten once per round.

The key schedule is iterative too: the core keeps only the current round key in the `rk`
register and computes the next one in the same cycle it is needed, instead of storing all
eleven keys.

```
            ┌──────────────────────────────────────────────┐
            │         combinational round logic           │
  state ───►│ SubBytes → ShiftRows → MixColumns → ⊕ key   ├───► next state
   rk   ───►│ next_key / prev_key                          ├───► next rk
            └──────────────────────────────────────────────┘
                 ▲                                    │
                 └──────── registers, clock edge ◄────┘
```

---

## 3.3 Header and ports

```verilog
// Iterative AES-128 core: one round per clock cycle.
// Encrypt: 10 cycles. Decrypt: 21 cycles (10 key expansion + 1 + 10 rounds).
// Byte order follows FIPS-197: bits [127:120] are byte 0, s[r][c] = in[r + 4c].
// Illegal FSM states and round values abort the operation and pulse `fault`.
// Otherwise the core is intentionally unprotected; it is the target for later
// fault-injection and side-channel experiments.
`timescale 1ns / 1ps
```

- The comment summarises the timing, the byte order (explained in
  [section 1.2](01-aes-math.md#12-the-state-and-the-byte-order)), the one protection the core
  has (it refuses to continue from a state that should never occur), and the fact that it is
  otherwise deliberately left without countermeasures.
- `` `timescale 1ns / 1ps `` only matters in simulation. The first value is the time unit
  (`#5` means 5 ns), the second the precision. Synthesis ignores it.

```verilog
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
```

| Port | Width | Direction | Meaning |
|---|---|---|---|
| `clk` | 1 | in | Clock. Every flip-flop in the core updates on its rising edge. |
| `rst_n` | 1 | in | Reset. The `_n` suffix means *active-low*: the core resets while it is 0. It is *synchronous*: it takes effect on a clock edge, not instantly. |
| `clear` | 1 | in | Zeroize. When 1, all internal registers are wiped on the next edge. |
| `start` | 1 | in | A one-cycle pulse that starts an operation. |
| `decrypt` | 1 | in | 0 = encrypt, 1 = decrypt. Read only at the moment `start` is 1. |
| `key` | 128 | in | The cipher key. Read only at `start`. |
| `din` | 128 | in | The input block. Read only at `start`. |
| `busy` | 1 | out | 1 while an operation is running. |
| `done` | 1 | out | 1 for exactly one cycle when the result is ready. |
| `fault` | 1 | out | 1 for exactly one cycle when the core found itself in a state that should be impossible and aborted (section 3.9). |
| `dout` | 128 | out | The result, valid when `done` is 1 (and afterwards until the next operation). |

`busy`, `done` and `fault` are `output reg` because they are assigned inside the clocked block. `dout`
is `output wire` because it is simply connected to the `state` register with `assign`.

"Sampled on start" means the core copies these inputs into its own registers in the cycle
`start` is high. After that, the caller may change them without disturbing the operation.

```verilog
`include "aes_sbox_funcs.vh"
```

Pastes the generated file in at this point, which defines the functions `aes_sbox` and
`aes_inv_sbox` inside this module. See [2. gen_sbox.py](02-gen-sbox.md).

---

## 3.4 Byte arithmetic functions

```verilog
    // GF(2^8) multiply by 2 ("xtime")
    function automatic [7:0] xt;
        input [7:0] a;
        xt = {a[6:0], 1'b0} ^ (a[7] ? 8'h1B : 8'h00);
    endfunction
```

- `function automatic [7:0] xt;` declares a function that returns 8 bits. `automatic` gives
  each call its own variables; this function is called dozens of times in one expression.
- `input [7:0] a;` is its single 8-bit argument.
- `{a[6:0], 1'b0}` takes bits 6 to 0 of `a` and appends a 0 on the right: a left shift by one,
  with bit 7 discarded.
- `(a[7] ? 8'h1B : 8'h00)` is the conditional operator, as in C: if bit 7 was 1, the value is
  `0x1B`, otherwise `0x00`.
- `^` XORs the two. The result is $2 \bullet a$ in $\mathrm{GF}(2^8)$
  ([section 1.7](01-aes-math.md#17-xtime-multiplying-by-2)).

In hardware this is eight wires and four XOR gates: the shift is free (wiring), and only the
four bit positions where `0x1B` has ones need a gate.

```verilog
    // GF(2^8) multiply by 9, 11, 13, 14 (InvMixColumns)
    function automatic [7:0] m9;  input [7:0] a; m9  = xt(xt(xt(a))) ^ a;                 endfunction
    function automatic [7:0] m11; input [7:0] a; m11 = xt(xt(xt(a))) ^ xt(a) ^ a;         endfunction
    function automatic [7:0] m13; input [7:0] a; m13 = xt(xt(xt(a))) ^ xt(xt(a)) ^ a;     endfunction
    function automatic [7:0] m14; input [7:0] a; m14 = xt(xt(xt(a))) ^ xt(xt(a)) ^ xt(a); endfunction
```

Each constant is written as a sum of powers of two:

$$
9 = 8 + 1, \quad 11 = 8 + 2 + 1, \quad 13 = 8 + 4 + 1, \quad 14 = 8 + 4 + 2
$$

and $8a$, $4a$, $2a$ are three, two and one applications of `xt`
([section 1.8](01-aes-math.md#18-multiplying-by-any-constant)). Each function is written on one
line because it is short; `input [7:0] a;` and the assignment are separate statements
separated by semicolons.

---

## 3.5 Byte access, SubBytes and ShiftRows

```verilog
    function automatic [7:0] getb;
        input [127:0] s; input integer i;
        getb = s[127 - 8*i -: 8];
    endfunction
```

Returns byte `i` (0 to 15) of a 128-bit value. Byte 0 is the most significant byte, so it
starts at bit 127; each following byte starts 8 bits lower.

| `i` | `127 - 8*i` | Selected bits |
|---|---|---|
| 0 | 127 | `[127:120]` |
| 1 | 119 | `[119:112]` |
| 15 | 7 | `[7:0]` |

`input integer i` declares a 32-bit signed integer argument. Because every call in this file
passes a constant (a loop index), the selection is fixed at build time and costs no logic.

```verilog
    function automatic [127:0] sub_bytes;
        input [127:0] s; integer i;
        begin
            for (i = 0; i < 16; i = i + 1)
                sub_bytes[127 - 8*i -: 8] = aes_sbox(getb(s, i));
        end
    endfunction
```

- `integer i;` declares the loop variable.
- `begin ... end` groups several statements, like `{ ... }` in C.
- The loop takes each byte, passes it through the S-box, and writes the result to the same
  position of the return value.
- The loop is unrolled: the hardware contains **16 S-box lookups working in parallel**. All 16
  bytes are substituted in the same clock cycle.

```verilog
    function automatic [127:0] inv_sub_bytes;
        input [127:0] s; integer i;
        begin
            for (i = 0; i < 16; i = i + 1)
                inv_sub_bytes[127 - 8*i -: 8] = aes_inv_sbox(getb(s, i));
        end
    endfunction
```

The same structure with the inverse S-box, for decryption.

```verilog
    // Row r rotates left by r: s'[r][c] = s[r][(c + r) mod 4]
    function automatic [127:0] shift_rows;
        input [127:0] s; integer r, c;
        begin
            for (c = 0; c < 4; c = c + 1)
                for (r = 0; r < 4; r = r + 1)
                    shift_rows[127 - 8*(r + 4*c) -: 8] = getb(s, r + 4*((c + r) % 4));
        end
    endfunction
```

- Two nested loops visit every row `r` and column `c` of the state.
- `r + 4*c` is the linear byte index of position $(r, c)$ in column-major order.
- The byte written to position $(r, c)$ is taken from position $(r, (c + r) \bmod 4)$: row `r`
  rotated left by `r` ([section 1.11](01-aes-math.md#111-shiftrows-as-a-permutation)).
- Because all indices are constants after unrolling, this function produces **no gates at all**.
  It only decides which wire connects to which; the synthesis tool simply routes the bytes to
  their new positions.

```verilog
    // Row r rotates right by r; +4 keeps the modulo operand non-negative
    function automatic [127:0] inv_shift_rows;
        input [127:0] s; integer r, c;
        begin
            for (c = 0; c < 4; c = c + 1)
                for (r = 0; r < 4; r = r + 1)
                    inv_shift_rows[127 - 8*(r + 4*c) -: 8] = getb(s, r + 4*((c + 4 - r) % 4));
        end
    endfunction
```

The inverse rotates right: source column $(c - r) \bmod 4$. In Verilog, as in C, `%` keeps the
sign of its left operand, so `(0 - 1) % 4` would be `-1`, an invalid index. Writing
`(c + 4 - r) % 4` keeps the left operand between 1 and 7, which gives the same result modulo 4
without ever going negative.

---

## 3.6 MixColumns and InvMixColumns

```verilog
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
```

- `reg [7:0] a0, a1, a2, a3;` are local variables inside the function. Here `reg` does **not**
  create flip-flops; inside a function it only names intermediate values.
- For each column `c`, the four bytes `4c` to `4c+3` (top to bottom) are read into `a0..a3`.
- The four expressions are the four rows of the matrix product
  ([section 1.12](01-aes-math.md#112-mixcolumns-as-a-matrix-product)), using
  $2a = $ `xt(a)` and $3a = $ `xt(a) ^ a`. Reading the first line against the first matrix row
  `02 03 01 01`: `xt(a0)` is $02 \bullet a_0$, `(xt(a1) ^ a1)` is $03 \bullet a_1$, and `a2`,
  `a3` are multiplied by 1.
- `{ ..., ..., ..., ... }` concatenates the four 8-bit results into one 32-bit column, top byte
  first, and writes it to the 32-bit slice belonging to column `c`.

```verilog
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
```

Identical structure with the inverse matrix. Its first row is `0E 0B 0D 09`, which is
`m14`, `m11`, `m13`, `m9`. The inverse matrix has larger constants, which is why decryption
needs noticeably more logic per column than encryption.

---

## 3.7 Key schedule functions

```verilog
    // SubWord(RotWord(w)) used by the key schedule
    function automatic [31:0] sub_rot;
        input [31:0] w;
        sub_rot = {aes_sbox(w[23:16]), aes_sbox(w[15:8]), aes_sbox(w[7:0]), aes_sbox(w[31:24])};
    endfunction
```

A 32-bit word holds four bytes: `w[31:24]` is byte 0, `w[23:16]` byte 1, `w[15:8]` byte 2,
`w[7:0]` byte 3.

- RotWord turns $(b_0, b_1, b_2, b_3)$ into $(b_1, b_2, b_3, b_0)$.
- SubWord passes each byte through the S-box.

The function does both at once: it places byte 1 first and byte 0 last, and wraps each one in
`aes_sbox`. Four S-box lookups, working in parallel.

```verilog
    function automatic [7:0] rcon;
        input [3:0] i;
        case (i)
            4'd1: rcon = 8'h01; 4'd2: rcon = 8'h02; 4'd3: rcon = 8'h04; 4'd4:  rcon = 8'h08;
            4'd5: rcon = 8'h10; 4'd6: rcon = 8'h20; 4'd7: rcon = 8'h40; 4'd8:  rcon = 8'h80;
            4'd9: rcon = 8'h1B; 4'd10: rcon = 8'h36; default: rcon = 8'h00;
        endcase
    endfunction
```

The round constants for rounds 1 to 10 ([section 1.14](01-aes-math.md#114-the-key-schedule)).
Each value is the previous one multiplied by 2 in $\mathrm{GF}(2^8)$. They are written as a
table rather than computed, because a table of ten constants is smaller than a chain of xtime
operations.

`input [3:0] i` is 4 bits, which can represent 0 to 15, but only 1 to 10 are meaningful. The
`default` branch gives every other value a defined result. Without it, the function would
have no output for those inputs, and in a combinational block that can make the synthesis
tool create a *latch* (an unintended memory element). Always covering every case is good
practice.

```verilog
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
```

- `{w0, w1, w2, w3} = k;` splits the 128-bit key into four 32-bit words, `w0` being the most
  significant.
- `{rcon(i), 24'h0}` builds the 32-bit word $(\mathrm{rc}_i, 0, 0, 0)$: the 8-bit constant
  followed by 24 zero bits.
- The four lines are the key schedule equations in order. Each one uses the word computed on
  the line before, so in hardware they form a chain: `n3` is only ready after `n0`, `n1` and
  `n2`. This chain is part of the *critical path*, the longest path through the logic, which
  determines how fast the clock can be. At 100 MHz there is plenty of margin.
- `next_key = {n0, n1, n2, n3};` joins the four new words into the 128-bit result.

```verilog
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
```

Here `w0..w3` are the words of the *current* key $k_i$ and `v0..v3` the words of the previous
key $k_{i-1}$. The derivation of these four lines, step by step, is in
[section 1.15](01-aes-math.md#115-running-the-key-schedule-backwards). Two points about the
code:

- The order of the lines matters: `v0` needs `v3`, so `v3` is computed first.
- Unlike `next_key`, there is no chain: `v1`, `v2` and `v3` each need only two words of the
  input, and `v0` needs one S-box step. The backward step is actually shallower than the
  forward one.

The argument `i` is the round number of the *current* key: going from $k_i$ back to
$k_{i-1}$ undoes the step that used $\mathrm{Rcon}_i$.

---

## 3.8 States, registers and the four round wires

```verilog
    localparam S_IDLE  = 3'd0,
               S_ENC   = 3'd1,   // encryption rounds 1..10
               S_KEXP  = 3'd2,   // expand k0 -> k10 before decryption
               S_DINIT = 3'd3,   // state = din ^ k10
               S_DEC   = 3'd4;   // decryption rounds 10..1
```

Names for the five states of the state machine. Five values fit in 3 bits (0 to 7).

```verilog
    (* fsm_encoding = "none" *) reg [2:0] fsm;   // keep our encoding so the illegal-state checks survive synthesis
    reg [3:0]   round;
    reg [127:0] state;
    reg [127:0] rk;      // current round key
    reg [127:0] din_q;   // ciphertext held during key expansion
```

These are the core's main flip-flops, 391 bits in total (plus the two output flags `busy` and `done`):

| Register | Bits | Holds |
|---|---|---|
| `fsm` | 3 | the current state |
| `round` | 4 | the round counter, 0 to 10 |
| `state` | 128 | the AES state matrix |
| `rk` | 128 | the current round key |
| `din_q` | 128 | a copy of the ciphertext while the key is expanded before decryption |

`din_q` is needed because decryption spends 10 cycles expanding the key before it can use the
ciphertext, and the caller is allowed to change `din` after `start`.

**`(* fsm_encoding = "none" *)`** is a *synthesis attribute*: an instruction to Vivado written
inside `(* ... *)`. Simulators ignore it. Without it, Vivado recognises `fsm` as a state machine
and may re-encode it, for example as one-hot (one flip-flop per state). It may also treat the
unused codes 5, 6 and 7 as **don't-care** conditions, because no assignment in the code ever
produces them, and remove the logic that handles them. That is exactly the optimization the
course's first week describes, and here it would silently delete our protection. The attribute
tells Vivado to keep the encoding as written, so the checks in section 3.9 survive synthesis.
After synthesis, the log should show that `fsm` was not extracted as a state machine.

```verilog
    assign dout = state;
```

A continuous assignment: `dout` is permanently wired to the `state` register. Whatever
`state` holds is visible on `dout`.

```verilog
    wire [127:0] enc_nk = next_key(rk, round);
    wire [127:0] enc_sr = shift_rows(sub_bytes(state));
    wire [127:0] dec_pk = prev_key(rk, round);
    wire [127:0] dec_t  = inv_sub_bytes(inv_shift_rows(state)) ^ dec_pk;
```

These four wires are the round logic itself. They are combinational: at every moment they
show what the next round *would* produce from the current contents of `state`, `rk` and
`round`.

| Wire | Value | Used by |
|---|---|---|
| `enc_nk` | the next round key, $k_{\text{round}}$ from $k_{\text{round}-1}$ | encryption and the key expansion before decryption |
| `enc_sr` | ShiftRows(SubBytes(state)) | encryption |
| `dec_pk` | the previous round key, $k_{\text{round}-1}$ from $k_{\text{round}}$ | decryption |
| `dec_t` | InvSubBytes(InvShiftRows(state)) ⊕ previous round key | decryption |

MixColumns is not part of `enc_sr` because the last round skips it; the clocked block decides
whether to apply it. The same applies to InvMixColumns and `dec_t`. Note also that the round
key is XOR-ed into `dec_t` *before* InvMixColumns, as the decryption equations require
([section 1.16](01-aes-math.md#116-putting-it-together-encryption-and-decryption)).

```verilog
    // Outside S_IDLE the round counter must be 1..10; 0 and 11..15 are never produced.
    wire round_bad = (fsm != S_IDLE) && ((round == 4'd0) || (round > 4'd10));
```

`round` is 4 bits wide and can hold 0 to 15, but the state machine only ever writes 1 to 10
while an operation is running. The values 0 and 11 to 15 are *unspecified states* of the
counter. If one of them appears, something has gone wrong (a bit flip, a glitch on the clock),
and `round_bad` reports it. In `S_IDLE` the counter is not used, so it is not checked there.

All four round wires are computed in every cycle, even when unused. The state machine only chooses
which results to store. This is typical hardware design: computing something you do not need
costs nothing extra in time, because it happens in parallel.

---

## 3.9 The clocked block: the state machine

```verilog
    always @(posedge clk) begin
        done  <= 1'b0;
        fault <= 1'b0;
```

Everything inside this block happens at the rising edge of the clock.

`done <= 1'b0;` and `fault <= 1'b0;` are defaults. Because the last assignment wins, each is 0
on every edge *unless* a later line in the same edge sets it to 1. This is how a clean
one-cycle pulse is produced without any extra logic to turn it off again.

```verilog
        if (!rst_n || clear) begin
            fsm   <= S_IDLE;
            busy  <= 1'b0;
            round <= 4'd0;
            state <= 128'h0;
            rk    <= 128'h0;
            din_q <= 128'h0;
        end else begin
```

If reset is active (`rst_n` is 0, so `!rst_n` is 1) **or** zeroize is requested, every
register returns to its initial value on this edge. Clearing `state`, `rk` and `din_q` matters
for security: these three registers can contain the key, round keys or data, and after a
zeroize none of it may remain.

```verilog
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
```

The second branch handles every state the specification never defines: a round counter
outside 1 to 10, or an `fsm` value above `S_DEC` (5, 6 or 7). The course's first week shows
what happens when such states are left to chance: the circuit still has to go *somewhere*, and
where it goes can become a backdoor. Here the answer is fixed and safe:

- all internal data is wiped, exactly as for `clear`;
- `busy` is lowered and `done` is **not** raised, so no result is released;
- `fault` is raised for one cycle, so `hsm_top` learns about it immediately and zeroizes the
  whole device (see [4.10](04-hsm-top.md#410-the-command-state-machine)).

An earlier version only sent an illegal `fsm` back to `S_IDLE` and left `busy` high with no
`done`, which made `hsm_top` wait forever.

```verilog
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
```

`case (fsm)` selects the branch for the current state.

In `S_IDLE` the core waits. When `start` is 1:

- `busy <= 1'b1;` signals that work has begun.
- `rk <= key;` loads the cipher key as round key $k_0$.
- `round <= 4'd1;` prepares round 1.
- For **encryption**, `state <= din ^ key;` performs the initial AddRoundKey with $k_0$ in this
  same cycle, and the core moves to `S_ENC`.
- For **decryption**, the ciphertext is saved in `din_q` and the core moves to `S_KEXP` to
  expand the key first.

If `start` is 0, no assignment happens and every register keeps its value.

```verilog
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
```

One encryption round per cycle.

- The first statement stores the result of the round in `state`. In rounds 1 to 9 it is
  MixColumns(ShiftRows(SubBytes(state))) ⊕ $k_{\text{round}}$; in round 10, MixColumns is
  skipped. `enc_nk` is the round key for the current round, computed from `rk` in the same
  cycle.
- `rk <= enc_nk;` stores that round key so that the next cycle can derive the one after it.
- In round 10 the operation ends: back to `S_IDLE`, `busy` off, `done` on for one cycle.
  `rk <= 128'h0;` comes *after* `rk <= enc_nk;` and, by the last-assignment rule, wins: the
  final round key is erased rather than left in the flip-flops.
- Otherwise the round counter increases.

```verilog
            S_KEXP: begin
                rk <= enc_nk;
                if (round == 4'd10) fsm <= S_DINIT;
                else                round <= round + 4'd1;
            end
```

Key expansion before decryption. Each cycle replaces `rk` with the next round key while
`state` is left untouched. After the cycle with `round == 10`, `rk` holds $k_{10}$, and the
core moves on. `round` is left at 10.

```verilog
            S_DINIT: begin
                state <= din_q ^ rk;
                din_q <= 128'h0;
                round <= 4'd10;
                fsm   <= S_DEC;
            end
```

The initial AddRoundKey of decryption: ciphertext ⊕ $k_{10}$. The saved ciphertext is no
longer needed and is wiped. `round <= 4'd10` is written explicitly so the state does not
depend on what `S_KEXP` left behind.

```verilog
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
```

One decryption round per cycle, counting down.

- `dec_t` is InvSubBytes(InvShiftRows(state)) ⊕ $k_{\text{round}-1}$. For rounds 10 to 2 the
  result also passes through InvMixColumns; at `round == 1` the round key applied is $k_0$ and
  InvMixColumns is skipped, matching the last line of the decryption equations.
- `rk <= dec_pk;` steps the round key one back.
- At round 1 the operation ends exactly like encryption, including erasing `rk`.

```verilog
            default: fsm <= S_IDLE;   // unreachable: illegal values are handled above
            endcase
        end
    end

endmodule
```

Illegal `fsm` values never reach the `case`, because the branch above catches them first. The
`default` is still written so that the `case` is complete; a `case` without a `default` is a
common source of unintended latches and of "don't care" freedom for the synthesis tool.

---

## 3.10 Cycle-by-cycle timelines

**Encryption.** Edge 0 is the clock edge at which `start` is seen.

| Edge | State before | What is stored | `round` after |
|---|---|---|---|
| 0 | `S_IDLE` | `state = din ⊕ k0`, `rk = k0` | 1 |
| 1 | `S_ENC` | round 1 with `k1` | 2 |
| 2–9 | `S_ENC` | rounds 2–9 | 3–10 |
| 10 | `S_ENC` | round 10 with `k10` (no MixColumns), `done = 1`, `rk = 0` | 0 |

The ciphertext appears on `dout` 10 cycles after `start` was seen.

**Decryption.**

| Edge | State before | What is stored |
|---|---|---|
| 0 | `S_IDLE` | `rk = k0`, `din_q = din` |
| 1–10 | `S_KEXP` | `rk = k1` … `k10` |
| 11 | `S_DINIT` | `state = din_q ⊕ k10` |
| 12–20 | `S_DEC` | rounds with `k9` … `k1`, each followed by InvMixColumns |
| 21 | `S_DEC` | last round with `k0`, `done = 1`, `rk = 0` |

The plaintext appears 21 cycles after `start` was seen.

The `LAB_CYCLES` register in `hsm_top.v` reports 11 and 22, one more than these numbers,
because the top module needs one cycle to issue `start` after the command is written.

You can watch these values yourself by temporarily adding
`$display("round %0d: %h", round, state);` inside `S_ENC` and running the simulation; the
printed states for the FIPS-197 example match the round-by-round table in Appendix C.1 of the
standard.

---

## 3.11 Security notes

The core already does a few things right:

- Inputs are copied at `start`, so the caller cannot change data in the middle of an
  operation.
- `rk` is erased at the end of every operation, and `din_q` as soon as it has been used.
- `clear` wipes every internal register in one cycle.
- Unspecified states (`fsm` 5–7, `round` 0 or 11–15 during an operation) wipe the core,
  release nothing and raise `fault`. The synthesis attribute keeps this logic in the
  bitstream.

And it is deliberately weak in others, because later weeks need a target:

- **Data-dependent power.** In every round the `state` register is overwritten. The power
  drawn depends on how many bits change, which depends on the data and the key. This is what
  correlation power analysis exploits (week 4).
- **No fault detection for legal-looking faults.** A glitch can make a round compute a wrong
  value, or make the round counter jump from one *legal* value to another (for example from 2
  to 9). Such faults are not illegal states, so they are not detected, and a wrong or
  reduced-round ciphertext is released. Differential fault analysis uses such ciphertexts to
  recover the key (week 3).

Both weaknesses will be demonstrated and then fixed, with the cost of each fix measured
against the baseline numbers of this version.
