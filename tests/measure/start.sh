# SPDX-License-Identifier: BSD-2-Clause
# Run by init before /etc/rc. Starts the trace and lets the boot go on.
PATH=/sbin:/bin:/usr/sbin:/usr/bin; export PATH
mount -t tmpfs tmpfs /mnt
daemon -f -o /mnt/dtrace.log dtrace -s /kb/contract.d -o /mnt/trace
n=0; until [ -s /mnt/trace ] || [ $n -ge 600 ]; do sleep 1; n=$((n + 1)); done
exit 0
