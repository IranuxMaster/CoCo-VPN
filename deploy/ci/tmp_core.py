"""Temporary: prints what a core file says about the thread that died. Usage: tmp_core.py CORE SYMBOLS_DIR"""
import bisect, os, re, struct, subprocess, sys
core = open(sys.argv[1], 'rb'); symdir = sys.argv[2]
def at(o, n): core.seek(o); return core.read(n)
h = at(0, 64); phoff = struct.unpack_from('<Q', h, 32)[0]; phn = struct.unpack_from('<H', h, 56)[0]
loads, notes = [], b''
for i in range(phn):
    t, fl, off, va, pa, fs, ms, al = struct.unpack('<IIQQQQQQ', at(phoff + 56 * i, 56))
    if t == 1: loads.append((va, fs, off))
    if t == 4: notes += at(off, fs)
def mem(a, n):
    for va, fs, off in loads:
        if va <= a < va + fs: return at(off + a - va, min(n, va + fs - a))
    return b''
def q(a):
    b = mem(a, 8); return struct.unpack('<Q', b)[0] if len(b) == 8 else None
threads, info, files, p = [], None, [], 0
while p + 12 <= len(notes):
    ns, ds, ty = struct.unpack_from('<III', notes, p); p += 12 + (ns + 3 & ~3); d = notes[p:p + ds]; p += ds + 3 & ~3
    if ty == 1 and ds >= 328: threads.append((struct.unpack_from('<I', d, 32)[0], struct.unpack_from('<Q', d, 24)[0], struct.unpack_from('<27Q', d, 112)))
    if ty == 0x53494749: info = d
    if ty == 0x46494c45:
        c, pg = struct.unpack_from('<QQ', d); names = d[16 + 24 * c:].split(b'\0')
        files = [(*struct.unpack_from('<QQQ', d, 16 + 24 * i), names[i].decode()) for i in range(c)]
        files = [(a, b, o * pg, n) for a, b, o, n in files]
R = 'r15 r14 r13 r12 rbp rbx r11 r10 r9 r8 rax rcx rdx rsi rdi orig_rax rip cs eflags rsp ss fs_base gs_base ds es fs gs'.split()
syms = {}
def table(name):
    if name in syms: return syms[name]
    path = os.path.join(symdir, name); t = []; segs = []
    if os.path.exists(path):
        for l in subprocess.run(['nm', '-n', path], capture_output=True, text=True).stdout.splitlines():
            f = l.split(None, 2)
            if len(f) == 3: t.append((int(f[0], 16), f[2]))
        for l in subprocess.run(['readelf', '-lW', path], capture_output=True, text=True).stdout.splitlines():
            m = re.match(r'\s+LOAD\s+(\S+)\s+(\S+)\s+\S+\s+(\S+)', l)
            if m: segs.append(tuple(int(x, 16) for x in m.groups()))
    syms[name] = (t, segs, path); return syms[name]
def where(x):
    for a, b, o, n in files:
        if a <= x < b:
            fo = x - a + o; name = n.split('/')[-1]; t, segs, path = table(name); va = fo
            for so, sv, sz in segs:
                if so <= fo < so + sz: va = fo - so + sv
            i = bisect.bisect(t, (va, '\x7f' * 9)) - 1
            s = f'{t[i][1]}+{va - t[i][0]:#x}' if i >= 0 else ''
            if t and len(t) < 3000 and va:
                r = subprocess.run(['go', 'tool', 'addr2line', path], input=f'{va:#x}\n', capture_output=True, text=True).stdout.split('\n')
                s += ' go:' + ' '.join(r[:2])
            return f'{name}+{va:#x} {s}'
    return None
def show(x): return where(x) or ('mapped memory' if mem(x, 1) else 'unmapped or not dumped')
if info: print('siginfo: signo %d errno %d code %d' % struct.unpack_from('<iii', info), 'address', hex(struct.unpack_from('<Q', info, 16)[0]))
tid, held, regs = threads[0]; r = dict(zip(R, regs))
print(f'dying thread {tid}, blocked signals {held:#x}; process has {len(threads)} threads')
print(' '.join(f'{k}={v:#x}' for k, v in r.items()))
print('rip', show(r['rip'])); print('code at rip', mem(r['rip'], 16).hex())
g = q(r['fs_base'] + 16)
print('TLS_SLOT_APP', hex(g) if g is not None else None)
for label, a in (('TLS g', g), ('r14 as g', r['r14'])):
    if a and mem(a, 64):
        w = struct.unpack('<8Q', mem(a, 64)); print(label, 'stack.lo/hi, guards, panic, defer, m:', *(hex(x) for x in w[:7]))
        if mem(w[6], 8): print('   m', hex(w[6]), where(w[6]) or 'heap', 'm.g0', hex(q(w[6])), where(q(w[6])) or 'heap')
print('Go libraries:', sorted({n.split('/')[-1] for *_, n in files if re.search(r'wg-go|ck-ovpn|ovpn|rsapss|gojni', n)}))
stack = mem(r['rsp'], 96 * 1024); shown = 0
for i in range(0, len(stack) - 7, 8):
    a = r['rsp'] + i
    s, e, c = struct.unpack_from('<iii', stack, i) if i + 12 <= len(stack) else (0, 0, 0)
    if s in (11, 23) and e == 0 and c in (-6, 1, 2, 128) :
        uc = a - 304
        rip, rsp, r14 = q(uc + 168), q(uc + 160), q(uc + 88)
        if rip and where(rip): print(f'SIGNAL FRAME at {a:#x}: signal {s} code {c} sender {struct.unpack_from("<i", stack, i + 16)[0]} interrupted {show(rip)} rsp={rsp:#x} r14={r14:#x}')
    x = struct.unpack_from('<Q', stack, i)[0]
    if shown < 45:
        w = where(x)
        if w and not re.search(r'\.(ttf|dat|apk|oat|art)', w): print(f'  stack+{i:#x}: {w}'); shown += 1
print('--- other threads')
for tid, held, regs in threads[1:]:
    w = where(regs[16]) or '?'
    m = [where(struct.unpack_from('<Q', s, j)[0]) for s in [mem(regs[19], 1200)] for j in range(0, len(s) - 7, 8)]
    m = [x for x in m if x and re.search('wg-go|ck-ovpn', x)][:3]
    print(tid, w, '|', '; '.join(m))
