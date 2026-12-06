# 7. From source code to the KV260

**What this covers:** every step from the Verilog files to the test program printing
`ALL TESTS PASSED` on the board, with every command and option explained.

**Tools used:** Vivado 2024.1 (Windows or Linux), an Ubuntu machine or virtual machine for the
packaging steps, and a KV260 that boots a PetaLinux 2024.1 image. The board image does **not**
need to be rebuilt for this project.

**Contents**

- [7.1 The overall flow](#71-the-overall-flow)
- [7.2 How the KV260 loads a design](#72-how-the-kv260-loads-a-design)
- [7.3 Vivado: from RTL to bitstream](#73-vivado-from-rtl-to-bitstream)
- [7.4 The device-tree overlay: `firmware/hsm.dtsi`](#74-the-device-tree-overlay-firmwarehsmdtsi)
- [7.5 `firmware/shell.json` and `firmware/Makefile`](#75-firmwareshelljson-and-firmwaremakefile)
- [7.6 Building the package and the test program](#76-building-the-package-and-the-test-program)
- [7.7 Copying to the board](#77-copying-to-the-board)
- [7.8 Loading and testing on the board](#78-loading-and-testing-on-the-board)
- [7.9 Optional: using UIO instead of `/dev/mem`](#79-optional-using-uio-instead-of-devmem)
- [7.10 Optional: the static PetaLinux flow](#710-optional-the-static-petalinux-flow)
- [7.11 Troubleshooting](#711-troubleshooting)

---

## 7.1 The overall flow

```
 Vivado                    Ubuntu (VM or PC)                 KV260
 ──────                    ─────────────────                 ─────
 hw/rtl/*.v                firmware/:                        /lib/firmware/xilinx/hsm/
   │ synthesis               hsm.bin  ─┐                       hsm.bit.bin
   │ implementation          hsm.dtsi ─┼─ make ──► out/hsm ──►  hsm.dtbo
   ▼                         shell.json┘                        shell.json
 <design>.bin  ─────────►                                         │ xmutil loadapp hsm
                           sw/: make cross ──► hsm_test ───►      ▼
                                                               sudo ./hsm_test -m 0xA0000000
```

Only `hsm.bit.bin` changes when the hardware changes; the overlay and the test program are
built once.

## 7.2 How the KV260 loads a design

On many Zynq boards the FPGA design is part of the boot image and is loaded before Linux
starts. The KV260 works differently: the board boots a fixed, general-purpose image from its
on-board flash and SD card, and application designs are loaded **after Linux has started**.

The tool for this is **`xmutil`**, a front end for **`dfx-mgr`**, AMD's daemon that manages PL
designs. For an application named `hsm` it expects a folder `/lib/firmware/xilinx/hsm/`
containing three files with matching names:

| File | Contents |
|---|---|
| `hsm.bit.bin` | the FPGA configuration (bitstream) in raw binary form |
| `hsm.dtbo` | a compiled device-tree overlay that describes the new hardware to Linux |
| `shell.json` | metadata telling `dfx-mgr` what kind of design this is |

When the application is loaded, the kernel's **FPGA manager** writes the bitstream into the PL
and the overlay is added to the running device tree, which enables the PL clock and announces
the new device.

A **device tree** is the data structure through which the Linux kernel learns which hardware
exists at which address, which clocks it uses, and which driver should handle it. A **device
tree overlay** is a fragment that is added to it while the system is running.

## 7.3 Vivado: from RTL to bitstream

1. **Create the project.** New RTL project; on the board selection page choose the KV260 board
   (the same board file you use for other KV260 projects). Add `hw/rtl/hsm_top.v`,
   `hw/rtl/aes_core.v`, `hw/rtl/device_dna.v`, `hw/rtl/aes_sbox_funcs.vh` and
   `hw/rtl/hsm_ip.vh`. In the source properties, set the file type of both `.vh` files to
   **Verilog Header**; otherwise Vivado tries to compile them as modules on their own and fails.
   For a real (non-demo) build, regenerate `hsm_ip.vh` with your own secret first
   ([9.7](09-week2-ip-protection.md#97-the-designer-tool-ip_protectpy)).

2. **Block design.** *Create Block Design*, add the **Zynq UltraScale+ MPSoC** IP and run
   **Run Block Automation**. With a board file selected, this applies the KV260's processor
   configuration: memory, clocks and peripherals.

3. **Add the HSM.** Drag `hsm_top.v` from the source list into the diagram. Vivado creates a
   *module reference*, a block made directly from your RTL without packaging it as IP. Because
   the ports follow the `s_axi_*` naming convention, Vivado groups them into one AXI4-Lite
   interface automatically. The two parameters (`KEY0`, `LAB_BUILD`) appear in the block's
   settings; keep `LAB_BUILD = 1` for weeks 1 to 5.

4. **Connect.** **Run Connection Automation** on `hsm_top_0/s_axi`. Choose
   `M_AXI_HPM0_FPD` as the master and `pl_clk0` as the clock. Vivado inserts an
   **AXI SmartConnect** (an interconnect that adapts the processor's full AXI4 port to the
   HSM's AXI4-Lite interface) and a **Processor System Reset** block (which produces a clean
   reset synchronized to the clock). If the processor's second master port `M_AXI_HPM1_FPD` is
   enabled but unused, either disable it in the processor settings or connect its clock input
   to `pl_clk0`; an unconnected AXI clock fails design validation.

5. **Check the clock.** In the processor settings, *Clock Configuration → Output Clocks → PL
   Fabric Clocks*, `PL0` should be 100 MHz.

6. **Check the address.** In the **Address Editor**, `hsm_top_0` should be at
   `0xA000_0000` with a range of 4K. This is the physical address software will use. If Vivado
   chose a different address, change it here, or update `firmware/hsm.dtsi` and the `-m`
   argument of the test program to match.

7. **Wrapper.** *Validate Design*, then right-click the block design and *Create HDL Wrapper*
   (let Vivado manage it).

8. **Enable the binary bitstream.** *Settings → Bitstream → `-bin_file`*. A normal `.bit` file
   starts with a text header (design name, date, part); the `.bin` file contains only the raw
   configuration data, which is what the FPGA manager expects.

9. **Build.** *Generate Bitstream*. This runs:
   - **synthesis**, which turns the RTL into a network of FPGA primitives (LUTs, flip-flops);
   - **implementation**, which places those primitives at real locations on the chip, routes
     the connections between them, and checks that every path meets the 100 MHz timing;
   - **bitstream generation**, which writes the configuration file.

10. **Collect the output.** The file is
    `<project>.runs/impl_1/<wrapper_name>.bin`. Copy it to `firmware/hsm.bin` in the
    repository (through a shared folder if Vivado runs on another machine).

11. **Record the baseline.** Open *Report Utilization* and note the LUT, FF and BRAM counts.
    Later weeks compare every countermeasure against these numbers.

## 7.4 The device-tree overlay: `firmware/hsm.dtsi`

```dts
/dts-v1/;
/plugin/;
```

- `/dts-v1/;` declares the device-tree source format version.
- `/plugin/;` marks the file as an **overlay**: it refers to nodes of an existing device tree
  by label (the names starting with `&`), and those references are resolved on the board when
  the overlay is applied.

```dts
&fpga_full {
    firmware-name = "hsm.bit.bin";
    resets = <&zynqmp_reset 116>;
};
```

- `&fpga_full` is the node that represents the whole PL in the KV260's device tree.
- Adding `firmware-name` to it is what makes the FPGA manager load the bitstream. The name is
  looked up in `/lib/firmware` (and the folder of the loaded application).
- `resets` names the PL reset line of the Zynq UltraScale+ reset controller (entry 116, the
  same one AMD's Kria overlay examples use). The FPGA manager holds the PL in reset while the
  bitstream is written, so the design starts from a clean state.

```dts
&amba {
    #address-cells = <2>;
    #size-cells = <2>;
```

- `&amba` is the node for the processor's main bus; memory-mapped devices are placed under it.
- `#address-cells = <2>` and `#size-cells = <2>` say that addresses and sizes in child nodes
  are written as two 32-bit numbers each, i.e. as 64-bit values. The Zynq UltraScale+ has a
  64-bit address space.

```dts
    clocking0: clocking0 {
        compatible = "xlnx,fclk";
        #clock-cells = <0>;
        clocks = <&zynqmp_clk 71>;              /* PL0_REF */
        assigned-clocks = <&zynqmp_clk 71>;
        assigned-clock-rates = <99999001>;      /* ~100 MHz */
        clock-output-names = "fabric_clk";
    };
```

This node turns on `pl_clk0`, the clock the HSM runs on.

- `compatible = "xlnx,fclk"` selects AMD's driver for PL clocks, which keeps the clock enabled
  for as long as the node exists.
- Clock number 71 of the Zynq UltraScale+ clock controller is `PL0_REF`, the source of
  `pl_clk0`.
- `assigned-clock-rates` sets its frequency. The clock is produced by dividing a PLL frequency
  by whole numbers, so the achievable frequency is slightly below 100 MHz; `99999001` is the
  value AMD's own Kria overlay examples use for a 100 MHz PL clock.

```dts
    hsm: hsm@a0000000 {
        compatible = "generic-uio";
        reg = <0x0 0xa0000000 0x0 0x1000>;
        clocks = <&zynqmp_clk 71>;
    };
};
```

The node for the HSM itself.

- `hsm@a0000000`: the node name, by convention followed by its address.
- `compatible = "generic-uio"`: the driver name. If the UIO driver is configured to accept
  this name (section 7.9), Linux creates `/dev/uioN` for the HSM.
- `reg = <0x0 0xa0000000 0x0 0x1000>`: the register window, as a 64-bit address (`0x0`,
  `0xa0000000`) followed by a 64-bit size (`0x0`, `0x1000` = 4 KB). This must match the Vivado
  Address Editor.
- `clocks`: the clock the device needs, so the kernel keeps it running.

## 7.5 `firmware/shell.json` and `firmware/Makefile`

```json
{
    "shell_type" : "XRT_FLAT",
    "num_slots": "1"
}
```

Tells `dfx-mgr` that this is a *flat* design: one complete bitstream for the whole PL, not a
partially reconfigurable design with several slots.

```make
OUT := out/hsm

all: $(OUT)/hsm.dtbo $(OUT)/shell.json $(OUT)/hsm.bit.bin

$(OUT):
	mkdir -p $(OUT)

# -@ keeps symbols so overlay references (&fpga_full, &amba) resolve on the board
$(OUT)/hsm.dtbo: hsm.dtsi | $(OUT)
	dtc -@ -I dts -O dtb -o $@ $<

$(OUT)/shell.json: shell.json | $(OUT)
	cp $< $@

$(OUT)/hsm.bit.bin: | $(OUT)
	@if [ -f hsm.bit.bin ]; then cp hsm.bit.bin $@; \
	elif [ -f hsm.bin ]; then cp hsm.bin $@; \
	else echo "ERROR: hsm.bin not found. Copy the Vivado .bin output here as hsm.bin."; exit 1; fi
```

- `all` builds the three files of the package.
- `| $(OUT)` is an *order-only prerequisite*: the folder must exist, but a change to the folder
  does not force the files to be rebuilt.
- `dtc` is the device-tree compiler:
  - `-@` keeps the symbol information needed to resolve labels such as `&fpga_full` against the
    board's device tree when the overlay is applied;
  - `-I dts` means the input is source text;
  - `-O dtb` means the output is a binary blob;
  - `-o $@` writes to the target file, and `$<` is the first prerequisite, `hsm.dtsi`.
- The bitstream rule accepts the Vivado output named either `hsm.bin` or `hsm.bit.bin` and
  copies it under the name `xmutil` expects. If neither exists, it stops with a message. The
  leading `@` keeps `make` from printing the shell command itself.

## 7.6 Building the package and the test program

On Ubuntu, from the repository root:

```bash
sudo apt install -y device-tree-compiler gcc-aarch64-linux-gnu make
#   device-tree-compiler  : provides dtc, which compiles hsm.dtsi into hsm.dtbo
#   gcc-aarch64-linux-gnu : a cross-compiler that runs on the PC and produces ARM64 programs
#   make                  : runs the Makefiles

make firmware
#   runs firmware/Makefile; result: firmware/out/hsm/{hsm.bit.bin, hsm.dtbo, shell.json}

make sw
#   runs "make cross" in sw/; result: sw/hsm_test, a static ARM64 program
```

## 7.7 Copying to the board

With the board and the PC on the same network:

```bash
scp -r firmware/out/hsm sw/hsm_test petalinux@<board-ip>:~/
#   scp          : copy files over SSH
#   -r           : copy the hsm folder with everything inside it
#   petalinux@   : the user on the board (the default user of PetaLinux images)
#   <board-ip>   : the board's address; on the board, "ip -4 addr show" prints it
#   :~/          : the destination, the user's home folder on the board
```

## 7.8 Loading and testing on the board

```bash
sudo mkdir -p /lib/firmware/xilinx
#   -p : create parent folders if needed, and do not complain if the folder already exists

sudo cp -r ~/hsm /lib/firmware/xilinx/
#   -r : copy the folder recursively; result: /lib/firmware/xilinx/hsm/

sudo xmutil listapps
#   lists the PL applications dfx-mgr knows about; "hsm" should appear

sudo xmutil unloadapp
#   unloads the currently loaded PL application, if any; only one can be active at a time

sudo xmutil loadapp hsm
#   writes hsm.bit.bin into the PL and applies hsm.dtbo (enables the clock, adds the device)

chmod +x ~/hsm_test
#   +x : mark the file as executable (scp does not always keep this bit)

sudo ~/hsm_test -m 0xA0000000 -i
#   -m 0xA0000000 : access the registers through /dev/mem at this physical address
#   -i            : print the 96-bit chip ID (24 hex digits) and exit
```

Since week 2 the HSM starts **locked** after every load. Copy the printed chip ID to the PC
(the "designer" side) and compute this chip's unlock code there:

```bash
python3 tools/ip_protect.py unlock <chip ID>
#   unlock    : compute AES(METER_KEY, 0x00000000 || chip ID); prints 32 hex digits
#   <chip ID> : the 24 hex digits printed by hsm_test -i
#   (add --secret FILE before "unlock" if the bitstream was built with your own secret)
```

Back on the board:

```bash
sudo ~/hsm_test -m 0xA0000000 -u <code> -n 10000
#   -u <code> : unlock with the 32 hex digits from ip_protect.py before testing
#   -n 10000  : number of random encrypt/decrypt round trips
```

The code belongs to this chip only; another KV260 has another ID and needs its own code. A
successful run goes through T0 (unlock) and tests T1 to T9 (T10 only with `-z`) and ends with
`RESULT: ALL TESTS PASSED`. Note the `LAB_CYCLES` values (11 and 22) and the microseconds per
round trip; they complete the week 1 baseline.

To check the watermark of the running design, dump the region and verify it on the PC:

```bash
sudo ~/hsm_test -m 0xA0000000 -w > wm.txt
#   -w      : print the 256 words of 0x400-0x7FC as "ADDR VALUE" lines and exit
#   > wm.txt: save the output in a file instead of printing it; copy it to the PC with scp

python3 tools/ip_protect.py verify wm.txt --customers customers.txt
#   verify             : look for our author mark, then for a customer fingerprint
#   --customers FILE   : one licensee name per line, the names used with "gen --customer"
```

To run the destructive zeroize test and then restore the device:

```bash
sudo ~/hsm_test -m 0xA0000000 -n 0 -z
#   -n 0 : skip the random test
#   -z   : run the zeroize test; afterwards the HSM refuses every command

sudo xmutil unloadapp && sudo xmutil loadapp hsm
#   reloading the bitstream resets the PL, which is the only way out of ZEROIZED
#   && : run the second command only if the first one succeeded
```

If `xmutil` is not available on the image, `fpgautil` does the same job:

```bash
sudo fpgautil -b /lib/firmware/xilinx/hsm/hsm.bit.bin -o /lib/firmware/xilinx/hsm/hsm.dtbo
#   -b : the bitstream to load into the PL
#   -o : the device-tree overlay to apply after loading
```

## 7.9 Optional: using UIO instead of `/dev/mem`

The overlay marks the HSM as `generic-uio`, but the UIO driver only takes such devices when the
kernel is told to. That is done with a kernel command-line parameter.

```bash
cat /proc/cmdline | tr ' ' '\n' | grep uio
#   cat /proc/cmdline : print the command line the kernel was booted with
#   tr ' ' '\n'       : replace spaces with newlines, so each parameter is on its own line
#   grep uio          : show only lines containing "uio"
```

If this prints `uio_pdrv_genirq.of_id=generic-uio`, the parameter is set. Load the overlay and
look for the device:

```bash
ls /dev/uio*
#   lists UIO device files; the HSM appears as one of them

cat /sys/class/uio/uio*/name
#   prints the name of each UIO device, to find which number belongs to the HSM

sudo ~/hsm_test -d /dev/uio0 -n 10000
#   -d /dev/uio0 : use this UIO device (replace 0 with the number found above)
```

If the parameter is missing, it has to be added to the boot arguments of the PetaLinux image
(`petalinux-config` → *DTG Settings* → *Kernel Bootargs*), which means rebuilding the image.
For week 1 the `/dev/mem` path is sufficient.

## 7.10 Optional: the static PetaLinux flow

Instead of loading the design at runtime, the bitstream and device tree can be built into the
boot image. On the KV260 this is less convenient, because the board boots from its on-board
flash firmware, and every hardware change requires rebuilding and redeploying the image.
`sw/system-user.dtsi.snippet` contains the device-tree node for this flow:

```dts
&hsm_top_0 {
    compatible = "generic-uio";
};
```

It goes into `project-spec/meta-user/recipes-bsp/device-tree/files/system-user.dtsi`.
`hsm_top_0` must match the label PetaLinux generated in
`components/plnx_workspace/device-tree/device-tree/pl.dtsi`, and the kernel command line needs
the same `uio_pdrv_genirq.of_id=generic-uio` parameter as in section 7.9.

## 7.11 Troubleshooting

| Symptom | Likely cause | What to check |
|---|---|---|
| `xmutil loadapp hsm` fails | file names do not match, or the overlay does not compile against the board's tree | `ls /lib/firmware/xilinx/hsm/`; `sudo dmesg \| tail -30` for kernel messages |
| The board freezes when `hsm_test` starts | no design loaded in the PL, so nothing answers at `0xA0000000` | run `xmutil loadapp hsm` first; check that it reported success |
| `ID = 0x00000000` or another wrong value | wrong address, or a different design is loaded | Vivado Address Editor vs. `-m` argument and `reg` in `hsm.dtsi` |
| `open /dev/mem: Permission denied` | not running as root | use `sudo` |
| `timeout waiting for DONE` | clock not running or design held in reset | the `clocking0` node in the overlay; PL0 = 100 MHz in Vivado |
| `HSM is LOCKED` at start | normal after every load since week 2 | `-i`, then `ip_protect.py unlock`, then `-u <code>` |
| `wrong unlock code` | code computed for another chip ID, or with another secret than the one the bitstream was built with | rerun `-i`; use the same `--secret` as for `gen` |
| `HSM is zeroized` at start | a previous run used `-z`, three wrong unlock codes, or the HSM detected a fault | `xmutil unloadapp && xmutil loadapp hsm` |
| `fault detected (illegal state or stuck core)` | the HSM saw an impossible state and zeroized itself; on a correct bitstream this should never happen in normal use | reload the bitstream; if it repeats, check timing closure in the Vivado implementation report |
| `open failed: HSM already in use by another process` | another program has the HSM open (or a test is still running) | wait for it to finish; the lock is released automatically when that program exits |
| Vivado validation error about an AXI clock | an enabled but unused PS AXI port | disable `M_AXI_HPM1_FPD` or clock it from `pl_clk0` |

In the `dmesg` command, `|` sends the output of `dmesg` (the kernel's message log) to `tail`,
and `-30` keeps only the last 30 lines, where messages about the most recent load appear.
