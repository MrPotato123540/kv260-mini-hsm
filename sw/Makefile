CC     ?= gcc
CROSS  ?= aarch64-linux-gnu-
CFLAGS ?= -O2 -Wall -Wextra -std=c11 -D_POSIX_C_SOURCE=200809L
SRCS   := hsm_test.c hsm.c

all: hsm_test

hsm_test: $(SRCS) hsm.h
	$(CC) $(CFLAGS) -o $@ $(SRCS)

# Static ARM64 binary for the KV260, independent of the board's glibc version
cross: $(SRCS) hsm.h
	$(CROSS)gcc $(CFLAGS) -static -o hsm_test $(SRCS)

clean:
	rm -f hsm_test

.PHONY: all cross clean
