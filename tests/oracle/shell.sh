# SPDX-License-Identifier: BSD-2-Clause
# The M2 exit test in small: a static shell, with processes, pipes and files.
uname -s
uname -m
for i in 1 2 3; do echo "line $i"; done | sed -n '2p'
echo $((6 * 7))
(exit 3); echo "status $?"
ls /rescue/sh /no-such-file
cat < /etc/shells | grep -c '^/'
id -u
sleep 0 & wait $!; echo "waited $?"
kill -0 1 && echo "init is here"
