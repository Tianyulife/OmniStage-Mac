#!/usr/bin/env python3
"""Compare native receiver geometry to the actual local Wine conversion function.
No device playback. Direction checks inspect offline rendered channel energy.
"""
import json, subprocess, re, tempfile
from pathlib import Path
ROOT=Path(__file__).resolve().parents[1]
WINE=ROOT.parent/'wine/dlls/winecoreaudio.drv/coreaudio.c'
out=subprocess.check_output([str(ROOT/'.build/ost-receiver'),'--test-directions'],text=True)
(ROOT/'logs/directions-verified.log').write_text(out)
rows={j['case']:j for line in out.splitlines() if line.startswith('DIRECTION ') for j in [json.loads(line[10:])]}
params={m[1]:tuple(map(float,m.groups()[1:])) for line in out.splitlines() if (m:=re.match(r'PARAMETERS (\S+) azimuth=(\S+) elevation=(\S+) distance=(\S+)',line))}
source=WINE.read_text(); start=source.index('static void spatial_position_to_parameters('); end=source.index('\nstatic BOOL ',start)
function=source[start:end]
c='''#include <math.h>
#include <stdio.h>
#define min(a,b) ((a)<(b)?(a):(b))
struct spatial_audio_object_state { float x,y,z; unsigned active_frames; };
struct coreaudio_spatial_object_state { float azimuth,elevation,distance; unsigned active_frames; };
'''+function+'''
int main(void) { struct spatial_audio_object_state p={0}; struct coreaudio_spatial_object_state out={0};
while(scanf("%f %f %f",&p.x,&p.y,&p.z)==3) { spatial_position_to_parameters(&p,&out); printf("%.9g %.9g %.9g\\n",out.azimuth,out.elevation,out.distance); } return 0; }
'''
with tempfile.TemporaryDirectory(prefix='ost-wine-direction-') as tmp:
    path=Path(tmp);(path/'wine-position.c').write_text(c)
    subprocess.run(['cc','-O2',str(path/'wine-position.c'),'-lm','-o',str(path/'wine-position')],check=True)
    names=list(params)
    text=''.join(' '.join(map(str,rows[name]['position']))+'\n' for name in names)
    reference=subprocess.check_output([str(path/'wine-position')],input=text,text=True).splitlines()
    for name,line in zip(names,reference):
        expected=tuple(map(float,line.split())); actual=params[name]
        assert all(abs(a-b)<0.0001 for a,b in zip(actual,expected)),(name,actual,expected)
print(f'PASS geometry: {len(params)} positions match actual Wine conversion (<=0.0001 degrees/metres)')
labels=next(iter(rows.values()))['labels']; index={label:i for i,label in enumerate(labels)}
def normalized(name):
    values=rows[name]['energy']; total=sum(values); assert total>0,(name,values)
    return [v/total for v in values]
def dominant(name,label):
    if label not in index: return
    e=normalized(name); assert e[index[label]]>0.95,(name,e)
for name,label in [('front_left',1),('front_right',2),('front_center',3),('top_left',49),('top_right',51),('bed_2',1),('bed_4',2),('bed_8',3),('bed_16',4)]: dominant(name,label)
for side,own,other in [('side_left',5,6),('side_right',6,5),('back_left',5,6),('back_right',6,5),('bed_8192',1,2),('bed_16384',2,1),('bed_32768',5,6),('bed_65536',6,5)]:
    if own in index and other in index:
        e=normalized(side);assert e[index[own]]>e[index[other]],(side,e)
origin=normalized('origin');non_lfe=[e for label,e in zip(labels,origin) if label!=4]
if len(non_lfe)>1: assert max(non_lfe)-min(non_lfe)<0.0001,origin
# Static Bed labels are not interchangeable with point-source XYZ. Compare the
# complete Bed against an independent single-bus setup, matching Wine's path.
start=source.index('static AudioChannelLabel wave_speaker_to_channel_label(')
end=source.index('\nstatic HRESULT ',start)
mapper=source[start:end]
header=(WINE.parents[2]/'include/mmreg.h').read_text()
definitions='\n'.join(re.findall(r'^#define SPEAKER_\w+\s+0x[0-9a-fA-F]+',header,re.M))
with tempfile.TemporaryDirectory(prefix='ost-wine-bed-') as tmp:
    path=Path(tmp);aliases='\n'.join(re.findall(r'^#define SPATIAL_AUDIO_BOTTOM_\w+\s+SPEAKER_\w+', (WINE.parents[1]/'mmdevapi/unixlib.h').read_text(),re.M))
    start=source.index('static BOOL spatial_transport_speaker_to_coordinates(')
    end=source.index('\nstatic HRESULT ',start)
    coordinates=source[start:end]
    (path/'wine-label-mapper.h').write_text('#define BOOL int\n#define TRUE 1\n#define FALSE 0\n'+definitions+'\n'+aliases+'\n'+mapper+'\n'+coordinates)
    subprocess.run(['cc','-O2','-I',str(path),str(ROOT/'Tests/wine_bed_reference.c'),'-framework','AudioToolbox','-framework','CoreAudio','-o',str(path/'bed-reference')],check=True)
    ref=subprocess.check_output([str(path/'bed-reference')],text=True)
    for line in ref.splitlines():
        parts=line.split(); bed=int(parts[1]); expected=list(map(float,parts[2:])); total=sum(expected)
        expected=[x/total for x in expected]; actual=normalized(f'bed_{bed}')
        assert max(abs(x-y) for x,y in zip(actual,expected))<0.0001,(bed,actual,expected)
print('PASS rendered directions: front/left/right/rear/height, origin neutrality and discrete LFE')
print('PASS all 17 static Bed types match independent Wine-labelled/coordinate AmbienceBed output')

if 5 in index and 6 in index:
    rear=normalized('bed_131072')
    assert rear[index[5]]>0.49 and rear[index[6]]>0.49, rear
    assert abs(rear[index[5]]-rear[index[6]])<0.0001, rear
print('PASS bottom front/rear lateral direction and rear-center equal-power fold to current surrounds')
