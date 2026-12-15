"""Exercise incoming migration without moving data outside the disposable container."""
import json
import subprocess as sp
import tempfile
import time
from pathlib import Path

def request(cmd,**arguments):
    vm.stdin.write(json.dumps(dict(execute=cmd,arguments=arguments))+'\n')
    vm.stdin.flush()
    while True:
        obj=json.loads(vm.stdout.readline())
        if 'error' in obj:
            raise RuntimeError(obj)
        if 'return' in obj:
            return obj['return']

def complete():
    for _ in range(300):
        state=request('query-migrate')
        if state.get('status')=='completed':
            return
        if state.get('status')=='failed':
            raise RuntimeError(state)
        time.sleep(.02)
    raise TimeoutError(state)

with tempfile.TemporaryDirectory() as tmp:
    uri='file:'+tmp+'/vm'
    for incoming in [False,True]:
        args=['/qemu/build/qemu-system-x86_64','-L','/usr/share/kvm','-machine','q35',
              '-accel','kvm','-m','128','-nodefaults','-display','none','-S','-qmp','stdio',
              '-device','it8613e-superio,id=sio,hwm-addr=2608',
              '-device','it5570,id=ec,sio-addr=78,mailbox=on',
              '-device','gpio,id=key,addr=0xfd6d0960,size=2,gpio-mask=2,default=2']
        if incoming:
            args+=['-incoming','defer']
        with sp.Popen(args,stdin=sp.PIPE,stdout=sp.PIPE,text=True) as vm:
            try:
                assert 'QMP' in json.loads(vm.stdout.readline())
                request('qmp_capabilities')
                assert request('query-kvm')['enabled']
                values=[('sio','fan2-rpm',1500),('ec','fan2-rpm',1900)]
                if incoming:
                    request('migrate-incoming',uri=uri)
                    complete()
                    for dev,prop,value in values+[('key','current-value',0)]:
                        assert request('qom-get',path='/machine/peripheral/'+dev,property=prop)==value
                else:
                    for dev,prop,value in values:
                        request('qom-set',path='/machine/peripheral/'+dev,property=prop,value=value)
                    request('gpio',id='key',value=0)
                    request('migrate',uri=uri)
                    complete()
            finally:
                request('quit')
print('KVM migration readback OK')
