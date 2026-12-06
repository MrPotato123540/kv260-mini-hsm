# Top-level shortcuts. See README.md for the full flow.
RTL := hw/rtl/hsm_top.v hw/rtl/aes_core.v
TB  := hw/tb/tb_hsm_top.v

all: sim

sbox:
	python3 tools/gen_sbox.py

# Lab build (with vector check), then production build
sim: $(RTL) $(TB) hw/rtl/aes_sbox_funcs.vh
	mkdir -p build
	iverilog -g2012 -I hw/rtl -o build/sim $(TB) $(RTL)
	cd build && vvp -n sim | tee sim_lab.log
	python3 tools/check_vectors.py build/vectors.txt
	iverilog -g2012 -I hw/rtl -Ptb_hsm_top.LAB=0 -o build/sim_prod $(TB) $(RTL)
	cd build && vvp -n sim_prod | tee sim_prod.log
	@grep -q "ALL TESTS PASSED" build/sim_lab.log && grep -q "ALL TESTS PASSED" build/sim_prod.log

sw:
	$(MAKE) -C sw cross

firmware:
	$(MAKE) -C firmware

clean:
	rm -rf build
	$(MAKE) -C sw clean
	$(MAKE) -C firmware clean

.PHONY: all sbox sim sw firmware clean
