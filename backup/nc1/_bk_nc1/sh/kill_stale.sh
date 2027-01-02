#!/bin/sh
kill -9 42213 42216 2>/dev/null
sleep 1
ps -A -o pid,user,rss,comm | grep -i Runner
