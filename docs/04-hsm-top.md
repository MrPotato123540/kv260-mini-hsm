# 4. `hw/rtl/hsm_top.v`: registers, bus interface and command state machine

**What it does:** turns the AES engine into a device that the ARM processor can use. It
implements an AXI4-Lite slave (so the processor sees a set of 32-bit registers), decodes
commands, enforces the security rules (key slots are never readable, zeroize cannot be undone
by software), and drives `aes_core`.

**Where it sits:** it is the top module of the PL design. In Vivado it is connected to the
processor's `M_AXI_HPM0_FPD` port through a SmartConnect.

This file uses a few Verilog features that `aes_core.v` does not; they are introduced in
section 4.2. The basic language concepts are in
[3.1 Verilog in ten minutes](03-aes-core.md#31-verilog-in-ten-minutes).

**Contents**

- [4.1 Overview](#41-overview)
- [4.2 New Verilog features in this file](#42-new-verilog-features-in-this-file)
- [4.3 AXI4-Lite in detail](#43-axi4-lite-in-detail)
- [4.4 Header, parameters and ports](#44-header-parameters-and-ports)
- [4.5 Constants](#45-constants)
- [4.6 The write channel](#46-the-write-channel)
- [4.7 Byte strobes: `apply_strb`](#47-byte-strobes-apply_strb)
- [4.8 Registers and the AES instance](#48-registers-and-the-aes-instance)
- [4.9 Decode wires and `set_error`](#49-decode-wires-and-set_error)
- [4.10 The command state machine](#410-the-command-state-machine)
- [4.11 The read channel](#411-the-read-channel)
- [4.12 The measurement trigger](#412-the-measurement-trigger)
- [4.13 Security properties and how the code enforces them](#413-security-properties-and-how-the-code-enforces-them)

---

## 4.1 Overview

From the processor's point of view the HSM is a 256-byte window of 32-bit registers. Inside,
four pieces of hardware run in parallel:

```
            AXI4-Lite from the processor
                │                    ▲
   write address/data           read address/data
                ▼                    │
      ┌──────────────────┐   ┌──────────────────┐
      │  write channel   │   │   read channel   │
      │ (4.6)            │   │ (4.11)  rd_mux   │
      └────────┬─────────┘   └────────▲─────────┘
               │ wr_en, wr_addr,      │ registers
               │ wr_data, wr_strb     │
               ▼                      │
      ┌──────────────────────────────────────────┐
      │ registers + command state machine (4.10) │
      └────────┬───────────────────▲─────────────┘
               │ start, key, din   │ done, dout
               ▼                   │
             ┌──────────────────────┐
             │       aes_core       │
             └──────────────────────┘
```

1. The **write channel** receives write transactions from the bus and turns each one into a
   single internal pulse, `wr_en`, together with the address, data and byte mask.
2. The **register block and command state machine** react to those pulses: they store input
   data, execute commands, track the device state and report status.
3. The **AES core** performs the actual encryption or decryption.
4. The **read channel** answers read transactions by selecting the requested register.

The device has three active states in week 1:

| State | Value | Meaning |
|---|---|---|
| `ST_READY` | 2 | Idle, accepts commands |
| `ST_BUSY` | 3 | AES is running |
| `ST_ZEROIZED` | 4 | All keys erased; every command is rejected until hardware reset |

`ST_RESET` (0) and `ST_LOCKED` (1) are defined for later: in week 2 the device will start in
`ST_LOCKED` and stay there until it is unlocked by the metering protocol.

---

## 4.2 New Verilog features in this file

**`parameter`.** A module-level constant that can be changed when the module is used, without
editing the file. In Vivado's block design, parameters appear as settings of the block. Here
they select the key and whether the lab helpers are included.

**Module instance.** `aes_core u_aes ( ... );` places a copy of the `aes_core` module inside
this one and names it `u_aes`. The syntax `.port(signal)` connects each port of the inner
module to a signal of this module by name.

**`task`.** Like a function, but it returns no value; instead it can assign to registers of
the surrounding module. `set_error` is a task that sets three status registers at once.

**`always @(*)`.** A combinational block: it re-evaluates whenever any signal it reads
changes, and produces no flip-flops. The `*` means "every signal read inside". It is used here
for the read multiplexer.

**`generate`.** Chooses, at build time, which hardware to create. It works like `#if` in C:
the branch not taken does not exist on the chip at all.

**Ascending part-select.** `x[8*b +: 8]` selects 8 bits counting *up* from bit `8*b`: for
`b = 0` that is `[7:0]`, for `b = 1` it is `[15:8]`.

---

## 4.3 AXI4-Lite in detail

**AXI4-Lite** is a bus protocol defined by ARM for simple register access. It is the reduced
version of AXI4: one 32-bit transfer at a time, no bursts.

It has five independent channels:

| Channel | Direction | Signals here | Carries |
|---|---|---|---|
| Write address (AW) | processor → HSM | `awaddr`, `awvalid`, `awready` | where to write |
| Write data (W) | processor → HSM | `wdata`, `wstrb`, `wvalid`, `wready` | what to write, and which bytes |
| Write response (B) | HSM → processor | `bresp`, `bvalid`, `bready` | "write finished", with a status |
| Read address (AR) | processor → HSM | `araddr`, `arvalid`, `arready` | where to read |
| Read data (R) | HSM → processor | `rdata`, `rresp`, `rvalid`, `rready` | the value read, with a status |

**The handshake.** Every channel uses the same rule. The side that sends information drives a
`VALID` signal; the side that receives drives a `READY` signal. **A transfer happens on a
clock edge where both `VALID` and `READY` are 1.** Until then the sender must keep `VALID`
high and its data stable. The receiver is allowed to wait for `VALID` before raising `READY`,
and this design always does.

A complete write is three transfers: one on AW, one on W (in any order, or at the same time),
then one on B once the slave has finished. A complete read is two transfers: AR, then R.

**Response codes.** `bresp` and `rresp` are 2-bit status codes. `2'b00` means OKAY. This
design always answers OKAY; an access to an undefined address simply has no effect (write) or
returns zero (read).

---

## 4.4 Header, parameters and ports

```verilog
// Mini HSM top level: AXI4-Lite register block + command FSM around aes_core.
//
// Register map (byte offsets, 32-bit access):
//   0x00 ID          R    0x48534D01 ("HSM", version 1)
//   ...
//   0x80 LAB_CYCLES  R    cycles of last command (LAB_BUILD=1 only)
//
// Key slots are never readable over AXI. ZEROIZED is left only by hardware reset.
`timescale 1ns / 1ps
```

The comment repeats the register map so that the file can be understood on its own; the full
table is in [the README](../README.md) and in `sw/hsm.h`. The last line states the two security
rules the rest of the file enforces.

```verilog
module hsm_top #(
    parameter [127:0] KEY0      = 128'h000102030405060708090a0b0c0d0e0f, // fixed key for week 1
    parameter         LAB_BUILD = 1                                      // 1: measurement helpers, 0: production
)(
```

- `#( ... )` introduces the parameter list.
- `KEY0` is the 128-bit key for slot 0. Its default is the FIPS-197 test key, so the official
  test vector can be checked. In week 6 it will be replaced by a key derived from a PUF.
- `LAB_BUILD` selects between the laboratory build (1), which contains measurement helpers for
  the attack weeks, and the production build (0), which does not.

```verilog
    input  wire        s_axi_aclk,
    input  wire        s_axi_aresetn,
    input  wire [7:0]  s_axi_awaddr,
    input  wire        s_axi_awvalid,
    output reg         s_axi_awready,
    input  wire [31:0] s_axi_wdata,
    input  wire [3:0]  s_axi_wstrb,
    input  wire        s_axi_wvalid,
    output reg         s_axi_wready,
    output reg  [1:0]  s_axi_bresp,
    output reg         s_axi_bvalid,
    input  wire        s_axi_bready,
    input  wire [7:0]  s_axi_araddr,
    input  wire        s_axi_arvalid,
    output reg         s_axi_arready,
    output reg  [31:0] s_axi_rdata,
    output reg  [1:0]  s_axi_rresp,
    output reg         s_axi_rvalid,
    input  wire        s_axi_rready,
    output wire        lab_trigger     // high while AES runs (LAB_BUILD=1 only)
);
```

- All bus ports start with `s_axi_` ("slave AXI"). Vivado recognises this naming convention and
  automatically groups the ports into one AXI4-Lite interface in the block design.
- `s_axi_aclk` is the bus clock and `s_axi_aresetn` the active-low bus reset. The whole module
  runs on this one clock.
- The addresses are 8 bits wide: the register window is 256 bytes, which covers everything up
  to `0x80` with room to grow. Vivado assigns a 4 KB window; the upper address bits are simply
  not connected, so the 256 bytes repeat within it.
- Signals driven by this module (`*ready`, `bresp`, `bvalid`, `rdata`, `rresp`, `rvalid`) are
  `output reg` because they are assigned in clocked blocks.
- `lab_trigger` is the measurement trigger described in section 4.12.

```verilog
    wire clk   = s_axi_aclk;
    wire rst_n = s_axi_aresetn;
```

Short aliases. A `wire` declared with a value is shorthand for a wire plus an `assign`.

---

## 4.5 Constants

```verilog
    localparam [31:0] HSM_ID = 32'h48534D01;
```

The identification value read at offset `0x00`. The bytes `48 53 4D` are the ASCII codes of
`H`, `S`, `M`, and `01` is the version. Software reads this first to confirm that it is talking
to the right device and that a bitstream is loaded.

```verilog
    localparam [7:0] CMD_GET_INFO = 8'h01, CMD_ENCRYPT = 8'h02, CMD_DECRYPT = 8'h03,
                     CMD_ZEROIZE  = 8'hFF;

    localparam [7:0] ERR_NONE       = 8'h00,
                     ERR_UNKNOWN    = 8'h01,
                     ERR_BUSY       = 8'h02,
                     ERR_SLOT_EMPTY = 8'h03,
                     ERR_ZEROIZED   = 8'h04,
                     ERR_NOT_IMPL   = 8'h05;

    localparam [3:0] ST_RESET = 4'd0, ST_LOCKED = 4'd1, ST_READY = 4'd2,
                     ST_BUSY  = 4'd3, ST_ZEROIZED = 4'd4;
```

Names for the command opcodes, error codes and device states. The same values appear in
`sw/hsm.h`; the two files must always match. States are 4 bits wide because they are reported
in a 4-bit field of the `STATUS` register.

---

## 4.6 The write channel

```verilog
    reg  [7:0]  aw_addr_q;
    reg         aw_have, w_have;
    reg  [31:0] w_data_q;
    reg  [3:0]  w_strb_q;
    reg         wr_en;
    reg  [7:0]  wr_addr;
    reg  [31:0] wr_data;
    reg  [3:0]  wr_strb;
```

- `aw_addr_q`, `w_data_q`, `w_strb_q` hold the captured address, data and byte mask (`_q` is a
  common suffix for "registered copy").
- `aw_have` and `w_have` record whether the address and the data have been captured yet.
- `wr_en`, `wr_addr`, `wr_data`, `wr_strb` form the clean internal interface: when `wr_en` is
  1 for one cycle, the other three describe one complete write.

The point of this block is to hide the protocol from the rest of the design. The command
state machine never deals with handshakes; it just sees "a write to address A with data D
happened".

```verilog
    always @(posedge clk) begin
        wr_en <= 1'b0;
        if (!rst_n) begin
            s_axi_awready <= 1'b0; s_axi_wready <= 1'b0;
            s_axi_bvalid  <= 1'b0; s_axi_bresp  <= 2'b00;
            aw_have <= 1'b0; w_have <= 1'b0;
            aw_addr_q <= 8'h0; w_data_q <= 32'h0; w_strb_q <= 4'h0;
            wr_addr <= 8'h0; wr_data <= 32'h0; wr_strb <= 4'h0;
        end else begin
            s_axi_awready <= 1'b0;
            s_axi_wready  <= 1'b0;
```

- `wr_en <= 1'b0;`, `s_axi_awready <= 1'b0;` and `s_axi_wready <= 1'b0;` are defaults. Each of
  these signals is 0 unless a later line sets it in the same edge, so each becomes a pulse that
  lasts exactly one cycle.
- On reset everything returns to zero, including `bvalid`, so no stale response is pending.

```verilog
            if (s_axi_awvalid && !aw_have && !s_axi_awready && !s_axi_bvalid) begin
                s_axi_awready <= 1'b1;
                aw_addr_q     <= s_axi_awaddr;
                aw_have       <= 1'b1;
            end
```

Accept a write address. Each of the four conditions has a reason:

| Condition | Reason |
|---|---|
| `s_axi_awvalid` | the processor is offering an address |
| `!aw_have` | we have not already captured an address for the current write |
| `!s_axi_awready` | we did not raise `awready` on the previous edge; without this, the same address could be accepted twice while the processor is still lowering `awvalid` |
| `!s_axi_bvalid` | the previous write's response has been collected; this keeps writes strictly one at a time |

When all hold, `awready` goes high for one cycle (completing the AW handshake), the address is
stored, and `aw_have` remembers it.

```verilog
            if (s_axi_wvalid && !w_have && !s_axi_wready && !s_axi_bvalid) begin
                s_axi_wready <= 1'b1;
                w_data_q     <= s_axi_wdata;
                w_strb_q     <= s_axi_wstrb;
                w_have       <= 1'b1;
            end
```

The same logic for the write data and byte mask. The two blocks are independent, so address
and data can arrive in either order or together, as the protocol allows.

```verilog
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
```

Once both halves are present: publish the write to the rest of the design (`wr_en` and its
companions), forget the captured halves so the next write can start, and raise `bvalid` with
response OKAY to tell the processor the write is complete.

```verilog
            if (s_axi_bvalid && s_axi_bready)
                s_axi_bvalid <= 1'b0;
        end
    end
```

When the processor accepts the response (`bready`), the B handshake is complete and `bvalid`
is lowered. Only now can a new address or data word be accepted, because of the
`!s_axi_bvalid` conditions above.

**A write, edge by edge.** Suppose the processor raises `awvalid` and `wvalid` together just
after edge 0:

| Edge | What happens |
|---|---|
| 1 | Address and data captured; `awready`, `wready`, `aw_have`, `w_have` become 1 |
| 2 | Both halves present: `wr_en` and `bvalid` become 1; `aw_have`, `w_have` cleared |
| 3 | `wr_en` is seen by the command state machine, which acts on the write |
| 3 or later | Processor has `bready` high: `bvalid` drops; the next write may begin |

---

## 4.7 Byte strobes: `apply_strb`

```verilog
    function automatic [31:0] apply_strb;
        input [31:0] old; input [31:0] new_v; input [3:0] strb;
        integer b;
        begin
            for (b = 0; b < 4; b = b + 1)
                apply_strb[8*b +: 8] = strb[b] ? new_v[8*b +: 8] : old[8*b +: 8];
        end
    endfunction
```

A 32-bit write may update only some of the four bytes. The processor says which ones with
`wstrb`: bit 0 for bits `[7:0]`, bit 1 for `[15:8]`, bit 2 for `[23:16]`, bit 3 for `[31:24]`.
A C program writing a single `uint8_t` to the register window, for example, produces a write
with only one strobe bit set.

The function builds the new register value byte by byte: where the strobe bit is 1 it takes
the byte from the new data, otherwise it keeps the old byte. The `DIN` registers use it, so
partial writes behave as the protocol requires.

---

## 4.8 Registers and the AES instance

```verilog
    reg  [3:0]   hsm_state;
    reg          st_done, st_err;
    reg  [7:0]   err_code;
    reg  [2:0]   slot;
    reg  [127:0] din;
    reg  [127:0] dout;
    reg  [7:0]   key_valid;
    reg  [31:0]  cycle_cnt, last_cycles;
```

| Register | Purpose |
|---|---|
| `hsm_state` | the device state (`ST_READY`, `ST_BUSY`, `ST_ZEROIZED`) |
| `st_done` | the DONE bit of `STATUS`: the last command has finished |
| `st_err` | the ERR bit of `STATUS`: the last command failed |
| `err_code` | why it failed (`ERRCODE` register) |
| `slot` | the selected key slot, 0 to 7 |
| `din` | the 128-bit input block (`DIN0`–`DIN3`) |
| `dout` | the 128-bit output block (`DOUT0`–`DOUT3`) |
| `key_valid` | one bit per slot: 1 if that slot holds a key |
| `cycle_cnt` | counts cycles while busy |
| `last_cycles` | the count of the last finished command (`LAB_CYCLES`) |

DONE and ERR are *sticky*: they stay set after a command finishes, so software can poll for
them at its own pace, and they are cleared when the next command is written.

```verilog
    reg          aes_start, aes_decrypt, aes_clear;
    reg  [127:0] aes_key;
    wire         aes_busy, aes_done;
    wire [127:0] aes_dout;

    aes_core u_aes (
        .clk(clk), .rst_n(rst_n), .clear(aes_clear),
        .start(aes_start), .decrypt(aes_decrypt),
        .key(aes_key), .din(din),
        .busy(aes_busy), .done(aes_done), .dout(aes_dout)
    );
```

The signals going *into* the core are `reg`s driven by the command state machine; the signals
coming *out* of it are `wire`s. The core's `din` is connected directly to the `din` register,
so the block written by software is exactly what the core reads at `start`.

`aes_key` is a separate register holding the key only while an operation is being started; it
is cleared as soon as the operation completes, so the key does not sit in an extra register
any longer than necessary.

---

## 4.9 Decode wires and `set_error`

```verilog
    // Only slot 0 exists in week 1
    wire [127:0] slot_key = (slot == 3'd0) ? KEY0 : 128'h0;
```

A multiplexer that produces the key of the selected slot. In week 1 only slot 0 has a key;
the other slots return zero, but they are never used, because their `key_valid` bits are 0.
In week 6, slots 1 to 7 will be filled with `UNWRAP` and slot 0 will come from the PUF.

```verilog
    wire is_cmd_write  = wr_en && (wr_addr == 8'h04);
    wire is_ctrl_write = wr_en && (wr_addr == 8'h40);
    wire zeroize_req   = (is_cmd_write  && wr_data[7:0] == CMD_ZEROIZE) ||
                         (is_ctrl_write && wr_strb[0]   && wr_data[1]);
    wire soft_reset    =  is_ctrl_write && wr_strb[0]   && wr_data[0];
```

- `is_cmd_write` is 1 in the cycle a write to `CMD` (`0x04`) arrives.
- `is_ctrl_write` is 1 in the cycle a write to `CTRL` (`0x40`) arrives.
- `zeroize_req` is 1 if either `0xFF` is written to `CMD` or bit 1 of `CTRL` is written as 1.
  Two paths lead to the same action; `CTRL` is useful because it works regardless of the
  current command state.
- `soft_reset` is 1 if bit 0 of `CTRL` is written as 1.
- `wr_strb[0]` checks that the byte containing bits 0 and 1 was actually written; otherwise
  those bits in `wr_data` are not meaningful.

```verilog
    task automatic set_error;
        input [7:0] code;
        begin
            st_err   <= 1'b1;
            st_done  <= 1'b1;
            err_code <= code;
        end
    endtask
```

Reports a failed command. DONE is also set, because software waits for DONE first and then
looks at ERR. Without DONE, a failed command would look like one that never finishes.

---

## 4.10 The command state machine

```verilog
    always @(posedge clk) begin
        aes_start <= 1'b0;
        aes_clear <= 1'b0;
```

Defaults: `aes_start` and `aes_clear` are one-cycle pulses.

```verilog
        if (!rst_n) begin
            hsm_state   <= ST_READY;      // becomes ST_LOCKED in week 2
            st_done     <= 1'b0;
            st_err      <= 1'b0;
            err_code    <= ERR_NONE;
            slot        <= 3'd0;
            din         <= 128'h0;
            dout        <= 128'h0;
            key_valid   <= 8'b0000_0001;
            aes_decrypt <= 1'b0;
            aes_key     <= 128'h0;
            cycle_cnt   <= 32'h0;
            last_cycles <= 32'h0;
        end else begin
```

Hardware reset brings the device to `ST_READY` with only slot 0 valid. The underscores in
`8'b0000_0001` are only for readability; Verilog ignores them. This is also the **only** way
out of `ST_ZEROIZED`: `key_valid` gets its initial value back here and nowhere else.

```verilog
            if (hsm_state == ST_BUSY) cycle_cnt <= cycle_cnt + 32'd1;
```

Counts the cycles spent in `ST_BUSY`. The value is saved when the operation completes and is
readable as `LAB_CYCLES`.

```verilog
            if (wr_en) case (wr_addr)
                8'h10: if (wr_strb[0]) slot <= wr_data[2:0];
                8'h20: din[127:96] <= apply_strb(din[127:96], wr_data, wr_strb);
                8'h24: din[95:64]  <= apply_strb(din[95:64],  wr_data, wr_strb);
                8'h28: din[63:32]  <= apply_strb(din[63:32],  wr_data, wr_strb);
                8'h2C: din[31:0]   <= apply_strb(din[31:0],   wr_data, wr_strb);
                default: ;
            endcase
```

Plain data registers. A write to `SLOT` stores the low three bits. A write to `DIN0`–`DIN3`
updates the matching quarter of `din`; `DIN0` is the most significant word, which is where
byte 0 of the block lives. `default: ;` does nothing for other addresses (the commands are
handled below).

```verilog
            // Handled outside the priority chain so a completion is never lost
            // when a command write arrives in the same cycle. Writes below win.
            if (hsm_state == ST_BUSY && aes_done) begin
                dout        <= aes_dout;
                aes_key     <= 128'h0;
                last_cycles <= cycle_cnt;
                st_done     <= 1'b1;
                hsm_state   <= ST_READY;
            end
```

**Completion.** When the core signals `done` while the device is busy, the result is copied
to `dout`, the key copy is erased, the cycle count is saved, DONE is set and the device returns
to `ST_READY`.

This `if` is deliberately **not** part of the `if / else if` chain that follows. `aes_done` is
high for exactly one cycle. If this check were one of the `else if` branches, then in a cycle
where a command write *and* `aes_done` happened together, only the command branch would run,
the completion would be missed, and the device would stay in `ST_BUSY` forever. As a separate
`if`, it always runs. If a branch below also assigns to the same registers in the same cycle,
that branch wins, because it comes later in the block. That is exactly the right outcome: a
zeroize in the same cycle must override the completion and discard the result.

```verilog
            // Priority 1: zeroize, even while busy
            if (zeroize_req) begin
                hsm_state <= ST_ZEROIZED;
                key_valid <= 8'h00;
                aes_clear <= 1'b1;
                aes_key   <= 128'h0;
                din       <= 128'h0;
                dout      <= 128'h0;
                st_done   <= 1'b1;
                st_err    <= 1'b0;
                err_code  <= ERR_NONE;
            end
```

**Zeroize** has the highest priority and is accepted in every state, including `ST_BUSY`. In
an emergency the device must not wait for its current job.

- `key_valid <= 8'h00;` marks every slot empty.
- `aes_clear <= 1'b1;` wipes the core's internal state and round key on the next edge, which
  also aborts any running operation.
- `aes_key`, `din` and `dout` are cleared, so neither the key nor any data or partial result
  remains in this module.
- DONE is set without ERR: the zeroize command itself succeeded.

```verilog
            // Priority 2: soft reset (does not leave ZEROIZED)
            else if (soft_reset) begin
                if (hsm_state == ST_BUSY) aes_clear <= 1'b1;
                if (hsm_state != ST_ZEROIZED) hsm_state <= ST_READY;
                st_done  <= 1'b0;
                st_err   <= 1'b0;
                err_code <= ERR_NONE;
                din      <= 128'h0;
                dout     <= 128'h0;
                aes_key  <= 128'h0;
            end
```

**Soft reset** clears the flags and the data registers and aborts a running operation. The
important line is `if (hsm_state != ST_ZEROIZED) hsm_state <= ST_READY;`: a soft reset never
leaves `ST_ZEROIZED`, and `key_valid` is not touched at all. Software is untrusted in this
design; if a single register write could undo a zeroize, zeroize would be worthless.

```verilog
            // Priority 3: command
            else if (is_cmd_write) begin
                st_done  <= 1'b0;
                st_err   <= 1'b0;
                err_code <= ERR_NONE;
                if (hsm_state == ST_ZEROIZED)
                    set_error(ERR_ZEROIZED);
                else if (hsm_state == ST_BUSY)
                    set_error(ERR_BUSY);
                else case (wr_data[7:0])
```

**A command.** The three lines at the top clear the flags of the previous command. If a branch
below calls `set_error` or sets `st_done`, that later assignment wins. Then:

- In `ST_ZEROIZED`, every command (including `GET_INFO`) is rejected.
- In `ST_BUSY`, the command is rejected with `ERR_BUSY`. The running operation is not
  disturbed; it completes normally.
- Otherwise the opcode in the low byte of the written value is decoded.

```verilog
                    CMD_GET_INFO: begin
                        dout    <= {HSM_ID,
                                    (LAB_BUILD ? 32'h8000_0000 : 32'h0) | 32'h0000_0003, // bit0 ENC, bit1 DEC, bit31 LAB
                                    {24'h0, key_valid},
                                    32'h0};
                        st_done <= 1'b1;
                    end
```

`GET_INFO` fills the four output words in one cycle:

| Word | Content |
|---|---|
| `DOUT0` | `HSM_ID` |
| `DOUT1` | feature bits: bit 0 = encrypt, bit 1 = decrypt, bit 31 = lab build |
| `DOUT2` | `key_valid`, the mask of filled slots |
| `DOUT3` | 0, reserved |

`|` is bitwise OR, used to combine the feature bits. It completes immediately, so DONE is set
in the same cycle.

```verilog
                    CMD_ENCRYPT, CMD_DECRYPT: begin
                        if (!key_valid[slot])
                            set_error(ERR_SLOT_EMPTY);
                        else begin
                            aes_key     <= slot_key;
                            aes_decrypt <= (wr_data[7:0] == CMD_DECRYPT);
                            aes_start   <= 1'b1;
                            cycle_cnt   <= 32'h0;
                            hsm_state   <= ST_BUSY;
                        end
                    end
```

`ENCRYPT` and `DECRYPT` share one branch (a `case` item may list several values).

- `key_valid[slot]` selects the bit of the chosen slot; if it is 0, the command fails.
- Otherwise the key, the direction and the `start` pulse are all set on the same edge. On the
  next edge the core sees `start = 1` together with the correct key and direction, and copies
  them. `din` was already written by software before the command.
- The cycle counter is reset and the device enters `ST_BUSY`.

```verilog
                    8'h10, 8'h20, 8'h30, 8'h31, 8'h32, 8'h40, 8'h41:   // planned for later weeks
                        set_error(ERR_NOT_IMPL);
                    default:
                        set_error(ERR_UNKNOWN);
                endcase
            end
        end
    end
```

Opcodes reserved for later weeks (`UNLOCK`, `SIGN`, `GET_RANDOM`, `ENROLL`, `AUTH`, `WRAP`,
`UNWRAP`) report `ERR_NOT_IMPL`, so software can tell "not yet" from "never". Everything else
reports `ERR_UNKNOWN`.

**The priority order at a glance.** In any single cycle, if several things happen at once,
the later item wins wherever they touch the same register:

1. completion of a running operation
2. zeroize
3. soft reset
4. command

Zeroize, soft reset and command are mutually exclusive (`if / else if`), and each of them
overrides the completion step where they overlap.

---

## 4.11 The read channel

```verilog
    reg [31:0] rd_mux;
    always @(*) begin
        case (s_axi_araddr)
            8'h00: rd_mux = HSM_ID;
            8'h08: rd_mux = {24'h0, hsm_state, 1'b0, st_err, st_done, (hsm_state == ST_BUSY)};
            8'h0C: rd_mux = {24'h0, err_code};
            8'h10: rd_mux = {29'h0, slot};
            8'h20: rd_mux = din[127:96];
            8'h24: rd_mux = din[95:64];
            8'h28: rd_mux = din[63:32];
            8'h2C: rd_mux = din[31:0];
            8'h30: rd_mux = dout[127:96];
            8'h34: rd_mux = dout[95:64];
            8'h38: rd_mux = dout[63:32];
            8'h3C: rd_mux = dout[31:0];
            8'h80: rd_mux = LAB_BUILD ? last_cycles : 32'h0;
            default: rd_mux = 32'h0;
        endcase
    end
```

`rd_mux` is a **multiplexer**: a switch that connects one of many inputs to its output,
chosen by the read address. Because the block is `always @(*)`, it is pure combinational logic
and uses `=`, not `<=`.

The `STATUS` word is assembled from right (bit 0) to left:

| Bits | Content |
|---|---|
| 0 | BUSY, computed directly from the state |
| 1 | DONE |
| 2 | ERR |
| 3 | 0, reserved |
| 7:4 | `hsm_state` |
| 31:8 | 0 |

What is **not** in this list is just as important as what is:

- There is no address that returns `KEY0`, `slot_key`, `aes_key` or anything inside the core.
  The key has no path to the bus. This is the central security property of the design.
- `CMD` (`0x04`) and `CTRL` (`0x40`) are write-only and read as zero through `default`.
- In the production build, `LAB_CYCLES` reads as zero, and the synthesis tool removes the
  counter logic entirely because nothing uses it.

```verilog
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
```

The read side needs no "have" flags, because a read has only one incoming channel.

- When the processor offers an address (`arvalid`), no address was accepted on the previous
  edge (`!arready`), and no previous read data is still waiting (`!rvalid`): accept the address
  with a one-cycle `arready`, capture the multiplexer output into `rdata`, and raise `rvalid`.
- When the processor accepts the data (`rready`), lower `rvalid`.

Capturing `rd_mux` into the `rdata` register, rather than wiring it directly, keeps `rdata`
stable for as long as `rvalid` is high, as the protocol requires, even if the underlying
register changes in the meantime.

---

## 4.12 The measurement trigger

```verilog
    generate
        if (LAB_BUILD) begin : g_lab
            assign lab_trigger = aes_busy;
        end else begin : g_prod
            assign lab_trigger = 1'b0;
        end
    endgenerate

endmodule
```

In the lab build, `lab_trigger` follows the core's `busy` signal: it is high for exactly the 10
(or 21) cycles of an operation. In week 4 this signal will start the on-chip power sensor, so
that every recorded trace starts at the same point of the AES computation. Aligned traces are
what make power analysis practical.

In the production build the output is tied to zero. Because `generate` is resolved at build
time, the connection does not exist on the chip. Debug and test signals that are forgotten in a
shipped product are a well-known way into real devices; keeping them out of the production
build by construction avoids that mistake.

`: g_lab` and `: g_prod` are block names. Verilog-2001 requires named blocks inside
`generate`.

---

## 4.13 Security properties and how the code enforces them

| Property | Where it is enforced |
|---|---|
| The key is never readable over the bus | `rd_mux` has no key source |
| Key copies do not linger | `aes_key` cleared on completion, zeroize and soft reset; the core clears `rk` itself |
| Zeroize works at any time | first branch of the priority chain, accepted in every state |
| Zeroize also clears the core | `aes_clear` pulse |
| Software cannot undo zeroize | soft reset does not change `ST_ZEROIZED` or `key_valid`; only `!rst_n` restores them |
| A completion is never lost | completion handled outside the `if / else if` chain |
| Commands cannot overlap | `ERR_BUSY` while an operation runs |
| Measurement helpers absent in production | `generate` on `LAB_BUILD`; `LAB_CYCLES` reads 0 |

Each row is checked by a test in [5. The testbench](05-testbench.md).
