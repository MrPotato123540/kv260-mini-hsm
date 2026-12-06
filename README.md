# KV260 Mini HSM

A small hardware security module built from scratch on the AMD Kria KV260. The FPGA logic
holds a secret key and performs AES-128 with it; Linux on the ARM processor can ask it to
encrypt or decrypt, but can never read the key.

The project follows the six weeks of the University of Maryland *Hardware Security* course on
Coursera. Each week adds one layer to the same device: build it, attack it, defend it. This
repository currently contains **weeks 1 and 2**: the AES baseline, hardened after a security
review, plus a metering lock bound to each chip and a watermark that proves authorship.

```
 PS: ARM Cortex-A53 + Linux  (untrusted)
   sw/hsm_test, sw/hsm.c: write data, read results
                |
                |  AXI4-Lite (32-bit registers)
                v
 PL: FPGA logic  (trusted)
   hsm_top: registers + command state machine
     └── aes_core: AES-128, one round per clock cycle
     └── key slot: no path to the bus
     └── device_dna: chip ID for the metering lock
```

## Features

- Iterative AES-128 encrypt (10 cycles) and decrypt (21 cycles), written from scratch
- AXI4-Lite register interface with `GET_INFO`, `ENCRYPT`, `DECRYPT` and `ZEROIZE` commands
- Zeroize that works at any time and cannot be undone by software
- Unspecified states, a stuck core or a core fault zeroize the device (`ERR_FAULT`)
- Strict decoding: one address per register, one encoding per command
- Lab and production builds: measurement helpers exist only in the lab build
- Simulation testbench, checked against an independent AES implementation
- C library and on-board test program for Linux
- Week 2: every reset starts **locked**; only a code computed by the designer for that chip's
  96-bit device DNA unlocks it, and three wrong codes zeroize
- Week 2: watermark and per-customer fingerprint in unused register addresses, checked from a
  running board with `tools/ip_protect.py verify`

## Quick start

Simulation on Ubuntu:

```bash
sudo apt install -y iverilog python3-pycryptodome make
make sim
```

This simulates the lab build and the production build. Each must end with
`RESULT: ALL TESTS PASSED`; the lab build also prints `2000 vectors checked, 0 mismatches` and
`fingerprint: copy licensed to 'demo'`.

Running on the board is described step by step in
[docs/07-board-flow.md](docs/07-board-flow.md).

## Repository layout

```
hw/rtl/       Verilog design: hsm_top.v, aes_core.v, device_dna.v, generated headers
hw/tb/        simulation testbench
sw/           C library and on-board test program
firmware/     device-tree overlay and packaging for the KV260 loader
tools/        S-box generator, result checker, designer tool (ip_protect.py)
docs/         detailed documentation
```

## Documentation

The `docs/` folder explains every part of the project in detail, starting from first
principles, with the mathematics and a walkthrough of every source file.

| Document | Contents |
|---|---|
| [1. The mathematics of AES-128](docs/01-aes-math.md) | Finite fields, xtime, S-box construction, MixColumns, key schedule and its inverse, with worked examples |
| [2. `gen_sbox.py`](docs/02-gen-sbox.md) | How the S-box tables are computed and turned into Verilog |
| [3. `aes_core.v`](docs/03-aes-core.md) | Verilog primer, iterative architecture, line-by-line walkthrough, cycle timelines |
| [4. `hsm_top.v`](docs/04-hsm-top.md) | AXI4-Lite protocol, register block, command state machine, security properties |
| [5. Verification](docs/05-testbench.md) | Testbench, every test explained, independent vector check |
| [6. Software](docs/06-software.md) | How Linux reaches the registers, the C library and the test program |
| [7. Board flow](docs/07-board-flow.md) | Vivado, device-tree overlay, packaging, loading and testing on the KV260 |
| [8. Week 1 security review](docs/08-week1-security-review.md) | Don't cares and FSM backdoors from the lecture, findings in this design, fixes and tests |
| [9. Week 2: IP protection](docs/09-week2-ip-protection.md) | Watermarking, fingerprinting and metering from the lecture; the lock, chip ID, watermark and designer tool, with the mathematics and limits |

## Register map

| Offset | Name | Access | Description |
|---|---|---|---|
| `0x000` | ID | R | `0x48534D01` |
| `0x004` | CMD | W | `0x01` GET_INFO, `0x02` ENCRYPT, `0x03` DECRYPT, `0x10` UNLOCK, `0xFF` ZEROIZE; upper bits must be 0 |
| `0x008` | STATUS | R | `[0]` BUSY, `[1]` DONE, `[2]` ERR, `[3]` REJ, `[7:4]` state |
| `0x00C` | ERRCODE | R | error code of the last accepted command |
| `0x010` | SLOT | R/W | key slot |
| `0x020`–`0x02C` | DIN0–3 | W | 128-bit input (reads as 0) |
| `0x030`–`0x03C` | DOUT0–3 | R | 128-bit output |
| `0x040` | CTRL | W | `[0]` soft reset (wipes DIN/DOUT), `[1]` zeroize |
| `0x080` | LAB_CYCLES | R | cycles of the last command (lab build) |
| `0x090`–`0x098` | CHIP_ID0–2 | R | 96-bit device DNA |
| `0x09C` | METER | R | `[0]` CHIP_ID valid, `[2:1]` failed unlock attempts |
| `0x400`–`0x7FC` | — | R | watermark region |

Full details, error codes and timing are in [docs/04-hsm-top.md](docs/04-hsm-top.md).

## Roadmap

| Week | Topic | Addition |
|---|---|---|
| 1 | Digital design | AES core, register block, command FSM, zeroize |
| 2 | IP protection | Watermarking, metering lock bound to the device |
| 3 | Physical attacks | RSA signing, in-chip clock glitching, fault analysis and countermeasure |
| 4 | Side channels | On-chip power sensor, power and timing attacks, masking |
| 5 | Hardware Trojans | Inserted Trojan and its detection |
| 6 | TPM, PUF, FPGA security | PUF-derived key, TRNG, TPM sealing, encrypted bitstream |

## Known limitations

The AES key and the metering key are built into the bitstream, which lies unencrypted on the SD
card, and faults that turn one legal state into another (for example LOCKED into READY) are not
detected yet. Both are intentional and are addressed in weeks 3 and 6; see
[8.4](docs/08-week1-security-review.md#84-open-items) and
[9.8](docs/09-week2-ip-protection.md#98-limits-and-open-items). The committed `hsm_ip.vh` uses a
public demo secret. Never use a real key with this version.

## References

- NIST, *FIPS-197: Advanced Encryption Standard (AES)*
- University of Maryland, *Hardware Security*, Coursera
- AMD, *Kria KV260 Vision AI Starter Kit* documentation
