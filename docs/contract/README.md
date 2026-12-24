# The measured contract

What the programs of a stock FreeBSD installation ask of their kernel, from boot to installing a package. These lists are measurements. They are written by `./kb measure [isa ...]` and never edited by hand. [13 The FreeBSD contract](../design/13-contract.md) says why they exist.

## What is run

The oracle boots to multi-user, configures its network with `dhclient`, and runs [`scenario.sh`](../../tests/measure/scenario.sh): the usual status tools, a new user, `ssh` to itself, a login on a terminal, `cron`, an archive, a jail, a name lookup, a fetch over HTTPS, and `pkg` installing and deleting a package. DTrace records it with [`contract.d`](../../tests/measure/contract.d). The network is QEMU's, and the packages come from FreeBSD's public servers.

A run takes under two minutes on amd64, which has hardware virtualization here, about eight on the emulated arm64, and about four on riscv64, which has no packages to install. The limits are 2 minutes for a step (10 for `pkg install`), 20 for the scenario and 30 for the machine.

## The lists

One line for each name, then a tab and the programs that used it.

| File | Contains |
|---|---|
| `syscall.txt` | System calls |
| `error.txt` | System calls that failed, with the `errno`. Programs depend on these too |
| `operation.txt` | Calls with a selector: `fcntl`, `_umtx_op`, `sysarch`, `procctl`, `socket`, `mmap` flags and others |
| `sysctl.txt`, `sysctl-write.txt` | Nodes read, and nodes written |
| `sysctl-missing.txt` | Names looked up that stock does not have either |
| `ioctl.txt`, `ioctl-failed.txt` | `ioctl` numbers, decoded. `ioctl-failed.txt` has those that failed at least once |
| `device.txt` | Device nodes opened |
| `mount.txt`, `module.txt` | Filesystem types mounted, and modules asked for by name |

## What they do not show

- **A lower bound.** Only what this scenario ran. Each milestone adds its own exit test.
- **The first moments.** Tracing starts from `init`'s first script, so what `init` did before that is missing.
- **QEMU's hardware.** `ichsmb`, `virtio_random` and `pvclock` are there because of the machine, not because of FreeBSD.
- **Packages on riscv64.** FreeBSD publishes none, so the `pkg` steps fail there. The fetch over HTTPS still runs. Calls that only `pkg` makes, such as `renameat` and `utimensat`, are therefore missing from its lists.
- **Small differences between runs.** Two runs on amd64 differed in one `sysctl` name of 146 and in no system call. A name that disappears in a new run is not evidence that nothing uses it.

## What they changed

- Booting to a login needs part of the network: `ifconfig`, `route` and `syslogd` use netlink, IPv4, IPv6 and UDP sockets before the prompt. That part moved from M5 to M4.
- `devmatch` loads modules during boot, so `kldload` and its relatives must give honest answers in M4, long before modules can be loaded.
- Nothing here creates a second thread, or uses System V or POSIX IPC, `ptrace`, `ktrace` or `aio`. In M4 they come after the first login.
- Nearly every small tool enters Capsicum or limits a descriptor. Capsicum is needed from the start of M4, as planned.
- Newer calls are in daily use: `exterrctl`, `kqueuex`, `pdfork`, `close_range`, `copy_file_range`, and `mmap` with guard and alignment flags.
