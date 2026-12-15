"""Fail closed on missing guest, monitor or per-feature observations."""
import json
import re
from pathlib import Path

report={}
failed=[]
for d in sorted(Path('/src/machine').glob('*/machine.json')):
    m=json.loads(d.read_text())
    n=m['id']
    if m['arch']!='x86' or not m['edition']:
        continue
    features=m['features']
    assert d.parent.name==n and n not in report,n
    text=Path('/res',n+'.runtime').read_text()
    def rows(key):
        return re.findall('^'+key+' (.*)$',text,re.M)
    def get(key):
        return json.loads(rows(key)[0])
    def test(cond,label):
        if not cond:
            failed.append((n,label))
    start,inputs,end,reset,default,events=map(get,['START','INPUT','FINAL','RESET','DEFAULT','EVENTS'])
    test('KVM enabled' in text and events and events[0]['seq']>0,'KVM and events')
    test('Traceback' not in text and 'BOARD-END' in text,'guest')
    test(all(x['seq']+1==y['seq'] for x,y in zip(events,events[1:])),'pagination')
    for key,v in inputs.items():
        if 'input' in v:
            test(reset[key]['input']==v['input'],key+' reset')
            test(default[key]['input']==start[key]['input'],key+' restore')
    buttons=list(map(int,rows('buttons')[0].split()))
    for i,k in enumerate(('复位键','电源键','重启键')):
        if k in features:
            test(buttons[i]>0,k)
            key=('reset-button','power-button','reboot-button')[i]
            test(start[key]['value']==0 and inputs[key]['value']==1 and default[key]['value']==0,k+' cycle')
    fan=list(map(int,re.findall(r'-?\d+',rows('fan')[0])))
    for row in rows('manual'):
        index,rc,mode=map(int,row.split())
        test(index in (0,1) and rc==0 and mode==1,'manual PWM '+row)
    for i,k,rpm in [(0,'CPU风扇',1500),(1,'系统风扇',1800)]:
        if k in features:
            test(abs(fan[i]-rpm)<=3,k)
        if k+'控制' in features:
            control=list(map(int,rows('control')[i].split()))
            test(control[:4]==[i,0,1,0] and abs(control[4]-rpm)<=3,k+'控制')
    if 'board-temperature' in inputs:
        test(fan[2]==51,'temperature')
    power=[json.loads(x) for x in rows('RESTORE')]
    if '来电自启' in features:
        test(rows('power')==['0 0 0','1 0 1'],'guest power write/read')
        test([x['value'] for x in power]==[0,1] and reset['power-restore']['value']==start['power-restore']['value'],'power')
    if '定时唤醒' in features:
        alarm=end['alarm']
        test(rows('rtc')==['0 0 22 12 34 56'] and alarm['enabled'] and
             [alarm[k]['value'] for k in ['day','hour','minute','second']]==[22,12,34,56], 'rtc')
        if any(row['port']=='PORT_RTC_WAKEUP_REG2' for row in json.loads((d.parent/'iomap.json').read_text())['rows']):
            test(alarm['pm1-enabled'],'PM1')
    beeps=[e for e in events if 'beeper' in e['components']]
    if '蜂鸣器' in features:
        test(rows('beep')==['0'] and any(e['value']!=e['previous'] for e in beeps),'beep')
    leds=rows('READ')
    if any(k.endswith('灯') for k in features):
        from collections import Counter
        expected = set()
        if n == 'lenovo-minix':
            expected.add(('power','white'))
        else:
            tricolor = '电源灯' in features
            if tricolor:
                expected.update([('status','white'),('status','blue'),('network','blue'),('power','blue')])
            else:
                expected.update((role,color) for role in ('status','network') for color in ('blue','red'))
            slots = sum(len(json.loads((d.parent/(kind+'.json')).read_text())['slots'])
                        for kind in ('sata','nvme'))
            count = len(json.loads((d.parent/'sata.json').read_text())['slots']) or slots
            colors = ('white','blue','power') if tricolor else ('blue','red')
            expected.update(('disk-'+str(i+1),color) for i in range(count) for color in colors)
        observed = Counter(tuple(row.split()[:2]) for row in leds)
        test(observed=={k:2 for k in expected} and not rows('MISSING'),'LED channels')
        for role,color in expected:
            levels={r.split()[2] for r in leds if r.startswith(role+' '+color+' ')}
            test(len(levels)==2,role+' '+color+' transition')
        for row in leds:
            role,color,value,expected,rc=row.split()
            test(value==expected and rc=='0',row)
    report[n]=dict(features=features,fan=fan,buttons=buttons,control=rows('control'),
                   manual=rows('manual'),guestPower=rows('power'),guestBeep=rows('beep'),
                   power=power,rtc=rows('rtc'),events=len(events),beep=beeps[:4],led=leds)
Path('/runtime.json').write_text(json.dumps(report,ensure_ascii=False,indent=2))
print(len(report),len(failed),failed[:12])
available={p.stem for p in Path('/fygo_qemu-server/src/usr/boards').glob('*.json')}
assert report and report.keys()==available and not failed
