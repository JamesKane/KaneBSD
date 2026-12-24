#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause
"""Boots a QEMU machine with no disk until EDK2 has nothing to start, saves its memory, and
keeps the ACPI tables.

usage: python3 -I dump-acpi.py <working directory> <output> <ram base> <qemu> <argument>...

The output is a run of records: a 64-bit address and a 32-bit length, both
little-endian, then that many bytes. The first is the root pointer. The DSDT and FACS,
which the kernel does not read, are left out.
"""
import os, shutil, struct, subprocess, sys, time

work, output, base, program, arguments = sys.argv[1], sys.argv[2], int(sys.argv[3], 0), sys.argv[4], sys.argv[5:]
os.makedirs(work, exist_ok=True)
memory_file, serial = os.path.join(work, "memory"), os.path.join(work, "serial")
for name, source in (("code.fd", os.environ["CODE"]), ("variables.fd", os.environ["VARIABLES"])):
    shutil.copyfile(source, os.path.join(work, name))
    os.chmod(os.path.join(work, name), 0o644)
open(serial, "wb").close()
qemu = subprocess.Popen([program, *arguments, "-smp", "4", "-m", "2G", "-display", "none", "-net", "none",
                         "-monitor", "stdio", "-serial", "file:" + serial,
                         "-drive", "if=pflash,format=raw,readonly=on,file=" + os.path.join(work, "code.fd"),
                         "-drive", "if=pflash,format=raw,file=" + os.path.join(work, "variables.fd")],
                        stdin=subprocess.PIPE, stdout=subprocess.DEVNULL)
try:
    deadline = time.time() + 300
    while not any(text in open(serial, "rb").read() for text in (b"Shell>", b"No bootable option")):
        if time.time() > deadline or qemu.poll() is not None:
            sys.exit("the firmware did not get to its boot menu")
        time.sleep(1)
    qemu.stdin.write(f'pmemsave {base:#x} 0x80000000 "{memory_file}"\nquit\n'.encode())
    qemu.stdin.flush()
    qemu.wait(timeout=120)
finally:
    if qemu.poll() is None:
        qemu.kill()

memory = open(memory_file, "rb").read()


def at(address, length):
    offset = address - base
    return memory[offset:offset + length] if 0 <= offset <= len(memory) - length else None


def sums(data):
    return data is not None and sum(data) & 0xff == 0


def table(address):
    header = at(address, 36)
    if header is None:
        return None
    data = at(address, struct.unpack_from("<I", header, 4)[0])
    return data if sums(data) else None


found = -1
while True:
    found = memory.find(b"RSD PTR ", found + 1)
    if found < 0:
        sys.exit("no root pointer")
    rsdp = memory[found:found + 36]
    if not sums(rsdp[:20]) or rsdp[15] < 2 or not sums(rsdp):
        continue
    xsdt_address = struct.unpack_from("<Q", rsdp, 24)[0]
    xsdt = table(xsdt_address)
    if xsdt is not None and xsdt[:4] == b"XSDT":
        break

records = [(base + found, rsdp), (xsdt_address, xsdt)]
for (address,) in struct.iter_unpack("<Q", xsdt[36:]):
    data = table(address)
    if data is None:
        sys.exit(f"the table at {address:#x} is damaged")
    records.append((address, data))
with open(output, "wb") as out:
    for address, data in records:
        out.write(struct.pack("<QI", address, len(data)) + data)
print(output, "root pointer at", hex(base + found), [data[:4].decode() for _, data in records[1:]])
os.remove(memory_file)
