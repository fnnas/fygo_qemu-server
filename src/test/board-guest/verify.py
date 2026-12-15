"""Compare sysfs and libtrim results to physical records, ignoring all generated pve fields."""
from pathlib import Path
import json
import re

def check(folder, mode):
    board = folder.name
    text = Path('/res', board+'.'+mode).read_text()
    assert 'KVM enabled' in text and 'BOARD-END' in text and 'Traceback' not in text
    meta = json.loads((folder/'machine.json').read_text())
    drivers = {'azw-me-pro-j-2':'ME Pro J-4','azw-me-pro-x-2':'ME Pro X-4','azw-me-pro-2':'ME Pro'}
    assert 'probe '+drivers.get(board,meta['name'])+'\n' in text
    dmi = dict(re.findall(r'^DMI (\w+) *(.*)$',text,re.M))
    rules = json.loads((folder/'smbios.json').read_text())['rules']
    cpu=next(line.split(': ',1)[-1] for line in text.splitlines() if 'model name' in line)
    values=dict(manufacturer=dmi['sys_vendor'],product=dmi['product_name'],
                version=dmi['product_version'],sku=dmi['product_sku'],cpu=cpu)
    for field,rule in rules.items():
        value=values[field]
        pattern=rule['pattern']
        if rule['mode']=='正则':
            assert re.search(pattern,value,0 if rule['case'] else re.I),(field,value,rule)
        else:
            if not rule['case']:
                value,pattern=value.lower(),pattern.lower()
            if rule['mode']=='前缀':
                assert value.startswith(pattern),(field,value,rule)
            else:
                assert rule['mode']=='精确' and value==pattern,(field,value,rule)
    if mode=='pve':
        return dict(dmi=dmi,cpu=cpu)
    slots = {}
    for kind in ['nvme','sata']:
        entries=json.loads((folder/(kind+'.json')).read_text())['slots']
        for i,row in enumerate(sorted(entries,key=lambda x:x['location'])):
            if mode in ('full','hot') or (mode=='partial' and i%2):
                slots[kind+str(i)]=row
    seen={}
    for line in text.splitlines():
        if not line.startswith('DISK '):
            continue
        _,dev,serial,path,bridge,device,port=line.split()
        slot=slots[serial]
        m=slot['match']
        assert serial not in seen
        hops = path.split('/')
        assert all(re.fullmatch(r'0000:[0-9a-f]{2}:[01][0-9a-f]\.[0-7]', hop)
                   for hop in hops), path
        if len(hops) == 1:
            # A controller on pcie.0 has no parent PCI bridge in sysfs.
            assert bridge == '-' and serial.startswith('sata'), (serial, path, bridge)
            profile = json.loads(Path('/fygo_qemu-server/src/usr/boards', board+'.json').read_text())
            ctl, = [d for d in profile['devices'] if int(serial[4:]) in d.get('ports', [])]
            assert not ctl.get('bus') and ctl.get('addr'), (serial, ctl)
            slot_no, fn = ctl['addr'].split('.')
            assert path == f'0000:00:{int(slot_no, 16):02x}.{fn}', (serial, path, ctl)
            bridge_id = None
            address = path
        else:
            bridge_id = int(bridge, 16)
            address = hops[-2]
        bus,addr=address.split(':')[1:]
        num,fn=addr.split('.')
        pci=dict(bus=int(bus,16),device=int(num,16),func=int(fn,16))
        assert all(pci[k]==v for k,v in m['pci'].items()), (serial,pci,m)
        for k,v in [('bridge',bridge_id),('device',int(device,16)),('ataPort',int(port))]:
            assert m.get(k) in (None,v),(serial,k,v,m)
        loc=int(re.search('^'+dev+r'\s+.*\s+(\d+)$',text,re.M)[1])
        assert loc==slot['location'],(dev,serial,loc,slot['location'])
        seen[serial]=dict(path=path,bridge=bridge,device=device,port=int(port),location=loc)
    assert seen.keys()==slots.keys(),set(slots)-set(seen)
    return dict(dmi=dmi,disks=seen)

report={}
errors=[]
for folder in sorted(Path('/src/machine').glob('*/machine.json')):
    profile=json.loads(folder.read_text())
    if profile['arch']!='x86':
        continue
    name=folder.parent.name
    report[name]={}
    if not profile['edition']:
        report[name]['excluded']='原始识别版本掩码为空'
        continue
    for mode in ('full','partial','empty','pve'):
        try:
            report[name][mode]=check(folder.parent,mode)
        except Exception as exc:
            errors.append((name,mode,repr(exc)))
    try:
        full,partial=(Path('/res',name+'.'+mode).read_text() for mode in ('full','partial'))
        def record(text,tag):
            return json.loads(re.search('^'+tag+r' (.*)$',text,re.M)[1])
        prior,initial=record(full,'COLD')
        current,restart=record(partial,'COLD')
        assert current==prior and restart==initial
        assert record(full,'EVENTS')[-1]['seq']>restart
        change=re.search(r'^CHANGED (\S+) (\d+)$',full,re.M)
        if any(k.endswith('-rpm') or k.endswith('-fan') for k in prior):
            assert change, 'no fan input changed before shutdown'
        if change:
            assert current[change[1]]!=int(change[2])
        report[name]['restart']=dict(inputCount=len(current),initialSequence=restart,
                                     changed=change[1] if change else None)
    except Exception as exc:
        errors.append((name,'restart',repr(exc)))
    hot=Path('/res',name+'.hot').read_text()
    expected=len(report[name].get('full',{}).get('disks',{}))
    if 'Traceback' in hot or f'HOTPLUG OK {expected}\n' not in hot or 'KVM enabled' not in hot:
        errors.append((name,'hotplug',expected))
    else:
        try:
            report[name]['online']=check(folder.parent,'hot')['disks']
            report[name]['hotplug']=expected
        except Exception as exc:
            errors.append((name,'online',repr(exc)))
# Never publish an extra, untested variant without a matching dossier.
available={p.stem for p in Path('/fygo_qemu-server/src/usr/boards').glob('*.json')}
expected={key for key,row in report.items() if 'excluded' not in row}
assert expected==available,(expected-available,available-expected)
identities={}
for key in sorted(expected):
    identity=report[key].get('pve')
    if not identity:
        continue
    signature=json.dumps(identity,sort_keys=True)
    if signature in identities:
        errors.append((key,'ambiguous identity',identities[signature]))
    identities[signature]=key
Path('/matrix.json').write_text(json.dumps(report,indent=2,ensure_ascii=False))
print(len(report), len(errors),errors[:5])
assert expected and not errors
