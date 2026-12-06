# 4. `hw/rtl/hsm_top.v`: registers, bus interface and command state machine

**What it does:** turns the AES engine into a device that the ARM processor can use. It
implements an AXI4-Lite slave (so the processor sees a set of 32-bit registers), decodes
commands, enforces the security rules, and drives `aes_core`.

**Where it sits:** it is the top module of the PL design. In Vivado it is connected to the
processor's `M_AXI_HPM0_FPD` port through a SmartConnect.

This file uses a few Verilog features that `aes_core.v` does not; they are introduced in
section 4.2. The basic language concepts are in
[3.1 Verilog in ten minutes](03-aes-core.md#31-verilog-in-ten-minutes). Several design
decisions in this file come from the security review of week 1, described in
[8. Week 1 security review](08-week1-security-review.md).

**Contents**

- [4.1 Overview](#41-overview)
- [4.2 New Verilog features in this file](#42-new-verilog-features-in-this-file)
- [4.3 AXI4-Lite in detail](#43-axi4-lite-in-detail)
- [4.4 Header, parameters and ports](#44-header-parameters-and-ports)
- [4.5 Constants](#45-constants)
- [4.6 The write channel](#46-the-write-channel)
- [4.7 Byte strobes: `apply_strb`](#47-byte-strobes-apply_strb)
- [4.8 Registers and the AES instance](#48-registers-and-the-aes-instance)
- [4.9 Decode wires, fault detection and `set_error`](#49-decode-wires-fault-detection-and-set_error)
- [4.10 The command state machine](#410-the-command-state-machine)
- [4.11 The read channel](#411-the-read-channel)
- [4.12 The measurement trigger](#412-the-measurement-trigger)
- [4.13 Security properties and how the code enforces them](#413-security-properties-and-how-the-code-enforces-them)

---

## 4.1 Overview

From the processor's point of view the HSM is a 4 KB window of 32-bit registers. Inside,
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
               │ start, key, din   │ done, fault, dout
               ▼                   │
             ┌──────────────────────┐
             │       aes_core       │
             └──────────────────────┘
```

1. The **write channel** receives write transactions from the bus and turns each one into a
   single internal pulse, `wr_en`, together with the address, data and byte mask.
2. The **register block and command state machine** react to those pulses: they store input
   data, execute commands, track the device state, detect faults and report status.
3. The **AES core** performs the actual encryption or decryption.
4. The **read channel** answers read transactions by selecting the requested register.

The device has five legal states since week 2:

| State | Value | Meaning |
|---|---|---|
| `ST_LOCKED` | 1 | After every reset; only `GET_INFO` and `UNLOCK` are accepted |
| `ST_READY` | 2 | Idle, accepts commands |
| `ST_BUSY` | 3 | AES is running |
| `ST_ZEROIZED` | 4 | All keys erased; every command is rejected until hardware reset |
| `ST_UNLOCK` | 5 | The AES core is checking an unlock code |

```
 reset ──► LOCKED ──UNLOCK──► UNLOCK ──code right──► READY ◄──► BUSY
             ▲                  │
             └───code wrong─────┘   (third wrong code ──► ZEROIZED)
```

`ST_RESET` (0) stays a reserved name and, like the other ten unused values, is an
**illegal state** that immediately zeroizes the device. The lock, the chip ID and the
watermark are explained in [9. Week 2: IP protection](09-week2-ip-protection.md); this chapter
shows where they sit in the code.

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

**Synthesis attributes.** `(* name = "value" *)` in front of a declaration passes an
instruction to the synthesis tool; simulators ignore it. This file uses
`(* fsm_encoding = "none" *)`, explained in section 4.8.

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
// Register map (byte offsets, 32-bit access, 4 KB window):
//   0x000 ID          R    0x48534D01 ("HSM", version 1)
//   ...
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
```

The comment repeats the register map so that the file can be understood on its own (the full
table is in section 4.11 and in `sw/hsm.h`) and lists the four rules the rest of the file
enforces.

```verilog
module hsm_top #(
    parameter [127:0] KEY0      = 128'h000102030405060708090a0b0c0d0e0f, // fixed key for week 1
    parameter         LAB_BUILD = 1,                                     // 1: measurement helpers, 0: production
    parameter [95:0]  SIM_DNA   = 96'h0123_4567_89AB_CDEF_1357_9BDF      // chip ID in simulation only
)(
```

- `#( ... )` introduces the parameter list.
- `KEY0` is the 128-bit key for slot 0. Its default is the FIPS-197 test key, so the official
  test vector can be checked. In week 6 it will be replaced by a key derived from a PUF.
- `LAB_BUILD` selects between the laboratory build (1), which contains measurement helpers for
  the attack weeks, and the production build (0), which does not. The testbench checks both.
- `SIM_DNA` is the chip ID the simulation model reports. On the board the real, factory-set
  ID is read instead and this value is ignored ([9.4](09-week2-ip-protection.md#94-reading-the-chip-id-device_dnav)).

```verilog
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
```

- All bus ports start with `s_axi_` ("slave AXI"). Vivado recognises this naming convention and
  automatically groups the ports into one AXI4-Lite interface in the block design.
- `s_axi_aclk` is the bus clock and `s_axi_aresetn` the active-low bus reset. The whole module
  runs on this one clock.
- The addresses are **12 bits** wide, exactly the size of the 4 KB window Vivado assigns
  ($2^{12} = 4096$). Every address is decoded completely, so each register exists at exactly one
  address. An earlier version decoded only 8 bits; the registers then repeated 16 times inside
  the window, and a write to `0x104` acted like a write to `CMD`. Several inputs mapping to the
  same behaviour is precisely the kind of unspecified-input effect the course's first week warns
  about.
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

    `include "hsm_ip.vh"      // METER_KEY and wm_word(), from tools/ip_protect.py
```

The identification value read at offset `0x000`. The bytes `48 53 4D` are the ASCII codes of
`H`, `S`, `M`, and `01` is the version. Software reads this first to confirm that it is talking
to the right device. The included file is generated by the designer tool and holds the
metering key and the watermark function ([9.5](09-week2-ip-protection.md#95-the-generated-file-hsm_ipvh)).

```verilog
    localparam [7:0] CMD_GET_INFO = 8'h01, CMD_ENCRYPT = 8'h02, CMD_DECRYPT = 8'h03,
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
```

Names for the command opcodes, error codes and device states. The same values appear in
`sw/hsm.h`; the two files must always match.

- `ERR_BUSY` is no longer written to `ERRCODE` by the hardware. A command that arrives while
  the device is busy sets the `REJ` bit of `STATUS` instead (section 4.10), and the software
  library turns that into `ERR_BUSY`. The constant stays so that both sides share one list of
  codes.
- `ERR_FAULT` reports that the device zeroized itself because it detected an impossible
  situation (section 4.9).
- `ERR_LOCKED` and `ERR_BAD_CODE` belong to the metering lock: a command that needs an
  unlocked device, and a wrong unlock code.
- States are 4 bits wide because they are reported in a 4-bit field of `STATUS`.
- `MAX_FAILS` is the number of wrong unlock codes that zeroizes the device.

```verilog
    // Longest legal operation is 22 cycles (decrypt); anything far beyond is a fault.
    localparam [31:0] BUSY_LIMIT = 32'd64;
```

The limit for the watchdog in section 4.9. Decryption, the longest operation, takes 22 cycles
from the command write to completion; 64 leaves a generous margin while still catching a stuck
core within less than a microsecond.

---

## 4.6 The write channel

```verilog
    reg  [11:0] aw_addr_q;
    reg         aw_have, w_have;
    reg  [31:0] w_data_q;
    reg  [3:0]  w_strb_q;
    reg         wr_en;
    reg  [11:0] wr_addr;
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
            aw_addr_q <= 12'h0; w_data_q <= 32'h0; w_strb_q <= 4'h0;
            wr_addr <= 12'h0; wr_data <= 32'h0; wr_strb <= 4'h0;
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
and data can arrive in either order or together, as the protocol allows. Test T19 checks the
case where the data arrives first.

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
partial writes behave as the protocol requires (test T19).

---

## 4.8 Registers and the AES instance

```verilog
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
```

| Register | Purpose |
|---|---|
| `hsm_state` | the device state (one of the five in 4.1) |
| `st_done` | the DONE bit of `STATUS`: the last accepted command has finished |
| `st_err` | the ERR bit of `STATUS`: the last accepted command failed |
| `st_rej` | the REJ bit of `STATUS`: the last command write was rejected because the device was busy |
| `err_code` | why the last accepted command failed (`ERRCODE` register) |
| `slot` | the selected key slot, 0 to 7 |
| `din` | the 128-bit input block (`DIN0`–`DIN3`) |
| `dout` | the 128-bit output block (`DOUT0`–`DOUT3`) |
| `key_valid` | one bit per slot: 1 if that slot holds a key |
| `cycle_cnt` | counts cycles while busy; also feeds the watchdog |
| `last_cycles` | the count of the last finished command (`LAB_CYCLES`) |
| `fail_cnt` | wrong unlock codes since the last reset or successful unlock |

`device_dna` reads the chip's 96-bit ID once after reset and raises `dna_valid` when done
([9.4](09-week2-ip-protection.md#94-reading-the-chip-id-device_dnav)).

DONE and ERR are *sticky*: they stay set after a command finishes, so software can poll for
them at its own pace, and they are cleared when the next command is accepted.

**The attribute on `hsm_state`.** `hsm_state` is 4 bits wide: 16 possible values, of which only
5 are legal. Without the attribute, Vivado may recognise the register as a state machine,
re-encode it, and treat the 11 unused values as don't-care conditions, removing the logic that
checks for them, because no line of code ever assigns them. `(* fsm_encoding = "none" *)`
keeps the encoding as written, so the legality check in section 4.9 survives synthesis.

```verilog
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
```

The signals going *into* the core are `reg`s driven by the command state machine; the signals
coming *out* of it are `wire`s. The core's data input is `aes_in`: normally the `din`
register, so the block written by software is exactly what the core reads at `start`. In
`ST_UNLOCK` it is the chip ID padded to 128 bits instead, because the unlock check encrypts the
ID and compares the result with the code in `din` (section 4.10). `running` is 1 in the two
states where the core is working; it drives the BUSY bit, the watchdog and command rejection. `aes_fault` is the
core's report that it found itself in an illegal state
([3.9](03-aes-core.md#39-the-clocked-block-the-state-machine)).

`aes_key` holds the key only while an operation is being started; it is cleared as soon as the
operation completes, so the key does not sit in an extra register any longer than necessary.

---

## 4.9 Decode wires, fault detection and `set_error`

```verilog
    // Only slot 0 exists in week 1
    wire [127:0] slot_key = (slot == 3'd0) ? KEY0 : 128'h0;
```

A multiplexer that produces the key of the selected slot. In week 1 only slot 0 has a key. The
other slots yield zero, which is why section 4.10 refuses them with two independent checks: an
all-zero key is a key everyone knows.

```verilog
    wire is_cmd_write  = wr_en && (wr_addr == 12'h004);
    wire is_ctrl_write = wr_en && (wr_addr == 12'h040);
    wire zeroize_req   = (is_cmd_write  && wr_data == {24'h0, CMD_ZEROIZE}) ||
                         (is_ctrl_write && wr_strb[0] && wr_data[1]);
    wire soft_reset    =  is_ctrl_write && wr_strb[0] && wr_data[0];
```

- `is_cmd_write` is 1 in the cycle a write to `CMD` (`0x004`) arrives; `is_ctrl_write` likewise
  for `CTRL` (`0x040`).
- `zeroize_req` is 1 if exactly `0x000000FF` is written to `CMD`, or if bit 1 of `CTRL` is
  written as 1. The full 32-bit comparison means `0x000001FF` is *not* a zeroize; it is an
  invalid command (section 4.10). The `CTRL` path remains available as a simple, unconditional
  way to zeroize.
- `soft_reset` is 1 if bit 0 of `CTRL` is written as 1.
- `wr_strb[0]` checks that the byte containing bits 0 and 1 was actually written; otherwise
  those bits in `wr_data` are not meaningful.

```verilog
    // Every value outside these five is an unspecified state (bit flip, fault,
    // power-up without reset) and must never behave like READY.
    wire state_legal = (hsm_state == ST_LOCKED) || (hsm_state == ST_UNLOCK) ||
                       (hsm_state == ST_READY)  || (hsm_state == ST_BUSY)   ||
                       (hsm_state == ST_ZEROIZED);
    wire busy_stuck  = running && (cycle_cnt >= BUSY_LIMIT);
    wire fault       = !state_legal || busy_stuck || aes_fault;
```

These three wires implement the main lesson of the course's first week: a state machine must
have a defined, safe answer for **every** state it can physically be in, not only for the ones
in its specification.

- `state_legal` is 1 only for the five legal states. The other 11 values cannot be produced by
  any line of this code, but they can appear after a bit flip, a voltage or clock glitch, or if
  the register powers up with a value before reset takes effect. An earlier version decoded
  commands with "if not ZEROIZED and not BUSY, then accept", so every unspecified value behaved
  like READY. Now that `ST_LOCKED` guards the device, that would have let a single bit flip
  into an unused value skip the lock: the hidden-state backdoor from the course, reproduced
  exactly. (A flip from `LOCKED` straight to the *legal* value `READY` is not caught by this
  check; that is a week 3 topic, see [9.8](09-week2-ip-protection.md#98-limits-and-open-items).)
- `busy_stuck` is the **watchdog**: if the device has been BUSY or UNLOCK for 64 cycles without a
  completion, something is wrong. Before this check existed, an illegal state inside the core
  left the device waiting forever.
- `fault` combines the three causes. Section 4.10 reacts to it exactly like a zeroize, but
  reports `ERR_FAULT`. For an HSM, the safe reaction to "something impossible happened" is to
  destroy its secrets, not to carry on.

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
```

Hardware reset brings the device to `ST_LOCKED` with only slot 0 valid and the failure
counter at zero. The underscores in
`8'b0000_0001` are only for readability. This is the **only** way out of `ST_ZEROIZED`:
`key_valid` gets its initial value back here and nowhere else.

```verilog
            if (running) cycle_cnt <= cycle_cnt + 32'd1;
```

Counts the cycles spent in `ST_BUSY` or `ST_UNLOCK`, for `LAB_CYCLES` and for the watchdog.

```verilog
            if (wr_en) case (wr_addr)
                12'h010: if (wr_strb[0]) slot <= wr_data[2:0];
                12'h020: din[127:96] <= apply_strb(din[127:96], wr_data, wr_strb);
                12'h024: din[95:64]  <= apply_strb(din[95:64],  wr_data, wr_strb);
                12'h028: din[63:32]  <= apply_strb(din[63:32],  wr_data, wr_strb);
                12'h02C: din[31:0]   <= apply_strb(din[31:0],   wr_data, wr_strb);
                default: ;
            endcase
```

Plain data registers. A write to `SLOT` stores the low three bits. A write to `DIN0`–`DIN3`
updates the matching quarter of `din`; `DIN0` is the most significant word, which is where
byte 0 of the block lives. `default: ;` does nothing for other addresses.

```verilog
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
```

**Completion.** When the core signals `done` while the device is busy, the result is copied
to `dout`, the input block and the key copy are erased, the cycle count is saved, DONE is set
and the device returns to `ST_READY`.

This `if` is deliberately **not** part of the `if / else if` chain that follows. `aes_done` is
high for exactly one cycle. If this check were one of the `else if` branches, then in a cycle
where a command write *and* `aes_done` happened together, only the command branch would run,
the completion would be missed, and the device would stay in `ST_BUSY`. As a separate `if`, it
always runs; if a branch below also assigns to the same registers in the same cycle, that
branch wins, because it comes later in the block. That is exactly right: a zeroize or fault in
the same cycle must override the completion and discard the result.

```verilog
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
```

**Unlock completion.** The same idea for the unlock check. The core has encrypted the chip ID
with `METER_KEY`; the result is the code this chip expects. It is compared with `din`, the code
software wrote, in one 128-bit comparison, and then `din` and the key copy are erased.

- On a match the counter is cleared and the device becomes `ST_READY`.
- On a mismatch the counter goes up and `ERR_BAD_CODE` is reported. The third mismatch in a row
  zeroizes the device; before that it returns to `ST_LOCKED`.
- `aes_dout`, the expected code, is **never** copied to `dout`. If it were, a single wrong
  attempt would reveal the right code.

```verilog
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
```

**Zeroize** has the highest priority and is accepted in every state, including `ST_BUSY`. A
detected **fault** takes the same path.

- `key_valid <= 8'h00;` marks every slot empty.
- `aes_clear <= 1'b1;` wipes the core's internal state and round key on the next edge, which
  also aborts any running operation.
- `aes_key`, `din` and `dout` are cleared, so neither the key nor any data or partial result
  remains in this module.
- A requested zeroize sets DONE without ERR (the command succeeded). A fault sets ERR with
  `ERR_FAULT`, so software can tell the two apart.

```verilog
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
```

**Soft reset** clears the flags and wipes the data registers. If an operation is running, it is
aborted: an operation returns to READY, an unlock check returns to **LOCKED**, never to
READY. In `ST_LOCKED` and `ST_ZEROIZED` the state does not change, and
`key_valid` is never touched: software is untrusted in this design, and if a single register
write could undo a zeroize, zeroize would be worthless. Illegal states never get here, because
the fault branch above catches them first. The software library uses soft reset after every
operation to wipe the input and output registers (see [6.3](06-software.md#63-hsmc-the-library)).

```verilog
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
```

**A command.**

- **While BUSY or UNLOCK**, the command is rejected by setting only `REJ`. DONE, ERR and ERRCODE are left
  alone, because they belong to the operation that is still running. An earlier version used
  `set_error(ERR_BUSY)` here, which made `STATUS` show BUSY, DONE and ERR all at once, and left
  ERR set after the first operation completed successfully: status combinations the
  specification never defined. The software treated a successful operation as a failure.
- **Otherwise** the command is accepted: the flags of the previous command and the old result
  are cleared. If a branch below calls `set_error` or sets `st_done`, that later assignment wins.
- At this point the state is `ST_LOCKED`, `ST_READY` or `ST_ZEROIZED`: running states were
  handled just above, and illegal values never get here because the fault branch catches them.
  `ST_ZEROIZED` rejects every command.
- `wr_data[31:8] != 24'h0` rejects commands whose upper 24 bits are not zero. Before this check,
  `0x00000102` was executed as ENCRYPT: every command had $2^{24}$ different spellings.
- In `ST_LOCKED` only `GET_INFO` and `UNLOCK` pass; everything else reports `ERR_LOCKED`. So the
  `case` below only ever runs in `ST_READY`, or in `ST_LOCKED` for those two commands.

```verilog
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
```

`UNLOCK` takes the code from `DIN`.

- In `ST_READY` it does nothing and succeeds, so software that unlocks twice is not punished.
- If the chip ID has not been read yet (about 100 cycles after reset) it is refused without
  counting an attempt.
- Otherwise the core is started with `METER_KEY`, in the encrypt direction, and the device
  enters `ST_UNLOCK`; the result is handled by the unlock completion above.

```verilog
                        CMD_GET_INFO: begin
                            dout    <= {HSM_ID,
                                        (LAB_BUILD ? 32'h8000_0000 : 32'h0) | 32'h0000_0007, // bit0 ENC, bit1 DEC, bit2 METER, bit31 LAB
                                        {24'h0, key_valid},
                                        32'h0};
                            st_done <= 1'b1;
                        end
```

`GET_INFO` fills the four output words in one cycle:

| Word | Content |
|---|---|
| `DOUT0` | `HSM_ID` |
| `DOUT1` | feature bits: bit 0 = encrypt, bit 1 = decrypt, bit 2 = metering lock, bit 31 = lab build |
| `DOUT2` | `key_valid`, the mask of filled slots |
| `DOUT3` | 0, reserved |

```verilog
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
```

`ENCRYPT` and `DECRYPT` share one branch (a `case` item may list several values).

- The slot must be 0 **and** its `key_valid` bit must be set. With only the `key_valid` check, a
  single flipped bit made slot 1 usable, and slot 1's key is all zeros, so the HSM would have
  encrypted with a key known to everyone. The course's encoder example shows the same pattern:
  an unspecified input producing an output that coincides with a valid one. In week 6, when
  slots 1–7 hold real keys, the first condition will become a second, independent record of
  which slots are filled.
- Otherwise the key, the direction and the `start` pulse are all set on the same edge. On the
  next edge the core sees `start = 1` together with the correct key and direction. The cycle
  counter is reset and the device enters `ST_BUSY`.

```verilog
                        8'h20, 8'h30, 8'h31, 8'h32, 8'h40, 8'h41:   // planned for later weeks
                            set_error(ERR_NOT_IMPL);
                        default:
                            set_error(ERR_UNKNOWN);
                    endcase
                end
            end
        end
    end
```

Opcodes reserved for later weeks (`SIGN`, `GET_RANDOM`, `ENROLL`, `AUTH`, `WRAP`,
`UNWRAP`) report `ERR_NOT_IMPL`, so software can tell "not yet" from "never". Everything else
reports `ERR_UNKNOWN`.

**The priority order at a glance.** In any single cycle, if several things happen at once, the
later item wins wherever they touch the same register:

1. completion of a running operation or unlock check
2. zeroize or fault
3. soft reset
4. command

Items 2 to 4 are mutually exclusive (`if / else if`), and each of them overrides the completion
step where they overlap.

---

## 4.11 The read channel

```verilog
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
```

`rd_mux` is a **multiplexer**: a switch that connects one of many inputs to its output, chosen
by the read address. Because the block is `always @(*)`, it is pure combinational logic and uses
`=`, not `<=`.

The full register map:

| Offset | Name | Access | Description |
|---|---|---|---|
| `0x000` | ID | R | `0x48534D01` |
| `0x004` | CMD | W | opcode in `[7:0]`, `[31:8]` must be 0; writing starts the command |
| `0x008` | STATUS | R | see below |
| `0x00C` | ERRCODE | R | error code of the last accepted command |
| `0x010` | SLOT | R/W | `[2:0]` key slot |
| `0x020`–`0x02C` | DIN0–DIN3 | W | 128-bit input; reads as 0 |
| `0x030`–`0x03C` | DOUT0–DOUT3 | R | 128-bit output |
| `0x040` | CTRL | W | `[0]` soft reset (also wipes DIN/DOUT), `[1]` zeroize |
| `0x080` | LAB_CYCLES | R | cycles of the last command (lab build only) |
| `0x090`–`0x098` | CHIP_ID0–2 | R | 96-bit device DNA, most significant word first |
| `0x09C` | METER | R | `[0]` CHIP_ID valid, `[2:1]` failed unlock attempts |
| `0x400`–`0x7FC` | — | R | watermark region: 32 words are non-zero, the rest read 0 |

Every other address reads 0. The `default` branch calls `wm_word`, which returns 0 for every
address except the 32 the watermark has chosen
([9.6](09-week2-ip-protection.md#96-the-watermark)).

The `STATUS` word, from right (bit 0) to left:

| Bits | Name | Meaning |
|---|---|---|
| 0 | BUSY | an operation or unlock check is running (computed from the state) |
| 1 | DONE | the last accepted command has finished |
| 2 | ERR | the last accepted command failed; see `ERRCODE` |
| 3 | REJ | the last command write was rejected because the device was busy |
| 7:4 | state | `hsm_state` |
| 31:8 | | 0 |

What is **not** readable is just as important as what is:

- There is no address that returns `KEY0`, `slot_key`, `aes_key` or anything inside the core.
  The key has no path to the bus. This is the central security property of the design.
- `DIN` is write-only. Earlier, the input block could be read back after an operation, so a
  ciphertext or plaintext stayed visible to anyone who could read the window. It is now
  unreadable and is also wiped as soon as the operation completes.
- `CMD` and `CTRL` are write-only and read as zero through `default`.
- The chip ID **is** readable, on purpose: the owner must send it to the designer to get the
  unlock code. It is an identifier, not a secret; the secret is `METER_KEY`.
- In the production build, `LAB_CYCLES` reads as zero, and the synthesis tool removes the
  counter logic behind it because nothing uses it.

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
stable for as long as `rvalid` is high, as the protocol requires.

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
build by construction avoids that mistake. The testbench runs once per build to confirm it.

`: g_lab` and `: g_prod` are block names. Verilog-2001 requires named blocks inside
`generate`.

---

## 4.13 Security properties and how the code enforces them

| Property | Where it is enforced | Test |
|---|---|---|
| The key is never readable over the bus | `rd_mux` has no key source | (by construction) |
| Key copies do not linger | `aes_key` cleared on completion, zeroize, fault and soft reset; the core clears `rk` itself | T9, T12 |
| Zeroize works at any time and also clears the core | priority 1, `aes_clear` | T8, T9 |
| Software cannot undo zeroize | soft reset never changes `ST_ZEROIZED` or `key_valid`; only `!rst_n` restores them | T8, T11 |
| Unspecified device states never behave like READY | `state_legal` → fault zeroize; commands only in `ST_READY` | T11 |
| Every reset starts locked; only the chip's own code unlocks | reset → `ST_LOCKED`; `UNLOCK` compares with `AES(METER_KEY, ID)` | T20, T22 |
| A wrong code does not reveal the right one, and guessing is limited | expected code never reaches `dout`; three failures zeroize | T21, T23 |
| Software cannot bypass the lock | soft reset never leaves `ST_LOCKED`; an aborted check returns to `ST_LOCKED` | T20, T24 |
| A stuck or faulted core cannot hang the device | `busy_stuck` watchdog, `aes_fault` | T12, T13, T14 |
| A completion is never lost | completion handled outside the `if / else if` chain | T7 |
| Commands cannot overlap, and a rejection does not corrupt the running operation's status | `REJ` instead of `set_error` while busy | T7 |
| Each command has exactly one encoding | `wr_data[31:8]` must be 0; exact zeroize value | T15 |
| Each register exists at exactly one address | full 12-bit decode | T16 |
| A single bit flip cannot enable an empty key slot | `slot != 0` check in addition to `key_valid` | T17 |
| Data does not stay readable after use | `DIN` write-only and wiped on completion; `DOUT` cleared by the next command or soft reset | T18 |
| Synthesis keeps the protections | `(* fsm_encoding = "none" *)` on both state registers | check the synthesis log |
| Measurement helpers absent in production | `generate` on `LAB_BUILD`; `LAB_CYCLES` reads 0 | T2, T3 (production run) |
| Authorship and licensee can be proven from a running device | `wm_word` in `rd_mux` | T26 + `ip_protect.py verify` |

The tests are described in [5. Verification](05-testbench.md).
