# 12 Networking

**Purpose.** Provide sockets and the protocols behind them, packet filtering, virtual interfaces, and the configuration interfaces that FreeBSD's network tools use.

## What it replaces

FreeBSD's network stack is one of its best-known strengths, and one of its largest parts: `sys/net`, `netinet`, `netinet6`, `netipsec`, `netpfil`, `netgraph`, `netlink`, `net80211` and the socket layer in `sys/kern`. It is fast, and its behaviour on the wire is what a great many deployed systems expect.

This is the layer where **"read FreeBSD before replacing it" weighs most**. The plan is to port the protocol logic closely, keeping its authors' names, and to change the structure around it: packet ownership, object lifetimes and parsing.

| FreeBSD | Here |
|---|---|
| `struct mbuf` chains, with ownership by convention: a function consumes its argument, or does not, as its comment says | A packet is an owned value. Passing it on consumes it. A function that only looks takes it `borrowing`. A leak or a double free does not compile |
| Headers read by casting a pointer into the buffer, after a length check made somewhere earlier | A header is parsed from a byte span into a typed view, once. The parse checks length. Unaligned and split headers are the parser's problem, not each caller's |
| Protocol control blocks whose life is tracked by flags and reference counts under several locks | A connection's state is an enum. Its teardown is the gate-and-drain of [07](07-lifetimes.md) |
| The epoch rules for lock-free reads, enforced by run-time assertions | The `InEpoch` token ([05](05-execution.md)). A route or interface reference read in a section cannot leave it |
| A virtual network stack per jail, implemented by macros that swap global variables (`VNET`) | Every stack is an instance. There are no network globals to swap, because the ownership-only kernel has few globals at all |

## Packets

```swift
// [kernel] sketch
struct Packet: ~Copyable {
    // buffers: a short chain of spans. Some are kernel memory, some are file pages (sendfile),
    //          some are unmapped pages for TLS and device offload.
    // metadata: receive interface, flow hash, checksum and segmentation offload state, VLAN, tags
    borrowing func view<H: Header>(_: H.Type, at: Int) throws(ParseError) -> H.View
    mutating func prepend(_ bytes: Int) throws(Errno)
    consuming func split(at: Int) throws(Errno) -> (Packet, Packet)
}
```

What mbufs do well is kept: external storage with its own count, so that `sendfile` and zero-copy sockets send file pages without copying; unmapped pages for kernel TLS; packet tags; and per-CPU caches in the allocator. The statistics that `netstat -m` prints are rendered ([13](13-contract.md)).

## Layers

```text
 sockets        stream, datagram, raw, UNIX-domain, routing, netlink; socket buffers; accept filters
 transport      TCP (with pluggable stacks and congestion control), UDP, SCTP, raw IP
 network        IPv4, IPv6, ICMP, ND, ARP, multicast, fragments, IPsec, tunnels
 routing        tables (FIBs), next-hop objects, route sockets and netlink
 filter         pf first; ipfw, ipfilter and dummynet by measured use
 link           Ethernet, VLAN, bridge, lagg, epair, tun/tap, loopback, WireGuard; BPF taps
 interfaces     the driver interface of 08; offloads; queues; netmap later
```

### Sockets

The socket layer is contract in fine detail: option names and values, buffer sizing and low-water marks, `kqueue` and `poll` readiness, `sendmsg` control messages including descriptor passing, `SO_REUSEPORT_LB`, `accept_filter`, `sendfile`, and error codes in every corner. It is the area most worth differential testing ([14](14-verification.md)).

UNIX-domain sockets come first: the base system cannot run without them (`syslogd`, `devd`, most daemons).

### TCP

FreeBSD's TCP has a function-block interface that lets whole stacks (the default, RACK, BBR) and congestion-control algorithms be chosen per connection. We keep that interface as a method table, with the default stack and CUBIC and NewReno first.

The connection state machine is **lib** code. It is tested on the host with scripted packet exchanges, and against the stock kernel with the same scripts.

Connection state as `netstat` and `tcpdrop` see it, the `net.inet.tcp.*` settings that administrators tune, TCP information through `getsockopt`, and logging hooks are contract or are listed as absent.

### Configuration

`ifconfig` configures interfaces through socket ioctls (`SIOC*`) and, increasingly, netlink. `route` and routing daemons use routing sockets and netlink. Both carry structures whose layouts come from FreeBSD's headers.

- Each ioctl is decoded at L6 into a typed request ([13](13-contract.md)). The stack never sees an `ifreq`.
- Routing-socket messages and netlink messages are two renderings of the same events. The events are typed values raised once.
- Interface names, groups, cloning (`ifconfig create`), descriptions and capabilities follow stock.

`ifconfig` and `mount` load modules by name when a feature is absent. Those names must resolve ([15](15-modules.md)).

## Packet filters

`pf` is the most used and the first. Its rule language is compiled in userland by `pfctl`, which talks to `/dev/pf` through ioctls that carry `nvlist`s. Those are contract. Its state table, normalisation, NAT, tables and anchors are ported closely. Synchronisation and logging interfaces (`pfsync`, `pflog`) follow.

Filters attach at fixed hook points with a typed verdict: pass, drop, or consumed. A hook that neither returns the packet nor consumes it does not compile.

## Virtual stacks and jails

`GENERIC` has `VIMAGE`: a jail can have its own interfaces, routes, addresses, filter rules and sockets. Because every stack here is an instance from the start, a jail's stack is just another one, connected by `epair` or a bridge. Removing it is an ending ([07](07-lifetimes.md)): interfaces return to the parent or are destroyed, in stock's order.

## Cryptography

IPsec, kernel TLS, WireGuard, disk encryption ([11](11-storage.md)) and random numbers share one crypto framework, in the foundation's reach: sessions, requests, and drivers for hardware acceleration. Algorithms are ported from permissively licensed sources that FreeBSD already uses, each file's licence checked. They are tested against published vectors on the host. Constant-time requirements are written down for each primitive, and assembly versions are per ISA under [01](01-types.md)'s rules.

`/dev/random`, `getrandom` and `getentropy` behave as on stock, and never return before seeding.

## Order of work

1. Loopback, UNIX-domain sockets, routing sockets with no hardware.
2. Ethernet over virtio, ARP, IPv4, ICMP, UDP. Then IPv6 with neighbour discovery.
3. TCP. `pkg` can now install a package (M5).
4. BPF, so that `dhclient` and `tcpdump` work. `dhclient` is needed early.
5. `pf`, bridges, VLANs, `epair`, `tun` and `tap`.
6. Virtual stacks for jails. IPsec, kernel TLS, WireGuard, SCTP, lagg.
7. Wireless (`net80211`), netgraph, netmap, and offload to devices, by need.

## Performance

FreeBSD's stack is fast, and matching it is the hardest part of charter D12. From the start: per-CPU everything on the receive path, no shared cache line touched per packet, batching between the driver and the stack, receive-side scaling with flow affinity, and segmentation and receive offloads. Typed parsing must compile to the loads that the C does. That is checked by reading the generated code on the hot paths, and by the benchmarks of [14](14-verification.md).

## Open questions

- Which filters besides `pf` are in the first reference configuration? `ipfw` is widely used, and both are modules on stock.
- netgraph is a framework of its own with many nodes. What in base depends on it? (`ppp`, `mpd`, Bluetooth.)
- Wireless is a subsystem the size of a small stack, and its drivers often need firmware blobs and vendor code. Which chip is on the first board that needs it?
- How closely can the TCP port follow FreeBSD's source and still use owned packets? Try on the input path first.
- SCTP is in `GENERIC` as support for a module. Omit at first?
