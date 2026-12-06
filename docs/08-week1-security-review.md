# 8. Week 1 security review

**What this is:** a review of the week 1 design against the course's first-week lecture,
*Digital System Design: Basics and Vulnerabilities*, the weaknesses it found, how each one was
demonstrated, and how it was fixed.

**Contents**

- [8.1 What week 1 teaches](#81-what-week-1-teaches)
- [8.2 Method](#82-method)
- [8.3 Findings and fixes](#83-findings-and-fixes)
- [8.4 Open items](#84-open-items)
- [8.5 Cost of the fixes](#85-cost-of-the-fixes)

---

## 8.1 What week 1 teaches

The lecture reviews how digital systems are specified, implemented and optimized, and then shows
why that process creates vulnerabilities.

- **Don't-care conditions.** A specification rarely defines the output for every input. A 3-input
  encoder may define only 3 of its 8 input combinations; the other 5 are *don't cares*. Two more
  kinds arise inside circuits: **satisfiability don't cares** (input patterns an earlier part of
  the circuit can never produce) and **observability don't cares** (input patterns whose effect
  can never be seen at the output). Synthesis tools exploit all of them to build smaller circuits.
- **A circuit never produces "don't care".** The lecture puts it this way: "When the system is at
  state 01, if you give 0 as an input the system has to direct you to a deterministic state."
  Whatever the specification left open, the real circuit fills in with *some* behaviour.
- **That behaviour can be a backdoor.** In the lecture's example, a 3-state machine built with two
  flip-flops gains a hidden fourth state and several unspecified transitions. A state that the
  specification made unreachable ("nobody can come back to 00") becomes reachable through them,
  and a simple **random-walk attack** (random inputs until the target state is reached) finds the
  way in. A malicious designer can direct those transitions on purpose, which is a hardware
  Trojan.
- **The encoder example.** The "optimal" encoder maps the unspecified input `000` to a code that
  coincides with a valid one (a backdoor), and maps other unspecified inputs to an output the next
  module does not expect (a door for fault injection).
- **The countermeasure.** Give every unspecified state and input an explicit, *safe* answer. The
  lecture notes that doing this completely has a cost, which is why it is not done by default.

## 8.2 Method

The question for each part of the design was: *which states and inputs can physically occur but
are not in the specification, and what does the circuit do with them?*

A separate probe testbench put the design into those situations. Faults were injected the way
week 3 will produce them physically, by changing internal registers between clock edges
(for example `dut.hsm_state = 4'd7;`), and then the device's reaction was observed. Every finding
below was demonstrated this way before it was fixed, and each probe then became a permanent test
in `tb_hsm_top.v` (tests T7 and T11–T19, described in
[5.7](05-testbench.md#57-fault-and-robustness-tests-t11t19)). Run against the earlier design,
these tests report 21 failures; against the current design, none.

## 8.3 Findings and fixes

| # | Finding | Week 1 concept | Demonstrated (earlier design) | Fix | Test |
|---|---|---|---|---|---|
| 1 | Unspecified `hsm_state` values behaved like READY | hidden FSM states, backdoor | state forced to 7: ENCRYPT accepted; soft reset from 9 led to READY | only READY accepts commands; any other value → fault zeroize | T11 |
| 2 | An illegal AES core state hung the device in BUSY | self-correcting vs. stuck FSM | core `fsm` forced to 5: no `done`, device BUSY forever | core wipes itself and raises `fault`; watchdog after 64 cycles | T12, T14 |
| 3 | Illegal round counter values were not detected | unspecified counter states | (detected now for values 0, 11–15) | core aborts and raises `fault` | T13 |
| 4 | A flipped `key_valid` bit enabled slot 1, whose key is all zeros | encoder: unspecified input mapped onto a valid output | slot 1 encrypted with AES key 0 (output matched pycryptodome) | slot must be 0 *and* valid | T17 |
| 5 | Opcode upper bits and address bits were ignored | many inputs mapped to the same behaviour | `0x00000102` ran ENCRYPT; `0x104` acted as `CMD` | upper 24 bits must be 0; full 12-bit address decode | T15, T16 |
| 6 | STATUS produced combinations the specification never defined | encoder: output the next module does not expect | BUSY, DONE and ERR set together; ERR stayed set after a successful operation | separate REJ bit; rejection no longer touches the running operation's status | T7 |
| 7 | Data stayed readable after use | — (data remanence) | decrypted plaintext still in `DOUT`, input still readable in `DIN` | `DIN` write-only and wiped on completion; `DOUT` cleared by the next command; library wipes after each operation | T18 |
| 8 | Synthesis could remove the protections | CAD tools exploit don't cares | (not visible in simulation) | `(* fsm_encoding = "none" *)` on both state registers | synthesis log |
| 9 | Two processes could interleave their requests | — (system-level spec gap) | (by inspection) | exclusive lock in the library | board test T9 |
| 10 | Tests checked only specified behaviour | "we trust our testing" | — | T11–T19, data-before-address, strobes, production build | `make sim` |

Details and the code for each fix are in [4. `hsm_top.v`](04-hsm-top.md) (findings 1, 2, 4–8),
[3. `aes_core.v`](03-aes-core.md) (findings 2, 3, 8) and [6. Software](06-software.md) (findings 6,
7, 9).

Finding 1 is the most important one, even though it had no practical consequence in week 1.
READY is the most privileged state today, so landing in an unspecified state gained an attacker
nothing extra. Since week 2 a LOCKED state guards the device, and with the old decoding a single
bit flip out of LOCKED, or a soft reset, would have skipped the lock: the lecture's backdoor,
reproduced exactly. The week 2 lock was built on top of the fixed decoding for that reason
([9. Week 2: IP protection](09-week2-ip-protection.md)).

## 8.4 Open items

These were found in the same review but belong to later weeks by design:

- **Legal-looking faults.** A round counter that jumps from one legal value to another (2 → 9) is
  not detected, and a reduced-round ciphertext is released. Detecting it needs redundancy, such as
  computing twice and comparing. This is week 3's subject.
- **Real key slots.** The slot check in finding 4 works because only slot 0 exists. In week 6 it
  becomes a second, independent record of which slots hold keys.
- **The key is in the bitstream.** `KEY0` is a synthesis parameter, and the bitstream lies
  unencrypted on the SD card (`/lib/firmware/xilinx/hsm/hsm.bit.bin`). Anyone with the card can
  extract the key offline. Week 6 replaces it with a PUF-derived key and encrypts the bitstream.
  Until then, never use any key other than the FIPS-197 test key with this design.

## 8.5 Cost of the fixes

The fixes add a few comparators, one 4-bit range check, the REJ flag and wider address
comparisons; the flip-flop count grows by about ten. The week 1 objective of weighing security
against cost asks for a real number here, and the right source for it is the Vivado utilization
report of the implemented design, recorded in the week 1 baseline.

The Yosys synthesis used for quick checks in this repository is **not** suitable for that
comparison: for nearly identical versions of this design its LUT estimate varied between roughly
4,000 and 14,000, and removing the new checks did not lower it. The large S-box logic makes its
result depend more on optimization heuristics than on the design change being measured.
