#!/usr/bin/env python3
"""Idempotent VICIdial source patches for gateway-style stereo recording (MEETME or CONFBRIDGE).
Patches the live files AND the /usr/src/astguiclient/trunk copies that exist (install.pl / upgrade copies trunk over live files).
  1) agi-VDAD_ALL_outbound.agi (auto-dial): drop  && ($conf_engine eq "CONFBRIDGE")  on the stereo lines
  2) agi-VDAD_ALL_inbound.agi  (inbound):   same gate removed on its stereo lines
  3) vdc_db_query.php line ~8141 (manual dial): if ( $row[0] == 'CONFBRIDGE' )  ->  if ( 1 )
Usage:  python3 patch_vicidial_sources.py            # apply
        python3 patch_vicidial_sources.py --check    # report only, change nothing (exit 1 if anything is still gated)
Env VCC_ROOT=/some/prefix lets you test against a fake tree. Backups of every changed file go to $VCC_ROOT/root/vcc_reapply_backup/<ts>/.
"""
import os, re, shutil, subprocess, sys, time
R = os.environ.get('VCC_ROOT', '')
CHECK = '--check' in sys.argv
TS = time.strftime('%Y%m%d%H%M%S'); BK = R + '/root/vcc_reapply_backup/' + TS
GATE = re.compile(r'(\(\$stereo_recording =~ /CUSTOMER/i\)) && \(\$conf_engine eq "CONFBRIDGE"\)')
MARK = b"if ( 1 ) // VCC: manual-dial stereo no longer requires conf_engine=CONFBRIDGE (MixMonitor r()/t() works under MEETME too)"
pending = 0; problems = 0

def backup(p):
    os.makedirs(BK, exist_ok=True); shutil.copy2(p, BK + '/' + p.replace('/', '_'))

def lint(cmd, path):
    if shutil.which(cmd[0]) is None:
        print('  !! %s not installed - cannot syntax-check %s, NOT patched' % (cmd[0], path)); return False
    return subprocess.call(cmd + [path], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL) == 0

def agi(p):
    global pending, problems
    s = open(p).read(); t, n = GATE.subn(r'\1', s)
    if not n: print('AGI ok (already patched):', p); return
    pending += 1
    if CHECK: print('AGI STILL GATED (%d lines):' % n, p); return
    backup(p); open(p + '.vccnew', 'w').write(t)
    if not lint(['perl', '-c'], p + '.vccnew'): os.remove(p + '.vccnew'); problems += 1; print('AGI perl check failed, NOT patched:', p); return
    os.chmod(p + '.vccnew', os.stat(p).st_mode); os.replace(p + '.vccnew', p); pending -= 1; print('AGI patched (%d lines):' % n, p)

def web(p):
    """Finds the manual-dial gate by CONTEXT (the identical line near the confbridge table code has no 'stereo' after it),
    so it works on any VICIdial build, not only when the gate sits on line 8141."""
    global pending, problems
    L = open(p, 'rb').read().split(b'\n')
    gate = [i for i, l in enumerate(L) if l.strip() == b"if ( $row[0] == 'CONFBRIDGE' )"
            and any(b'stereo' in x.lower() for x in L[i + 1:i + 41])]
    done = [i for i, l in enumerate(L) if l.strip() == MARK]
    if done and not gate: print('web ok (already patched):', p); return
    if len(gate) != 1:
        problems += 1; print('web: expected exactly 1 stereo gate, found %d - VICIdial build differs, NOT patched: %s' % (len(gate), p)); return
    pending += 1
    if CHECK: print('web STILL GATED (line %d):' % (gate[0] + 1), p); return
    i = gate[0]; backup(p); ind = L[i][:len(L[i]) - len(L[i].lstrip())]; L[i] = ind + MARK
    open(p + '.vccnew', 'wb').write(b'\n'.join(L))
    if not lint(['php', '-l'], p + '.vccnew'): os.remove(p + '.vccnew'); problems += 1; print('web php -l failed, NOT patched:', p); return
    os.chmod(p + '.vccnew', os.stat(p).st_mode); os.replace(p + '.vccnew', p); pending -= 1; print('web patched (line %d):' % (i + 1), p)

for p in ('/var/lib/asterisk/agi-bin/agi-VDAD_ALL_outbound.agi', '/usr/src/astguiclient/trunk/agi/agi-VDAD_ALL_outbound.agi',
          '/var/lib/asterisk/agi-bin/agi-VDAD_ALL_inbound.agi', '/usr/src/astguiclient/trunk/agi/agi-VDAD_ALL_inbound.agi'):
    if os.path.exists(R + p): agi(R + p)
for p in ('/srv/www/htdocs/agc/vdc_db_query.php', '/usr/src/astguiclient/trunk/www/agc/vdc_db_query.php'):
    if os.path.exists(R + p): web(R + p)
if os.path.isdir(BK): print('backups in', BK)
sys.exit(1 if (pending or problems) else 0)
