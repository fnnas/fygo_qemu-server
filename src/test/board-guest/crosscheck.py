"""Check relationships across guest runs using machine dossiers, without QEMU."""
import json
from pathlib import Path
import sys


def read(path):
    return Path(path).read_text(encoding='utf-8')


def check(folder, storage, runtime):
    def load(name):
        return json.loads(read(folder / (name + '.json')))

    def require(ok, field):
        if not ok:
            raise ValueError(f'{folder.name}: {field}')

    profile = load('machine')
    require(profile['features'] == runtime['features'], 'feature list')
    identity = storage['pve']
    # Some variants switch disk tables after DMI probing, outside smbios.rules.
    if profile['cpu']:
        negative = profile['cpu'].startswith('非 ')
        marker = profile['cpu'].removeprefix('非 ')
        require(bool(identity['cpu'].strip()) and
                (marker.lower() in identity['cpu'].lower()) != negative, 'CPU variant')
    for mode in ('full', 'partial', 'empty'):
        require(storage[mode]['dmi'] == identity['dmi'], mode + ' DMI')

    full = storage['full']['disks']
    partial = storage['partial']['disks']
    require(not storage['empty']['disks'], 'empty disks')
    require(storage['online'] == full and storage['hotplug'] == len(full), 'online topology')
    slots = {}
    subset = set()
    for kind in ('nvme', 'sata'):
        rows = sorted(load(kind)['slots'], key=lambda row: row['location'])
        for index, row in enumerate(rows):
            key = kind + str(index)
            slots[key] = row['location']
            if index % 2:
                subset.add(key)
    require({key: disk['location'] for key, disk in full.items()} == slots, 'locations')
    require(partial == {key: full[key] for key in subset}, 'partial topology')

    ports = {row['port']: row for row in load('iomap')['rows']}
    if 'PORT_BASEBOARD_TEMPERATURE' in ports:
        require(runtime['fan'][2] == 51, 'board temperature')
    if 'PORT_BOOT_ON_POWER' in ports:
        port = ports['PORT_BOOT_ON_POWER']
        address = (port['io'], port.get('offset', port.get('phy_addr')))
        # Guest writes off then on. MMIO is active low, EC preserves bit 1.
        expected = {
            ('devio_sio', 0xf4): [0x80, 0xa0],
            ('devio_mmio', 0xfe001020): [1, 0],
            ('devio_ec', 0x90e9): [2, 3],
        }
        require(address in expected, f'unknown power register {address}')
        require([row['raw'] for row in runtime['power']] == expected[address],
                'power register values')


def main(root, storage, runtime):
    records = json.loads(read(storage))
    observations = json.loads(read(runtime))
    expected = set()
    for path in sorted(Path(root).glob('*/machine.json')):
        profile = json.loads(read(path))
        if profile['arch'] != 'x86' or not profile['edition']:
            continue
        key = path.parent.name
        expected.add(key)
        check(path.parent, records[key], observations[key])
    tested = {key for key, value in records.items() if 'excluded' not in value}
    if not expected or tested != expected or observations.keys() != expected:
        raise ValueError('mismatched dossier, storage and runtime sets')
    print(f'Cross-checked {len(expected)} boards')


if __name__ == '__main__':
    main(*sys.argv[1:])
