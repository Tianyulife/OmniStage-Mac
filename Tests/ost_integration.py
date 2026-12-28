#!/usr/bin/env python3
"""Native Swift receiver against supplied Python OST reference; ephemeral fixture keys only."""
import sys, socket, threading, subprocess, hashlib, struct, json, hmac, secrets, time, zlib, math
from pathlib import Path
ROOT=Path(__file__).resolve().parents[1]
sys.path.insert(0,str(ROOT/'Reference/OST'))
from ost_pairing import server_auth
from ost_protocol import RecordCodec

def altered(key,kind,seq,meta,packed):
    text=json.dumps(meta,separators=(',',':')).encode(); body=struct.pack('!I',len(text))+text+packed
    packet=struct.pack('!4sHHIQ',b'OST1',1,kind,len(body)+32,seq)+body
    return packet+hmac.digest(key,packet,'sha256')

def run(case):
    secret=secrets.token_hex(32); device=secrets.token_hex(16)
    listener=socket.socket(); listener.bind(('127.0.0.1',0)); listener.listen(1); port=listener.getsockname()[1]
    cmd=[str(ROOT/'.build/ost-receiver'),'127.0.0.1',str(port),'--key-stdin','--device-id',('0'*32 if case=='identity' else device)]
    if case not in ['playback','unsafe','unknown_bed','playback_burst','playback_burst_strict']: cmd.append('--verify-only')
    if case=='playback_burst_strict': cmd.append('--strict-playout')
    if case=='decode_stall': cmd += ['--test-decode-stall-ms','600']
    proc=subprocess.Popen(cmd,stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True)
    errors=[]; send_times=[]
    def sender():
        try:
            conn,_=listener.accept(); conn.settimeout(4)
            with conn:
                if case=='decode_stall': conn.setsockopt(socket.SOL_SOCKET,socket.SO_SNDBUF,65536)
                key=server_auth(conn,dict(secret=secret,device_id=device)); codec=RecordCodec(key)
                hello=dict(protocol='OST/1',compression='OST-Lossless/1',pcm_preservation='bit-exact-all-captured-blocks',silent_object_pruning=False,sample_rate=48000,object_channels=1,pcm_format='float32-le',qpc_frequency='10000000',session_id='fixture')
                first=codec.encode(1,0,hello)
                if case=='tag': first=first[:-1]+bytes([first[-1]^1])
                for a,b in [(0,1),(1,9),(9,20),(20,len(first))]: conn.sendall(first[a:b])
                if case=='tag': return
                if case=='replay': conn.sendall(first); return
                if case in ['checksum','trailing','oversize','short','unknown_codec','control_pcm']:
                    pcm=b'\0'*1920; shuffled=pcm
                    info=dict(codec='shuffle32-zlib1',pcm_bytes=len(pcm),sha256=hashlib.sha256(pcm).hexdigest())
                    packed=zlib.compress(shuffled,1)
                    if case=='checksum': info['sha256']='0'*64
                    if case=='trailing': packed+=b'trailing'
                    if case=='oversize': info['pcm_bytes']=4*1024*1024+4
                    if case=='short': packed=packed[:-2]
                    if case=='unknown_codec': info['codec']='gzip'
                    conn.sendall(altered(key,5 if case=='control_pcm' else 2,1,dict(_ost=info),packed)); return
                chunks=[]
                if case in ['playback','unsafe','unknown_bed','playback_burst','playback_burst_strict']:
                    deadline=time.monotonic()
                    for q in range(120):
                        pcm=(struct.pack('<I',0x7fc01234)+bytes(1916)) if case=='unsafe' else bytes(1920)
                        obj=dict(object_id='1',type=1,position=[0,0,-1],position_known=True,gain_known=True,effective_gain=1,pcm_offset=0,pcm_bytes=1920)
                        if case=='unknown_bed': obj['type']=1<<20
                        meta=dict(stream_id='1',quantum=q,start_frame=q*480,frames=480,sample_rate=48000,qpc=str(10000000+q*100000),objects=[obj],events=[],sender_queue_age_ms=1)
                        conn.sendall(codec.encode(2,q+1,meta,pcm)); chunks.append(pcm)
                        deadline += .01
                        if case in ['playback_burst','playback_burst_strict'] and q==30: time.sleep(.26)
                        time.sleep(max(0,deadline-time.monotonic()))
                else:
                    # Includes signed zero, multiple NaN payloads, infinity, random bits, and compressible data.
                    chunks=[struct.pack('<8I',0,0x80000000,0x7fc00001,0x7fa12345,0x7f800000,0xff800000,0x3f800000,0xbf800000)*100, secrets.token_bytes(8192),bytes(61440)]
                    if case=='replay_1000':
                        block=struct.pack('<15360f',*(math.sin(i*0.1)*0.1 for i in range(15360))); chunks=[block]*1000
                    if case=='decode_stall': chunks=[secrets.token_bytes(61440)]*100
                    deadline=time.monotonic()
                    for q,pcm in enumerate(chunks):
                        packet=codec.encode(2,q+1,dict(marker=q),pcm)
                        before=time.monotonic(); conn.sendall(packet); send_times.append((time.monotonic()-before)*1000)
                        if case=='decode_stall': deadline += .01; time.sleep(max(0,deadline-time.monotonic()))
                digest=hashlib.sha256(b''.join(chunks)).hexdigest()
                conn.sendall(codec.encode(3,len(chunks)+1,dict(clean=True,quanta=len(chunks),pcm_bytes=sum(map(len,chunks)),pcm_sha256=digest)))
        except (BrokenPipeError,ConnectionResetError,ValueError,EOFError,OSError) as exc:
            if case not in ['wrong_key','identity','tag','replay']: errors.append(str(exc))
        finally: listener.close()
    t=threading.Thread(target=sender,daemon=True);t.start()
    out,_=proc.communicate(('0'*64 if case=='wrong_key' else secret)+'\n',timeout=15);t.join(timeout=1)
    expected={'valid':'OST VERIFIED','playback':'Clean END','unsafe':'Clean END','unknown_bed':'Clean END','replay_1000':'OST VERIFIED','decode_stall':'OST VERIFIED','playback_burst':'Clean END','playback_burst_strict':'STOP: OST','wrong_key':'sender authentication failed','identity':'identity mismatch','tag':'record authentication failed','replay':'Sequence gap','checksum':'PCM checksum mismatch','trailing':'Invalid OST compressed PCM','oversize':'Invalid OST decoded PCM size','short':'Invalid OST compressed PCM','unknown_codec':'Unsupported OST Lossless codec','control_pcm':'control PCM'}[case]
    assert proc.returncode==(0 if case in ['valid','playback','unsafe','unknown_bed','replay_1000','decode_stall','playback_burst'] else 1) and expected in out,(case,proc.returncode,out,errors)
    assert secret not in out, 'Fixture key leaked to receiver log'
    if case=='playback_burst_strict':
        assert 'OST receiver processing stalled or bounded queue exceeded' in out or 'OST playback queue exceeds 300ms' in out, out
    if case=='playback_burst':
        assert 'playout-only catch-up' in out and 'transport_dropped=0' in out, out
    if case=='decode_stall':
        assert max(send_times)<100,(max(send_times),out)
        print(f'PASS independent TCP reader: 600ms decoder stall, sender max sendall={max(send_times):.2f}ms, all PCM SHA256 matched')
    else: print('PASS OST',case,expected)

cases=['valid','playback','wrong_key','identity','tag','replay','checksum','trailing','oversize','short','unknown_codec','control_pcm','unsafe','unknown_bed','replay_1000','decode_stall','playback_burst','playback_burst_strict']
for case in (sys.argv[1:] or cases): run(case)
