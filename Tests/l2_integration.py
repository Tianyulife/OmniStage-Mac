"""Cross-check native L2 framing against supplied Python; exercise actual renderer relay."""
import sys,json,base64,subprocess,hashlib,struct,time
from pathlib import Path
ROOT=Path(__file__).resolve().parents[1]
sys.path.insert(0,str(ROOT/'Reference/OST-L2'))
from l2_protocol import frames,parse_frame,Reassembler,DATA
from ost_protocol import RecordCodec,HELLO,QUANTUM,END
b64=lambda b:base64.b64encode(b).decode()
source=bytes.fromhex('020000000001');dest=bytes.fromhex('020000000002');sid=bytes(range(16));payload=bytes(range(256))*240
fixture=ROOT/'.build/l2-python.json';out=ROOT/'.build/l2-swift.json'
fixture.write_text(json.dumps(dict(frames=[b64(x) for x in reversed(list(frames(dest,source,DATA,sid,42,payload,timestamp_ns=123)))],payload=b64(payload))))
subprocess.run(['xcrun','swiftc','-I','Sources/CZlib','Sources/L2Protocol.swift','Tests/L2ProtocolTests.swift','-o','.build/l2-protocol-tests','-lz'],cwd=ROOT,check=True)
subprocess.run([str(ROOT/'.build/l2-protocol-tests'),str(fixture),str(out)],check=True)
j=json.loads(out.read_text());r=Reassembler();actual=None
for text in j['frames']: actual=r.add(parse_frame(base64.b64decode(text))) or actual
assert actual==base64.b64decode(j['payload'])
print('PASS Swift to Python framing')
codec=RecordCodec(compress=False)
hello=dict(protocol='OST/2',compression='raw',silent_object_pruning=False,sample_rate=48000,object_channels=1,qpc_frequency='1000000000',pcm_format='float32-le')
def relay(packet,age=0):
 data=struct.pack('!Q',time.clock_gettime_ns(time.CLOCK_MONOTONIC_RAW)-int(age*1e9))+packet
 return struct.pack('!II',0,len(data))+data
# Preserve exact NaN payload, negative zero and subnormal bits in verification.
pcm=struct.pack('<IIII',0x80000000,0x7fc01234,0x00000001,0x3f800000)*120
end=dict(clean=True,quanta=1,pcm_bytes=len(pcm),pcm_sha256=hashlib.sha256(pcm).hexdigest())
packets=[codec.encode(HELLO,0,hello),codec.encode(QUANTUM,2,dict(frames=480,objects=[dict(object_id="1",type=1,pcm_offset=0,pcm_bytes=1920)]),pcm),codec.encode(END,3,end)]
p=subprocess.run([str(ROOT/'.build/ost-receiver'),'--verify-l2'],input=b''.join(map(relay,packets)),capture_output=True,timeout=10)
assert p.returncode==0 and b'hash_match=true' in p.stdout,(p.stdout,p.stderr)
print('PASS OST/2 exact Float32 bits, outer sequence gap permitted, END hash')
# Corrupt PCM must fail despite no HMAC.
bad=bytearray(packets[1]);bad[-1]^=1
p=subprocess.run([str(ROOT/'.build/ost-receiver'),'--verify-l2'],input=relay(packets[0])+relay(bad),capture_output=True,timeout=10)
assert p.returncode!=0 and b'checksum mismatch' in p.stdout,(p.stdout,p.stderr)
print('PASS corrupted PCM rejected')
compressed=RecordCodec(compress=True).encode(QUANTUM,2,{},bytes(1920))
p=subprocess.run([str(ROOT/'.build/ost-receiver'),'--verify-l2'],input=relay(packets[0])+relay(compressed),capture_output=True,timeout=10)
assert p.returncode!=0 and b'requires raw PCM' in p.stdout,(p.stdout,p.stderr)
print('PASS compressed PCM rejected on L2')

for offsets,size in [([4],1920),([0],1924),([1920,0],3840),([0,0],3840),([],4)]:
 meta=dict(frames=480,objects=[dict(pcm_offset=o,pcm_bytes=1920) for o in offsets])
 packet=codec.encode(QUANTUM,2,meta,bytes(size))
 p=subprocess.run([str(ROOT/'.build/ost-receiver'),'--verify-l2'],input=relay(packets[0])+relay(packet),capture_output=True,timeout=10)
 assert p.returncode!=0 and b'PCM layout' in p.stdout,(p.stdout,p.stderr)
print('PASS gapped, trailing, reordered, overlapping and orphan PCM rejected')

# Test live default Core Audio pipeline with two absent cycles, then full snapshot recovery.
raw=struct.pack('<f',0.001)*480
obj=dict(object_id='1',type=1,position=[0,0,-1],position_known=True,gain_known=True,effective_gain=1,pcm_offset=0,pcm_bytes=len(raw))
proc=subprocess.Popen([str(ROOT/'.build/ost-receiver'),'--l2-stdin'],stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.STDOUT)
proc.stdin.write(relay(codec.encode(HELLO,0,hello)));proc.stdin.flush()
startup=[]
while True:
 line=proc.stdout.readline().decode();startup.append(line)
 if not line or 'HELLO ' in line: break
for seq,q in enumerate([0,1,4,5,6],1):
 meta=dict(stream_id='1',quantum=q,start_frame=q*480,frames=480,sample_rate=48000,qpc=str(1000000000+q*10000000),objects=[obj],events=[])
 proc.stdin.write(relay(codec.encode(QUANTUM,seq,meta,raw)));proc.stdin.flush();time.sleep(.01)
# END truthfully reports source all seven cycles: mismatch must be logged, not crash.
end=dict(clean=True,quanta=7,pcm_bytes=len(raw)*7,pcm_sha256=hashlib.sha256(raw*7).hexdigest())
proc.stdin.write(relay(codec.encode(END,8,end)));proc.stdin.close()
text=''.join(startup)+proc.stdout.read().decode();proc.wait(timeout=10)
assert proc.returncode==0 and 'missing_frames=960' in text and 'hash_match=false' in text,text
print('PASS native Spatial Mixer/Core Audio gap silence, snapshot recovery, loss END reports hash_match=false')
# Source burst must not turn a 40ms target into hundreds of milliseconds of backlog.
proc=subprocess.Popen([str(ROOT/'.build/ost-receiver'),'--l2-stdin','--buffer-ms','40'],stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.STDOUT)
proc.stdin.write(relay(codec.encode(HELLO,0,hello)));proc.stdin.flush()
startup=[]
while True:
 line=proc.stdout.readline().decode();startup.append(line)
 if not line or 'HELLO ' in line: break
for q in range(20):
 meta=dict(stream_id='1',quantum=q,start_frame=q*480,frames=480,sample_rate=48000,qpc=str(1000000000+q*10000000),objects=[obj],events=[])
 proc.stdin.write(relay(codec.encode(QUANTUM,q+1,meta,raw)));proc.stdin.flush()
end=dict(clean=True,quanta=20,pcm_bytes=len(raw)*20,pcm_sha256=hashlib.sha256(raw*20).hexdigest())
proc.stdin.write(relay(codec.encode(END,21,end)));proc.stdin.close()
text=''.join(startup)+proc.stdout.read().decode();proc.wait(timeout=10)
assert proc.returncode==0 and 'target_ms=40 limit_ms=80' in text and 'playout-only catch-up' in text and 'hash_match=true' in text,text
print('PASS 40ms target / 80ms backlog bound, catch-up preserves received PCM hash')

# Ended streams release their mixer slots even while queued samples drain.
from ost_protocol import STREAM_EVENT
silence=bytes(480*4)
for sequential in (True,False):
 proc=subprocess.Popen([str(ROOT/'.build/ost-receiver'),'--l2-stdin'],stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.STDOUT)
 def send(kind,meta,pcm=b''):
  global seq
  proc.stdin.write(relay(codec.encode(kind,seq,meta,pcm)))
  proc.stdin.flush()
  seq+=1
 seq=0
 send(HELLO,hello)
 while True:
  line=proc.stdout.readline()
  assert line,'renderer stopped before HELLO'
  if b'HELLO ' in line: break
 count=16 if sequential else 9
 for i in range(count):
  stream=str(i+1)
  send(STREAM_EVENT,dict(stream_id=stream,event='begin'))
  send(QUANTUM,dict(stream_id=stream,quantum=0,start_frame=0,frames=480,sample_rate=48000,qpc=str(time.clock_gettime_ns(time.CLOCK_MONOTONIC_RAW)),objects=[obj],events=[]),silence)
  if sequential:
   send(STREAM_EVENT,dict(stream_id=stream,event='end'))
   time.sleep(.01)
 if sequential:
  send(END,dict(clean=True,quanta=count,pcm_bytes=len(silence)*count,pcm_sha256=hashlib.sha256(silence*count).hexdigest()))
 result=proc.communicate(timeout=10)[0].decode()
 if sequential:
  assert proc.returncode==0 and 'hash_match=true' in result and result.count('buffered audio draining')==count,result
 else:
  assert proc.returncode!=0 and 'Stream capacity exceeded' in result,result
print('PASS 16 sequential streams, concurrent limit still 8')

# A lost stream END should not reserve a mixer after the timeline has drained.
proc=subprocess.Popen([str(ROOT/'.build/ost-receiver'),'--l2-stdin'],stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.STDOUT)
seq=0
send(HELLO,hello)
while True:
 line=proc.stdout.readline()
 assert line,'renderer stopped before HELLO'
 if b'HELLO ' in line: break
def block(stream,q,age=0):
 global seq
 meta=dict(stream_id=str(stream),quantum=q,start_frame=q*480,frames=480,sample_rate=48000,qpc=str(time.clock_gettime_ns(time.CLOCK_MONOTONIC_RAW)),objects=[obj],events=[])
 proc.stdin.write(relay(codec.encode(QUANTUM,seq,meta,silence),age))
 proc.stdin.flush()
 seq+=1
for i in range(1,9):
 block(i,0)
 time.sleep(.015)
time.sleep(.6)
block(9,0)
time.sleep(.01)
block(9,1,.3)
time.sleep(.01)
block(9,2)
send(END,dict(clean=True,quanta=11,pcm_bytes=len(silence)*11,pcm_sha256=hashlib.sha256(silence*11).hexdigest()))
result=proc.communicate(timeout=10)[0].decode()
assert proc.returncode==0 and 'reclaimed idle stream' in result and 'hash_match=true' in result,result
assert 'stale quantum discarded' in result and 'missing_frames=' not in result,result
print('PASS missing END recovery and stale quantum advances timeline once')
assert 'L2 END hash_match=true playout_skipped_ms=10.0 stale_source_ms=10.0' in result,result

# Stream 1 drains before stream 2 starts. Its late continuation and subsequent
# large gap must leave stream 2's scheduled audio and clock intact.
proc=subprocess.Popen([str(ROOT/'.build/ost-receiver'),'--l2-stdin','--buffer-ms','60'],stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.STDOUT)
seq=0
send(HELLO,hello)
while True:
 line=proc.stdout.readline()
 assert line,'renderer stopped before HELLO'
 if b'HELLO ' in line: break
block(1,0)
time.sleep(.18)
block(2,0)
block(1,1)
block(2,1)
block(1,30)
block(2,2)
send(END,dict(clean=True,quanta=6,pcm_bytes=len(silence)*6,pcm_sha256=hashlib.sha256(silence*6).hexdigest()))
result=proc.communicate(timeout=10)[0].decode()
assert proc.returncode==0 and 'hash_match=true' in result,result
assert 'target_buffer_ms=70 adaptive_extra_ms=10' in result,result
assert 'Stream recovery: underrun' in result and 'Stream recovery: L2 source gap' in result,result
assert 'Reanchor #' not in result and result.count('Stream 2 started;')==1,result
print('PASS isolated stream underrun and large source gap preserve peer clock')
