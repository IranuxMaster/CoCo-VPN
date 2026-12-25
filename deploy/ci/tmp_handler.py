"""Temporary: names the signal handler and the faulting code seen in the kernel trace. Usage: tmp_handler.py LIB"""
import bisect, subprocess, sys
rows = [(int(f[0], 16), f[2]) for f in (l.split(None, 2) for l in subprocess.run(['nm', '-n', sys.argv[1]], capture_output=True, text=True).stdout.splitlines()) if len(f) == 3 and f[1] in 'tT']
print(sys.argv[1], len(rows), 'functions')
for a, n in rows:
    if 'igtramp' in n:
        i = bisect.bisect(rows, (a - 0x26fd6, '~')) - 1
        print(hex(a), n, '<- handler page offset %03x;' % (a & 0xfff), 'handler - 0x26fd6 is', rows[i][1], '+', hex(a - 0x26fd6 - rows[i][0]))
