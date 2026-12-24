# SPDX-License-Identifier: BSD-2-Clause
# A person's first hour on a new installation, up to a package (roadmap, M4 and M5).
PATH=/sbin:/bin:/usr/sbin:/usr/bin:/usr/local/sbin:/usr/local/bin; export PATH
HOME=/root; export HOME
sleep 20
# A step that hangs must not take the measurement with it. 124 is its status then.
# -f: without it, timeout also waits for the daemons that a step leaves behind.
# After 20 minutes the remaining steps are skipped, so that the results still get out.
limit=120
last=$(($(date +%s) + 1200))
step() {
	echo "== $*"
	if [ "$(date +%s)" -ge "$last" ]; then echo "-- skipped"; return; fi
	timeout -f -k 5 "$limit" "$@" </dev/null
	echo "-- $?"
}

step date
step uname -a
step ps auxww
step top -b -d1
step vmstat
step df -h
step mount
step swapinfo
step dmesg
step kldstat
step sockstat
step netstat -rn
step netstat -an
step ifconfig
step gpart show
step geom disk list
step devinfo
step pciconf -l
step service -e
step pw useradd person -m -s /bin/sh
step su -l person -c 'id; ls -la; vi -c q /etc/motd; crontab -l'
step ssh-keygen -q -t ed25519 -N '' -f /root/.ssh/id_ed25519
cp /root/.ssh/id_ed25519.pub /root/.ssh/authorized_keys
echo 'PermitRootLogin yes' >> /etc/ssh/sshd_config
step service sshd restart
step script -q /dev/null ssh -tt -o StrictHostKeyChecking=no root@localhost 'tty; w; stty -a'
# Typed slowly: a login throws away what was typed before its shell was ready.
step sh -c '{ sleep 20; echo tty; sleep 5; echo exit; sleep 5; } | script -q /dev/null login -f root'
step service cron restart
step sh -c 'cd /tmp && tar -czf etc.tgz /etc && tar -tzf etc.tgz | wc -l && find / -xdev -name "*.conf" | sort | tail -1'
step jail -c name=j path=/ host.hostname=j command=/bin/hostname
step ping -c 2 10.0.2.2
step host pkg.freebsd.org
step fetch -o /dev/null https://pkg.freebsd.org/FreeBSD:16:amd64/latest/meta.conf
ASSUME_ALWAYS_YES=yes IGNORE_OSVERSION=yes; export ASSUME_ALWAYS_YES IGNORE_OSVERSION
# An emulated machine needs several minutes to read the catalogue.
limit=600
step pkg install -r FreeBSD-ports tree
limit=120
step tree -L 1 /
step pkg info
step pkg delete tree

pkill -TERM -x dtrace
while pgrep -x dtrace >/dev/null; do sleep 1; done
# The results leave on a disk of their own. The console is slow, and others write to it.
tar -cf /dev/vtbd1 -C /mnt trace dtrace.log scenario.log
sysctl kern.consmute=1
{ echo; echo "KB: begin"; echo "KB: end $?"; } > /dev/console
