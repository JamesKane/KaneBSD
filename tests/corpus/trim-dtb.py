#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause
"""Cuts each blob to where its strings end. QEMU's virt machines pad theirs to 1 MiB."""
import struct, sys
for p in sys.argv[1:]:
    b=bytearray(open(p,'rb').read()); h=struct.unpack('>10I',b[:40]); end=h[3]+h[8]
    b[4:8]=struct.pack('>I',end); open(p,'wb').write(b[:end])
