# KV260 Mini HSM

A small hardware security module built from scratch on the AMD Kria KV260. The FPGA logic
holds a secret key and performs AES-128 with it; Linux on the ARM processor can ask it to
encrypt or decrypt, but can never read the key.

The project follows the six weeks of the University of Maryland *Hardware Security* course on
Coursera. Each week adds one layer to the same device: build it, attack it, defend it. This
repository currently contains **week 1**, a working and deliberately unprotected baseline.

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
```

## Features (week 1)

- Iterative AES-128 encrypt (10 cycles) and decrypt (21 cycles), written from scratch
- AXI4-Lite register interface with `GET_INFO`, `ENCRYPT`, `DECRYPT` and `ZEROIZE` commands
- Zeroize that works at any time and cannot be undone by software
- Unspecified states, a stuck core or a core fault zeroize the device (`ERR_FAULT`)
- Strict decoding: one address per register, one encoding per command
- Lab and production builds: measurement helpers exist only in the lab build
- Simulation testbench, checked against an independent AES implementation
- C library and on-board test program for Linux

## Quick start

Simulation on Ubuntu:

```bash
sudo apt install -y iverilog python3-pycryptodome make
make sim
```

This simulates the lab build and the production build. Each must end with
`RESULT: ALL TESTS PASSED`, and the lab build also prints `2000 vectors checked, 0 mismatches`.

Running on the board is described step by step in
[docs/07-board-flow.md](docs/07-board-flow.md).

## Repository layout

```
hw/rtl/       Verilog design: hsm_top.v, aes_core.v, generated S-box tables
hw/tb/        simulation testbench
sw/           C library and on-board test program
firmware/     device-tree overlay and packaging for the KV260 loader
tools/        S-box generator and simulation result checker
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

## Register map

| Offset | Name | Access | Description |
|---|---|---|---|
| `0x000` | ID | R | `0x48534D01` |
| `0x004` | CMD | W | `0x01` GET_INFO, `0x02` ENCRYPT, `0x03` DECRYPT, `0xFF` ZEROIZE; upper bits must be 0 |
| `0x008` | STATUS | R | `[0]` BUSY, `[1]` DONE, `[2]` ERR, `[3]` REJ, `[7:4]` state |
| `0x00C` | ERRCODE | R | error code of the last accepted command |
| `0x010` | SLOT | R/W | key slot |
| `0x020`–`0x02C` | DIN0–3 | W | 128-bit input (reads as 0) |
| `0x030`–`0x03C` | DOUT0–3 | R | 128-bit output |
| `0x040` | CTRL | W | `[0]` soft reset (wipes DIN/DOUT), `[1]` zeroize |
| `0x080` | LAB_CYCLES | R | cycles of the last command (lab build) |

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

Week 1 uses a fixed key built into the bitstream, which lies unencrypted on the SD card, and an
AES core without countermeasures against faults that look legal. Both are intentional and are
addressed in later weeks; see [docs/08-week1-security-review.md](docs/08-week1-security-review.md#84-open-items).
Never use a real key with this version.

## References

- NIST, *FIPS-197: Advanced Encryption Standard (AES)*
- University of Maryland, *Hardware Security*, Coursera
- AMD, *Kria KV260 Vision AI Starter Kit* documentation
