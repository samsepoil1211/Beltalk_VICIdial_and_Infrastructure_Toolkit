#!/usr/bin/env python3
# vcc_sfix.py - re-align VICIdial native stereo ("S_") recordings.
# Problem: the S_ -in/-out WAVs drop silent stretches, so the two sides drift apart (up to minutes).
# Fix: time-align each side to the normal full-length mono recording of the same call (which keeps true
# wall-clock time) by re-inserting the dropped silence; rebuild stereo (left=agent=S_ "in", right=customer="out").
# Safe by design: read-only on ORIG/DB, nice/ionice, self-verifies, keeps backup of the original S_ mp3,
# falls back to leaving the file untouched. Python 3.6, stdlib + sox + lame only.
import math,os,sys,wave,subprocess,time,re,tempfile,shutil
FPS=20                       # 50 ms envelope frames
def log(msg,LOG='/var/log/vcc_sfix.log'):
    try:
        with open(LOG,'a') as f: f.write(time.strftime('%F %T ')+msg+'\n')
    except Exception: pass
def env_wav(path):
    w=wave.open(path); sr=w.getframerate(); step=sr//FPS; out=[]
    while True:
        b=w.readframes(step)
        if not b: break
        import array
        a=array.array('h'); a.frombytes(b[:len(b)//2*2]); s=a[::2]
        out.append(int(sum(abs(x) for x in s)/(len(s) or 1)))
    return out
def env_mp3(path,tmpdir):
    t=os.path.join(tmpdir,'ref.wav')
    subprocess.check_call(['sox','-q',path,'-c','1','-r','8000',t],stderr=subprocess.DEVNULL)
    e=env_wav(t); os.remove(t); return e
def lg(e): return [math.log(1+v) for v in e]
def thr_of(xl): return sorted(xl)[int(len(xl)*0.5)]+0.7
def place(x,path,W,n):
    P=[0.0]*n; xl=lg(x)
    for t in range(len(xl)):
        k=min(t//W,len(path)-1); j=t+path[k]
        if 0<=j<n: P[j]=xl[t]
    return P
def dp(x,r,lag0,mask,W,span_lo,span_hi,jump_pen=0.03,min_valid=0.35):
    xl=lg(x); rl=lg(r); nw=max(1,len(xl)//W); thr=thr_of(xl)
    if nw<=6: jump_pen=0.25
    lags=list(range(max(0,lag0-span_lo),max(lag0-span_lo,0)+span_lo+span_hi))
    n=len(lags); S=[];Wt=[]
    for k in range(nw):
        a=k*W; xs=xl[a:a+W]; w=len(xs)
        act=sum(1 for v in xs if v>thr)/float(w)
        row=[]
        for L in lags:
            j=a+L
            if j+w>len(rl): row.append(-1.0);continue
            idx=range(w) if mask is None else [t for t in range(w) if mask[j+t]]
            m=len(idx)
            if m<min_valid*w: row.append(0.0);continue
            mx=sum(xs[t] for t in idx)/m; my=sum(rl[j+t] for t in idx)/m
            num=sx=sy=0.0
            for t in idx:
                u=xs[t]-mx; v=rl[j+t]-my; num+=u*v; sx+=u*u; sy+=v*v
            row.append(num/math.sqrt((sx or 1e-9)*(sy or 1e-9)))
        S.append(row); Wt.append(min(1.0,act*3))
    best=[0.0]*n; back=[]; NEG=-1e18
    for k in range(nw):
        pref=[0]*n; arg=[0]*n; m=NEG; am=0
        for i in range(n):
            if best[i]>m: m=best[i]; am=i
            pref[i]=m; arg[i]=am
        nb=[0.0]*n; bk=[0]*n
        for i in range(n):
            stay=best[i]; jmp=pref[i]-jump_pen
            if stay>=jmp: v=stay; b=i
            else: v=jmp; b=arg[i]
            nb[i]=v+Wt[k]*S[k][i]; bk[i]=b
        best=nb; back.append(bk)
    i=max(range(n),key=lambda q:best[q]); path=[0]*nw
    for k in range(nw-1,-1,-1):
        path[k]=lags[i]; i=back[k][i]
    sc=[S[k][lags.index(path[k])] for k in range(nw)]
    return path,Wt,sc
def align_pair(a,b,r,lag0,W):
    n=len(r)
    cap=lambda x:max(80,n-len(x)-lag0+40)
    pa,wa,sa=dp(a,r,lag0,None,W,60,cap(a))
    pb,wb,sb=dp(b,r,lag0,None,W,60,cap(b))
    tha=thr_of(lg(a)); thb=thr_of(lg(b))
    for _ in range(2):
        ma=[v<thb for v in place(b,pb,W,n)]
        mb=[v<tha for v in place(a,pa,W,n)]
        pa,wa,sa=dp(a,r,lag0,ma,W,60,cap(a))
        pb,wb,sb=dp(b,r,lag0,mb,W,60,cap(b))
    return (pa,wa,sa),(pb,wb,sb)
def quality(wt,sc):
    w=sum(wt)
    return (sum(a*b for a,b in zip(wt,sc))/w) if w>0 else 0.0
def plan(x,path,W,base):
    """insertions [(frame_in_x, n_frames)] plus lead silence frames (path[0]-base)"""
    xl=lg(x); n=len(xl); ins=[]
    sm=[sum(xl[max(0,i-2):i+3])/len(xl[max(0,i-2):i+3]) for i in range(n)]
    for k in range(1,len(path)):
        d=path[k]-path[k-1]
        if d>0:
            lo=(k-1)*W+W//2; hi=min(n-1,k*W+W//2)
            pos=min(range(lo,hi+1),key=lambda i:sm[i])
            ins.append((pos,d))
    return path[0]-base,ins
def build_wav(src,dst,lead,ins,total_frames):
    w=wave.open(src); p=w.getparams(); data=w.readframes(w.getnframes()); w.close()
    spf=p.framerate//FPS*p.sampwidth*p.nchannels      # bytes per 50 ms frame
    out=[b'\0'*(lead*spf)]; cur=0
    for pos,d in ins:
        b=pos*spf
        out.append(data[cur:b]); out.append(b'\0'*(d*spf)); cur=b
    out.append(data[cur:])
    buf=b''.join(out); need=total_frames*spf
    if len(buf)<need: buf+=b'\0'*(need-len(buf))
    o=wave.open(dst,'wb'); o.setparams(p); o.writeframes(buf); o.close()
def ts_of(name):
    m=re.search(r'(\d{8})-(\d{6})',name)
    return time.mktime(time.strptime(m.group(1)+m.group(2),'%Y%m%d%H%M%S')) if m else None
def mix_score(ea,eb,r,lag,W):
    """independent check: combined (agent+customer) loudness vs the real-time mono reference at ONE fixed offset,
       per window; returns (weighted mean corr, list of per-window corr, weights)"""
    n=min(len(ea),len(eb)); m=[ea[i]+eb[i] for i in range(n)]; ml=lg(m); rl=lg(r)
    thr=thr_of(ml); W=max(20,min(W,n)); out=[];wts=[]
    for a in range(0,n-W+1,W):
        xs=ml[a:a+W]; j=a+lag
        if j<0 or j+W>len(rl): continue
        act=sum(1 for v in xs if v>thr)/float(W)
        ys=rl[j:j+W]; mx=sum(xs)/W; my=sum(ys)/W
        sx=sum((u-mx)**2 for u in xs); sy=sum((v-my)**2 for v in ys)
        c=sum((u-mx)*(v-my) for u,v in zip(xs,ys))/math.sqrt((sx or 1e-9)*(sy or 1e-9))
        out.append(c); wts.append(min(1.0,act*3))
    w=sum(wts)
    return ((sum(c*x for c,x in zip(out,wts))/w) if w>0 else 0.0),out,wts
def best_const(ea,eb,r,lo,hi,W):
    best=(lo,-9.0)
    for L in range(max(0,lo),hi+1,2):
        q=mix_score(ea,eb,r,L,max(W,200))[0]
        if q>best[1]: best=(L,q)
    return best
def evid(wt,sc): return sum(1 for w,x in zip(wt,sc) if w>=0.5 and x>=0.4)
def fix(sname,mono_mp3,orig_dir,out_mp3,tmpdir,mono_name):
    """returns (ok,msg). writes out_mp3 only if every check passes."""
    ain=os.path.join(orig_dir,sname+'-in.wav'); aout=os.path.join(orig_dir,sname+'-out.wav')
    a=env_wav(ain); b=env_wav(aout); r=env_mp3(mono_mp3,tmpdir)
    if min(len(a),len(b))<FPS*3: return False,'too short (under 3 s, nothing to align)'
    t_s=ts_of(sname); t_m=ts_of(mono_name)
    lag0=max(0,int(round((t_s-t_m)*FPS))) if t_s and t_m else 0
    L=min(len(a),len(b)); W=L if L<FPS*12 else max(60,min(200,L//3))
    (pa,wa,sa),(pb,wb,sb)=align_pair(a,b,r,lag0,W)
    qa,qb=quality(wa,sa),quality(wb,sb); eva,evb=evid(wa,sa),evid(wb,sb)
    if eva==0 and evb==0: return False,'no usable speech on either side (nothing to align) qa=%.2f qb=%.2f'%(qa,qb)
    note=''
    if eva==0: pa=[pb[0]]*len(pa); note=' [A side had no speech: follows B start]'
    elif evb==0: pb=[pa[0]]*len(pb); note=' [B side had no speech: follows A start]'
    elif qa<0.30 or qb<0.30: return False,'weak match qa=%.2f qb=%.2f'%(qa,qb)
    base=min(pa[0],pb[0])
    lead_a,ins_a=plan(a,pa,W,base); lead_b,ins_b=plan(b,pb,W,base)
    end_a=lead_a+len(a)+sum(d for _,d in ins_a); end_b=lead_b+len(b)+sum(d for _,d in ins_b)
    total=max(end_a,end_b)
    if total>len(r)-base+FPS*3: return False,'result longer than reference (%d>%d)'%(total,len(r)-base)
    la=os.path.join(tmpdir,'L.wav'); rb=os.path.join(tmpdir,'R.wav')
    build_wav(ain,la,lead_a,ins_a,total); build_wav(aout,rb,lead_b,ins_b,total)
    # ---- independent self-check: rebuilt combined audio must follow the real-time reference at ONE fixed offset,
    #      and be clearly better than (or as good as) the original file.
    na=env_wav(la); nb=env_wav(rb)
    qn,cn,wn=mix_score(na,nb,r,base,W)
    lo0=max(0,lag0-60); hi0=min(len(r)-1,lag0+max(80,len(r)-max(len(a),len(b))-lag0+40))
    bl,qo=best_const(a,b,r,lo0,hi0,W)
    good=sum(1 for c,w in zip(cn,wn) if w>=0.5 and c>=0.5); tot=sum(1 for w in wn if w>=0.5)
    frac=(good/float(tot)) if tot else 0.0
    if tot==0: return False,'no active windows to verify'
    if qn<0.55 or frac<0.8: return False,'verify failed: rebuilt match %.2f (%d%% windows ok), original %.2f'%(qn,frac*100,qo)
    if qn<qo-0.02: return False,'verify failed: rebuilt (%.2f) not better than original (%.2f)'%(qn,qo)
    st=os.path.join(tmpdir,'st.wav'); mp=os.path.join(tmpdir,'st.mp3')
    subprocess.check_call(['sox','-q','-M',la,rb,st])
    subprocess.check_call(['lame','--quiet','-m','s','-b','32',st,mp])
    ch=subprocess.check_output(['soxi','-c',mp]).decode().strip(); dur=float(subprocess.check_output(['soxi','-D',mp]).decode().strip())
    if ch!='2' or abs(dur-total/FPS)>3: return False,'bad mp3 ch=%s dur=%.1f exp=%.1f'%(ch,dur,total/FPS)
    shutil.copyfile(mp,out_mp3)
    jumps=[d for _,d in ins_a+ins_b if d>=FPS*3]
    return True,'OK qa=%.2f qb=%.2f match=%.2f(orig %.2f) ok_windows=%d%% len=%.0fs inserted_L=%.1fs R=%.1fs bigjumps=%s%s'%(qa,qb,qn,qo,frac*100,dur,sum(d for _,d in ins_a)/FPS,sum(d for _,d in ins_b)/FPS,[round(d/FPS,1) for d in jumps],note)
# ------------------------------------------------------------------ scanner (cron) ------------
import fcntl,signal
BASE='/var/spool/asterisk/monitorDONE'
ORIG=BASE+'/ORIG'; MP3=BASE+'/MP3'
BAK='/var/spool/vcc_sfix_backup'   # NOT under monitorDONE and NOT named S_*: VICIdial's housekeeping moves S_* items away
STATE='/var/lib/vcc_sfix/state2.txt'; STATE_V1='/var/lib/vcc_sfix/state.txt'; DISABLE='/etc/vcc_sfix.disable'
def cfg(k):
    for l in open('/etc/astguiclient.conf'):
        if l.startswith(k): return l.split('=>',1)[1].strip()
def sql(q):
    env=dict(os.environ); env['MYSQL_PWD']=cfg('VARDB_pass')
    out=subprocess.check_output(['mysql','-h',cfg('VARDB_server'),'-u'+cfg('VARDB_user'),cfg('VARDB_database'),'-N','-e','SET STATEMENT max_statement_time=5 FOR '+q],env=env,stderr=subprocess.DEVNULL,timeout=15)
    return [l.split('\t') for l in out.decode().strip().split('\n') if l]
def conf_since():
    v=os.environ.get('SFIX_SINCE')
    if v: return v
    try:
        for l in open('/etc/vcc_sfix.conf'):
            if l.startswith('SFIX_SINCE='): return l.split('=',1)[1].strip()
    except IOError: pass
    return '20261215120000'
def load_state():
    d={}
    try:                                   # results of the first version: keep only the successes
        for l in open(STATE_V1):
            f=l.split()
            if len(f)>=2 and f[1]=='OK': d[f[0]]=('OK',0)
    except IOError: pass
    try:
        for l in open(STATE):
            f=l.split()
            if len(f)<2: continue
            st,cnt=d.get(f[0],('',0))
            d[f[0]]=(f[1],cnt+1 if f[1]=='FAIL' else cnt) if f[1]!='OK' else ('OK',0)
    except IOError: pass
    return d
def mark(name,st,msg=''):
    os.makedirs(os.path.dirname(STATE),exist_ok=True)
    with open(STATE,'a') as f: f.write('%s %s %s %s\n'%(name,st,time.strftime('%F-%T'),msg.replace('\n',' ')[:200]))
def find_mono(sname):
    r=sql("select lead_id,start_time,end_time from recording_log where filename='%s' limit 1"%sname.replace("'",""))
    if not r or r[0][0] in ('0','NULL'): return None
    lead,st,et=r[0]
    c=sql("select filename,start_time,end_time from recording_log where lead_id=%d and filename not like 'S\\_%%' and start_time between '%s' - interval 60 second and '%s' + interval 3 second and (end_time is null or end_time>='%s' - interval 10 second) order by abs(timestampdiff(second,start_time,'%s')) limit 1"%(int(lead),st,st,st,st))
    if not c:
        # VCC: gateway/manual-dial stereo reuses the one recording_log row (renamed to S_), so there is no separate mono row;
        # fall back to the normal mono mp3 of the same call that VICIdial still writes next to it
        b=sname[2:] if sname.startswith('S_') else ''
        if b and os.path.exists('%s/%s-all.mp3'%(MP3,b)) and os.path.getsize('%s/%s-all.mp3'%(MP3,b))>0: return b
        return None
    fn=c[0][0]
    return fn if os.path.getsize('%s/%s-all.mp3'%(MP3,fn))>0 else None
def process(sname):
    mono=find_mono(sname)
    if not mono: return False,'no matching normal recording (cannot align)'
    td=tempfile.mkdtemp(prefix='sfix.')
    try:
        tmp=os.path.join(td,'final.mp3')
        ok,msg=fix(sname,'%s/%s-all.mp3'%(MP3,mono),ORIG,tmp,td,mono)
        if not ok: return False,msg
        target='%s/%s-all.mp3'%(MP3,sname)
        os.makedirs(BAK,exist_ok=True)
        bk='%s/%s-all.mp3'%(BAK,sname)
        if not os.path.exists(bk): shutil.copy2(target,bk)
        if not os.path.exists(bk) or os.path.getsize(bk)<=0: return False,'backup of original could not be saved - left untouched'
        stage='%s/.%s.sfix-tmp'%(MP3,sname)
        shutil.copyfile(tmp,stage); st=os.stat(target)
        os.chown(stage,st.st_uid,st.st_gid); os.chmod(stage,st.st_mode&0o7777); os.utime(stage,(st.st_atime,st.st_mtime))
        os.rename(stage,target)
        return True,msg+' mono='+mono
    finally: shutil.rmtree(td,ignore_errors=True)
def scan(only=None,maxfiles=10,budget=150):
    if os.path.exists(DISABLE): return
    lk=open('/var/lock/vcc_sfix.lock','w')
    try: fcntl.flock(lk,fcntl.LOCK_EX|fcntl.LOCK_NB)
    except IOError: return
    since=conf_since(); t0=time.time(); done=0
    try:                                   # tidy leftovers of a run that was cut short (e.g. by a reboot) - never touches finished recordings
        for d,pre,suf in ((MP3,'.','.sfix-tmp'),('/tmp','sfix.','')):
            for f in os.listdir(d):
                fp=os.path.join(d,f)
                if f.startswith(pre) and f.endswith(suf) and ('sfix' in f) and time.time()-os.path.getmtime(fp)>7200:
                    shutil.rmtree(fp,ignore_errors=True) if os.path.isdir(fp) else os.remove(fp)
    except Exception: pass
    if only: names=[only]
    else:
        names=sorted(f[:-7] for f in os.listdir(ORIG) if f.startswith('S_') and f.endswith('-in.wav'))
    stt=load_state()
    for n in names:
        if done>=maxfiles or time.time()-t0>budget: break
        if os.path.exists(DISABLE): break
        if not only:
            m=re.search(r'(\d{8})-(\d{6})',n)
            if not m or m.group(1)+m.group(2)<since: continue
            s0=stt.get(n)
            if s0 and (s0[0] in ('OK','SKIP') or (s0[0]=='FAIL' and s0[1]>=2)): continue
            inw=ORIG+'/'+n+'-in.wav'; outw=ORIG+'/'+n+'-out.wav'
            if not (os.path.exists(inw) and os.path.exists(outw)): continue
            if time.time()-max(os.path.getmtime(inw),os.path.getmtime(outw))<240: continue   # still being written / not yet converted
            if not os.path.exists('%s/%s-all.mp3'%(MP3,n)): continue
            if os.path.exists('%s/%s-all.mp3'%(BAK,n)): mark(n,'OK','already done'); continue
            try:
                if float(open('/proc/loadavg').read().split()[0])>3.0: log('load high, stop'); break
                st=os.statvfs('/'); 
                if st.f_bavail*st.f_frsize<3*1024**3: log('disk low, stop'); break
            except Exception: pass
        signal.signal(signal.SIGALRM,lambda *a:(_ for _ in ()).throw(RuntimeError('timeout')))
        signal.alarm(1500)
        try:
            ok,msg=process(n)
        except Exception as e: ok,msg=False,'error: %s'%e
        finally: signal.alarm(0)
        soft=(not ok) and (msg.startswith('too short') or msg.startswith('no matching') or msg.startswith('no usable speech'))
        if not soft: done+=1          # quick skips do not use up the per-run quota
        if ok: mark(n,'OK',msg); log('OK   %s %s'%(n,msg))
        else:
            mark(n,'SKIP' if soft else 'FAIL',msg); log('%s %s %s'%('SKIP' if soft else 'FAIL',n,msg))

if __name__=='__main__':
    if len(sys.argv)>1 and sys.argv[1]=='--scan':
        scan(); sys.exit(0)
    if len(sys.argv)>2 and sys.argv[1]=='--dry':      # test one call, change nothing
        n=sys.argv[2]; m=find_mono(n)
        if not m: print('no matching normal recording'); sys.exit(1)
        td=tempfile.mkdtemp(prefix='sfix.')
        try: print(fix(n,'%s/%s-all.mp3'%(MP3,m),ORIG,td+'/o.mp3',td,m))
        finally: shutil.rmtree(td,ignore_errors=True)
        sys.exit(0)
    if len(sys.argv)>2 and sys.argv[1]=='--only':
        scan(only=sys.argv[2]); sys.exit(0)

    # manual: vcc_sfix.py <S_name> <mono_mp3> <mono_name> <out_mp3>
    sname,mono,mname,out=sys.argv[1:5]
    td=tempfile.mkdtemp(prefix='sfix.')
    try:
        ok,msg=fix(sname,mono,'/var/spool/asterisk/monitorDONE/ORIG',out,td,mname)
        print(ok,msg)
    finally: shutil.rmtree(td,ignore_errors=True)
