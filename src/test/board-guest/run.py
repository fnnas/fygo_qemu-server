"""Run inside the disposable board test container with a read-only workspace."""
import json
import signal
import socket
import subprocess as sp
import sys
import tempfile
import time
from pathlib import Path

root = Path('/fygo_qemu-server/src')
n, mode = sys.argv[1:]
p = json.loads((root / 'usr/boards' / (n+'.json')).read_text())
r = json.loads(sp.check_output(['perl', '-I'+str(root), '-MPVE::QemuServer::Board', '-MJSON',
    '-e', 'print encode_json(PVE::QemuServer::Board::resolve({machine=>$ARGV[0]}))', n]))
cmd = ['/qemu/build/qemu-system-x86_64', '-L', '/usr/share/kvm', '-accel', 'kvm',
       '-machine', ','.join(['q35', *r['platform'], *r['flags']]), '-nodefaults', '-nographic',
       '-serial','stdio','-cpu','host'+(',model-id='+p['cpuBrand'] if p.get('cpuBrand') else ''),
       '-m','512','-kernel',str(next(Path('/kernel/boot').glob('vmlinuz*'))),'-initrd','/initrd',
       '-append','console=ttyS0 quiet panic=-1 iomem=relaxed nokaslr'+
       (' international' if n=='initial-s-mecloud-m01' else ''),
       '-smbios','type=1,'+','.join(k+'='+v for k,v in p['smbios'].items() if v)]
if r.get('rtc'):
    cmd+=['-global','mc146818rtc.alarm-day-at-reg-d=on']
cmd += ['-readconfig',str(root/'usr/pve-fygo.cfg'),'-device','VGA,bus=pcie.0,addr='+hex(p.get('displaySlot',1)),
        '-global','ICH9-LPC.acpi-pci-hotplug-with-bridge-support=off']
for d in r['devices']:
    cmd+=['-device',d]
for name in list(r['slots'])+['sata'+k for k in r['ports']]:
    if not name.startswith(('sata','nvme')) or mode in ('empty','hotplug') or (mode=='partial' and int(name[4:])%2==0):
        continue
    dev=('nvme,bus='+r['slots'][name][0] if name.startswith('nvme') else 'ide-hd,bus='+r['ports'][name[4:]]['bus'])
    cmd+=['-drive','if=none,id='+name+',file=null-co://,format=raw','-device',dev+',drive='+name+',serial='+name]

if mode=='pve':
    import shlex
    options=Path('/cfg',n+'.conf.cmd').read_text().replace('\\\n',' ')
    fields=iter(shlex.split(options)[1:])
    boot=cmd[cmd.index('-kernel'):cmd.index('-smbios')]
    cmd=cmd[:5]+['-nographic','-serial','stdio']+boot
    for key in fields:
        if key in ('-no-shutdown','-daemonize'):
            continue
        if key=='-nodefaults':
            cmd.append(key)
            continue
        val=next(fields)
        if key in ('-id','-chardev','-mon','-pidfile','-boot','-vnc','-iscsi'):
            continue
        cmd+=[key,val.replace('+pve0','') if key=='-machine' else val]
    assert any('id=fnoscheck,' in opt for opt in cmd)

def qmp(op, **args):
    f.write(json.dumps(dict(execute=op,arguments=args)).encode()+b'\n')
    while True:
        data=json.loads(f.readline())
        if 'error' in data:
            raise RuntimeError(data)
        if 'return' in data:
            return data['return']

def api(op, **args):
    def send(data):
        monitor.stdin.write(json.dumps(data)+'\n')
        monitor.stdin.flush()
    send([op,args])
    while True:
        response=json.loads(monitor.stdout.readline())
        if 'data' in response:
            return response['data']
        send({'return':qmp(response['execute'],**response['arguments'])})

def hotplug():
    devices={}
    for k,port in r['ports'].items():
        devices['sata'+k]=dict(driver='ide-hd',bus=port['bus'],unit=0)
    for name,slot in r['slots'].items():
        if name.startswith('nvme'):
            devices[name]=dict(driver='nvme',bus=slot[0])
    def wait_count(expected):
        for _ in range(320):
            vm.stdin.write(b'disks\n')
            vm.stdin.flush()
            for line in vm.stdout:
                print(line.decode(errors="replace").strip())
                if line.startswith(b'HOTPLUG '):
                    break
            if int(line.split()[1])==expected:
                return
            time.sleep(.2)
        raise RuntimeError((expected,line))
    wait_count(0)
    for name, dev in devices.items():
        qmp('blockdev-add',driver='null-co',**{'node-name':name})
        qmp('device_add',id=name,drive=name,serial=name,**dev)
    wait_count(len(devices))
    time.sleep(2)
    vm.stdin.write(b'topology\n')
    vm.stdin.flush()
    for line in vm.stdout:
        print(line.decode(errors="replace").strip())
        if line.startswith(b'TOPOLOGY-END'):
            break
    else:
        raise RuntimeError("missing online topology")
    for name in devices:
        qmp('device_del',id=name)
    wait_count(0)
    print('HOTPLUG OK',len(devices))

def timeout(*args):
    raise TimeoutError(n)

signal.signal(signal.SIGALRM, timeout)
signal.alarm(155)
with tempfile.TemporaryDirectory() as tmp, socket.socket(socket.AF_UNIX) as sock:
    path=tmp+'/qmp'
    vm=sp.Popen(cmd+['-S','-qmp','unix:'+path+',server=on,wait=off'],stdin=sp.PIPE,stdout=sp.PIPE)
    try:
        while vm.poll() is None:
            try:
                sock.connect(path)
                break
            except (FileNotFoundError,ConnectionRefusedError):
                time.sleep(.02)
        f=sock.makefile('rwb',buffering=0)
        json.loads(f.readline())
        qmp('qmp_capabilities')
        assert qmp('query-kvm')['enabled']
        print('KVM enabled')
        monitor=sp.Popen(['perl','-I'+str(root),str(Path(__file__).with_name('monitor.pl')),n],
                         stdin=sp.PIPE,stdout=sp.PIPE,text=True)
        caps=api('capabilities')
        if mode in ('full','partial'):
            cold=api('status')
            boot_inputs={key:v['input'] for key,v in cold.items() if 'input' in v}
            first=api('events',after=0,limit=32)
            print('COLD',json.dumps([boot_inputs,first['latest']]))
        if mode=='runtime':
            print('START',json.dumps(api('status')))
            for key,cap in caps.items():
                if cap['type']=='button':
                    api('action',id=key,action='press')
                if key in ('cpu-fan','system-fan','board-temperature'):
                    api('action',id=key,action='set',value={'cpu-fan':1500,'system-fan':1800,'board-temperature':51000}[key])
            print('INPUT',json.dumps(api('status')))
        qmp('cont')
        for line in vm.stdout:
            print(line.decode(errors='replace').strip(),flush=True)
            if line.startswith(b'power '):
                if 'power-restore' in caps:
                    print('RESTORE',json.dumps(api('get',id='power-restore')))
                vm.stdin.write(b'\n')
                vm.stdin.flush()
            if line.startswith(b'LED '):
                _, role, index, color, on, rc = line.decode().split()
                role=['power','status','network','disk-'+str(int(index)+1)][int(role)]
                color=['white','blue','red','power'][int(color)]
                b=p['bindings'].get(role+'-'+color) or p['bindings'].get(role+'-led')
                if b:
                    ec=b.get('space')=='ec'
                    raw=qmp('qom-get',path='/machine/peripheral/'+b['device'],
                            property='registers' if ec else 'current-value')
                    if ec:
                        import base64
                        raw=base64.b64decode(raw)[b['offset']]
                        expected=b['enabled' if int(on) else 'disabled']
                    else:
                        mask=next(d['write'] for d in p['devices'] if d['id']==b['device'])
                        raw &= mask
                        expected=mask if int(on)^b['activeLow'] else 0
                    print('READ',role,color,raw,expected,rc)
                else:
                    print('MISSING',role,color)
                vm.stdin.write(b'\n')
                vm.stdin.flush()
            if b'BOARD-END'  in line:
                if mode=='hotplug':
                    hotplug()
                if mode=='full':
                    for key,cap in caps.items():
                        if cap.get('writable') and cap['type']=='fan':
                            api('action',id=key,action='set',value=1640)
                            assert api('get',id=key)['input']==1640
                            print('CHANGED',key,1640)
                            break
                end=api('status')
                print('FINAL',json.dumps(end))
                after=0
                items=[]
                while True:
                    page=api('events',after=after,limit=32)
                    if not page['items']:
                        break
                    items.extend(page['items'])
                    assert items[-1]['seq']>after
                    after=items[-1]['seq']
                print('EVENTS',json.dumps(items))
                if mode=='runtime':
                    qmp('system_reset')
                    time.sleep(.15)
                    print('RESET',json.dumps(api('status')))
                    api('action',id='all',action='restore')
                    print('DEFAULT',json.dumps(api('status')))
                    assert api('events',after=after-1,limit=1)['items'][0]==items[-1]
                    qmp('quit')
                else:
                    vm.stdin.write(b'\n')
                    vm.stdin.flush()
                monitor.stdin.close()
                assert monitor.wait(timeout=2)==0
                break
        assert vm.wait(timeout=5)==0
    finally:
        if 'monitor' in locals() and monitor.poll() is None:
            monitor.kill()
            monitor.wait()
        if vm.poll() is None:
            vm.kill()
            vm.wait()
