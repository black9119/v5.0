#!/bin/sh
cd /var/jb/Applications/Runner.app || exit 1
timeout -s KILL 8 ./Runner > /var/tmp/run.out 2>&1
echo "rc=$?"
echo "lines:"
wc -l < /var/tmp/run.out
echo "head:"
head -40 /var/tmp/run.out
