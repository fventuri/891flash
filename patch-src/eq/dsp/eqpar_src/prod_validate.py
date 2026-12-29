import sys,time,struct; sys.path.insert(0,"."); sys.path.insert(0,"eqpar_src")
import eqpar_host as H, rbj, serial
P,B="/dev/ttyUSB0",38400
ser=serial.Serial(P,B,timeout=0.5)
PST=0x1183E67C; MODE=0x1183E700
RF=[0]  # count of read failures (MUST stay 0, else results are inconclusive)
def zed(a,n):   # n<=24: ZED response shares MAIN's 60-byte buffer, so a <=52-char payload only
    for _ in range(8):
        ser.reset_input_buffer(); ser.write(("ZED%08X%02X;"%(a,n)).encode()); time.sleep(0.04)
        r=ser.read(200).decode("latin1","replace"); i=r.find("ZED"); j=r.find(";",i)
        if i>=0 and j>=0:
            try:
                b=bytes.fromhex(r[i+3:j])
                if len(b)==n: return b
            except: pass
        time.sleep(0.03)
    return None
def allstate():  # 3 bands x {x1,x2,y1,y2}, read in 16-byte chunks (48 B at once overflows the buffer)
    out=[]
    for band in range(3):
        b=zed(PST+band*16,16)
        if not b: RF[0]+=1; return None
        out+=struct.unpack("<4f",b)
    return tuple(out)
def stuck():
    v=allstate()
    if v is None: return False,-1.0   # read failure -> NOT counted as bounded; RF tracks it
    mx=max(abs(x) for x in v); nf=any(x!=x or abs(x)==float('inf') for x in v)
    return (nf or mx>=1e7),(float('inf') if nf else mx)
# Part 0: MODE readback sanity
mb=zed(MODE,1); print("MODE byte at boot: %s"%(mb.hex() if mb else "??"),flush=True)
# Part A: hammer worst config band0 (identity->cut), 40x, no reset-settle
H.set_mode(P,B,2,native=True)
blob=rbj.coeffs_le(1000,1.0,-12.0)
stk=0; worstA=0.0; rf0=RF[0]
for k in range(40):
    H.set_band(P,B,0,1000,1.0,0.0,native=True); time.sleep(0.12)
    H.cat(P,B,"ZE70"+blob.hex()+";"); time.sleep(0.6)   # ZE7 = raw-coeff live poke
    s,mx=stuck()
    if s: stk+=1; print("  A STUCK k=%d mx=%.2e"%(k,mx),flush=True)
    elif mx>worstA: worstA=mx
print("Part A (band0 worst, 40 engages): sustained %d/40  worst|state|=%.3e  read-fails=%d"%(stk,worstA,RF[0]-rf0),flush=True)
# Part B: full 3-band realistic EQ cascade (bass +6, mid -8, treble +5), engage all, hammer 20x
bands=[(120,0.7,6.0),(1000,1.2,-8.0),(3000,0.8,5.0)]
stk=0; worst=0.0; rf1=RF[0]
for k in range(20):
    for n,(f,q,g) in enumerate(bands):
        H.set_band(P,B,n,f,q,0.0,native=True)   # reset to identity first
    time.sleep(0.1)
    for n,(f,q,g) in enumerate(bands):
        H.cat(P,B,"ZE7%d"%n+rbj.coeffs_le(f,q,g).hex()+";")   # ZE7 = raw-coeff live poke
    time.sleep(0.6)
    s,mx=stuck()
    if s: stk+=1; print("  B STUCK k=%d mx=%.2e"%(k,mx),flush=True)
    elif mx>worst: worst=mx
print("Part B (3-band cascade, 20 engages): sustained %d/20  worst|state|=%.3e  read-fails=%d"%(stk,worst,RF[0]-rf1),flush=True)
# Part C: sustained soak - leave 3-band EQ engaged 5s, sample state
H.set_mode(P,B,2,native=True); mxrun=0.0; bad=0; rf2=RF[0]; nsamp=0
t0=time.time()
while time.time()-t0<5:
    s,mx=stuck(); nsamp+=1
    if s: bad+=1
    elif mx>mxrun: mxrun=mx
    time.sleep(0.1)
print("Part C (5s steady soak, %d samples): bad %d  max|state|=%.3e  read-fails=%d"%(nsamp,bad,mxrun,RF[0]-rf2),flush=True)
# recover
ser.close(); H.set_mode(P,B,0,native=True); print("MODE=0 recovered",flush=True)
