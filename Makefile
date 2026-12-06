# Top-level shortcuts. See README.md for the full flow.
RTL := hw/rtl/hsm_top.v hw/rtl/aes_core.v hw/rtl/device_dna.v
TB  := hw/tb/tb_hsm_top.v
IP  := tools/ip_protect.py
# Unlock code of the simulated chip, computed by the designer tool (not by the RTL)
CODE = $(shell python3 $(IP) unlock 0123456789ABCDEF13579BDF)

all: sim

sbox:
	python3 tools/gen_sbox.py

# Lab build (with vector check), then production build
ip:
	python3 $(IP) gen

sim: $(RTL) $(TB) hw/rtl/aes_sbox_funcs.vh hw/rtl/hsm_ip.vh
	mkdir -p build
	iverilog -g2012 -I hw/rtl -DUNLOCK_CODE=128\'h$(CODE) -o build/sim $(TB) $(RTL)
	cd build && vvp -n sim | tee sim_lab.log
	python3 tools/check_vectors.py build/vectors.txt
	echo demo > build/customers.txt
	python3 $(IP) verify build/wm_dump.txt --customers build/customers.txt
	iverilog -g2012 -I hw/rtl -DUNLOCK_CODE=128\'h$(CODE) -Ptb_hsm_top.LAB=0 -o build/sim_prod $(TB) $(RTL)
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

.PHONY: all sbox ip sim sw firmware clean
