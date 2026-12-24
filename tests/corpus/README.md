# The machine graph's corpus

What firmware says of machines, for the host tests of `machine/`. Each `*.graph` file is what the graph of one machine must read as. `KANE_EXPECT=write swift test --package-path machine` writes them again: read the difference before keeping it.

Commands run from the repository's root, with QEMU 11.1.3 and Fedora's `edk2` firmware. `rng-seed` in the devicetrees' `/chosen` differs at each run.

## QEMU's machines: devicetrees

```sh
qemu-system-aarch64 -machine virt,dumpdtb=tests/corpus/arm64-virt.dtb,gic-version=3 -cpu neoverse-n1 -smp 4 -m 2G -display none
qemu-system-aarch64 -machine virt,dumpdtb=tests/corpus/arm64-virt-el2.dtb,gic-version=3,virtualization=on -cpu neoverse-n1 -smp 4 -m 2G -display none
qemu-system-riscv64 -machine virt,dumpdtb=tests/corpus/riscv64-virt.dtb,acpi=off -cpu max -smp 4 -m 2G -display none
python3 -I tests/corpus/trim-dtb.py tests/corpus/{arm64-virt,arm64-virt-el2,riscv64-virt}.dtb
```

## QEMU's machines: ACPI

`dump-acpi.py` starts the machine with no disk, waits until the firmware has nothing to start, saves 2 GiB of its memory and keeps the tables. A `.acpi` file is a run of records: address (64 bits), length (32 bits), little-endian, then the bytes. The first is the root pointer. The DSDT and FACS are left out.

```sh
export TMPDIR=$PWD/build/tmp
E=/usr/share/edk2
CODE=$E/ovmf/OVMF_CODE.fd VARIABLES=$E/ovmf/OVMF_VARS.fd python3 -I tests/corpus/dump-acpi.py build/tmp/acpi \
  tests/corpus/amd64-q35.acpi 0 qemu-system-x86_64 -machine q35 -accel kvm -accel tcg -cpu max
CODE=$E/aarch64/QEMU_EFI-pflash.raw VARIABLES=$E/aarch64/vars-template-pflash.raw python3 -I tests/corpus/dump-acpi.py build/tmp/acpi \
  tests/corpus/arm64-virt.acpi 0x40000000 qemu-system-aarch64 -machine virt,gic-version=3 -cpu neoverse-n1
CODE=$E/aarch64/QEMU_EFI-pflash.raw VARIABLES=$E/aarch64/vars-template-pflash.raw python3 -I tests/corpus/dump-acpi.py build/tmp/acpi \
  tests/corpus/arm64-virt-el2.acpi 0x40000000 qemu-system-aarch64 -machine virt,gic-version=3,virtualization=on -cpu neoverse-n1
```

## Boards

Compiled from FreeBSD's copy of the devicetree sources, `sys/contrib/device-tree` (from the Linux kernel's `dts`), at the revision in `.freebsd-revision`. Each source and each file it includes offers MIT or BSD-2-Clause besides GPL, and they are used under that.

| File | Source | Licence of the source and its includes |
|---|---|---|
| `board-armada-3720-espressobin.dtb` | `src/arm64/marvell/armada-3720-espressobin.dts` (Marvell, Globalscale ESPRESSOBin) | GPL-2.0+ OR MIT; `gpio.h`: GPL-2.0 OR BSD-2-Clause |
| `board-armada-388-gp.dtb` | `src/arm/marvell/armada-388-gp.dts` (Marvell Armada 388 GP) | each offers MIT or BSD besides GPL |

The notices and the licence are in [`LICENSE-boards`](LICENSE-boards).

**These are the only two.** Of the 64-bit boards in FreeBSD's `sys/modules/dtb` (60), the ESPRESSOBin alone includes no file that is GPL only; of the 32-bit ones (45), the Armada 388 GP alone. The others include a `dt-bindings` header, or a `.dtsi`, under GPL only.

There is no `dtc` on the build machine, so FreeBSD's own (BSD-licensed) was built:

```sh
export TMPDIR=$PWD/build/tmp
mkdir -p build/tmp/dtc && cd build/tmp/dtc
printf '#include <ctype.h>\nstatic inline int digittoint(int c) { return isdigit(c) ? c - 48 : isxdigit(c) ? (c | 32) - 87 : 0; }\n' > shim.h
S=../../../../freebsd-src/usr.bin/dtc
g++ -std=c++17 -O1 -DNDEBUG -fno-rtti -fno-exceptions -include $PWD/shim.h $S/{dtc,input_buffer,string,dtb,fdt,checking}.cc -o dtc
cd ../../..
D=../freebsd-src/sys/contrib/device-tree
for s in arm64/marvell/armada-3720-espressobin arm/marvell/armada-388-gp; do
  cpp -E -nostdinc -undef -D__DTS__ -x assembler-with-cpp -I $D/include $D/src/$s.dts |
    build/tmp/dtc/dtc -I dts -O dtb -o tests/corpus/board-${s##*/}.dtb
done
```
