#!/usr/bin/env python3
"""Check (plaintext, ciphertext) pairs from the simulation against an independent AES."""
import sys

try:
    from Crypto.Cipher import AES          # pycryptodome from pip
except ImportError:
    from Cryptodome.Cipher import AES      # Debian/Ubuntu package python3-pycryptodome

KEY = bytes.fromhex("000102030405060708090a0b0c0d0e0f")


def main():
    path = sys.argv[1] if len(sys.argv) > 1 else "vectors.txt"
    aes = AES.new(KEY, AES.MODE_ECB)
    total = bad = 0
    with open(path) as f:
        for line in f:
            pt, ct = line.split()
            total += 1
            if aes.encrypt(bytes.fromhex(pt)).hex() != ct.lower():
                bad += 1
                if bad <= 5:
                    print("MISMATCH:", pt, ct)
    print(f"{total} vectors checked, {bad} mismatches")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
