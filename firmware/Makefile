# Builds the xmutil/dfx-mgr package: out/hsm/{hsm.bit.bin, hsm.dtbo, shell.json}
# Copy the .bin produced by Vivado (-bin_file) into this folder as hsm.bin first.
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

clean:
	rm -rf out

.PHONY: all clean
