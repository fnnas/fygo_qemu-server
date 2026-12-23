#!/usr/bin/perl

use v5.36;
use lib qw(..);
use Test::More;
use Test::MockModule;
use PVE::QemuServer;
use PVE::QemuServer::PCI;

my %pci = (
    '0000:00:02.0' => { class => '0x030000', vendor => '0x8086' },
    '0000:01:00.0' => { class => '0x030200', vendor => '0x10de', nvidia => 1 },
    '0000:01:00.1' => { class => '0x040300', vendor => '0x10de' },
    '0000:02:00.0' => { class => '0x020000', vendor => '0x8086' },
);
my $sysfs = Test::MockModule->new('PVE::SysFSTools');
$sysfs->mock(
    lspci => sub($filter) {
        return [
            map { { id => $_, $pci{$_}->%* } }
            sort grep { index($_, $filter) == 0 } keys %pci
        ];
    },
);
my @alternatives = ('0000:00:02.0', '0000:01:00.0');
my $live_migration_capable = 0;
my $mapping = Test::MockModule->new('PVE::Mapping::PCI');
$mapping->mock(
    find_on_current_node => sub {
        return [map { { path => $_ } } @alternatives];
    },
);
$mapping->mock(
    config => sub {
        return { ids => { gpu => { 'live-migration-capable' => $live_migration_capable } } };
    },
);
$mapping->mock(assert_valid => sub { return; });

sub command($conf, $vga = { type => 'mdev' }, $arch = 'x86_64') {
    my $devices = [];
    PVE::QemuServer::PCI::print_hostpci_devices(
        8006,
        { machine => 'pc', bios => 'ovmf', %$conf },
        $devices,
        $vga,
        0,
        $arch,
        {},
        1,
    );
    return join(' ', @$devices);
}

my $mixed = {
    hostpci0 => '0000:00:02.0,mdev=i915-GVTg_V5_4,display=1,ramfb=1',
    hostpci1 => '0000:02:00.0',
};
my $cmd = command($mixed);
like(
    $cmd,
    qr/vfio-pci-nohotplug,sysfsdev=.*?,id=hostpci0.*?,display=on,ramfb=on,x-igd-opregion=on/,
    'Intel mdev uses the managed UUID and receives display, RAMFB and opregion',
);
unlike($cmd, qr/x-ramfb-migrate/, 'ordinary VFIO keeps migration disabled');
like($cmd, qr/vfio-pci,host=0000:02:00.0,id=hostpci1/, 'NIC keeps ordinary VFIO driver');
unlike($cmd, qr/host=0000:02:00.0\S*(?:display|ramfb|opregion)/, 'NIC gets no display properties');

$cmd = command({ hostpci0 => '0000:01:00,display=1' });
like($cmd, qr/id=hostpci0\.0\S*,display=on/, 'graphics function is displayed');
unlike(
    $cmd,
    qr/id=hostpci0\.1\S*(?:display|ramfb|opregion)/,
    'audio function gets no display flags',
);
unlike($cmd, qr/nohotplug|x-ramfb-migrate/, 'display without RAMFB keeps normal VFIO type');
$cmd = command({ hostpci0 => '0000:01:00.0,mdev=nvidia-123,display=1,ramfb=1' });
like(
    $cmd,
    qr/vfio-pci-nohotplug,host=0000:01:00.0/,
    'new NVIDIA VF mode preserves display selection',
);
unlike($cmd, qr/x-igd-opregion/, 'NVIDIA receives no Intel-only property');

$cmd = command($mixed, { type => 'std' });
unlike(
    $cmd,
    qr/display=on|ramfb=on|nohotplug|opregion/,
    'other VGA modes do not activate VFIO display',
);
$cmd = command({ hostpci0 => 'mapping=gpu,display=1' });
like($cmd, qr/display=on/, 'mapped graphics assignment works');
$live_migration_capable = 1;
$cmd = command({ hostpci0 => 'mapping=gpu,display=1,ramfb=1' });
like(
    $cmd,
    qr/vfio-pci-nohotplug,.*enable-migration=on,.*display=on,ramfb=on,x-ramfb-migrate=on/,
    'migration-capable mapped GPU preserves its firmware framebuffer state',
);
$live_migration_capable = 0;

for my $case (
    [{ hostpci0 => '0000:00:02.0,x-vga=1' }, 'none'],
    [{ hostpci15 => 'mapping=gpu,x-vga=on' }, 'none'],
    [{ hostpci0 => '0000:00:02.0,x-vga=0' }, 'virtio'],
    [{ vga => 'virtio', hostpci0 => '0000:00:02.0,x-vga=1' }, 'virtio'],
    [{ vga => 'memory=32', hostpci0 => '0000:00:02.0,x-vga=1' }, 'virtio'],
) {
    my ($conf, $expected) = @$case;
    my $vga = { type => 'virtio' };
    command($conf, $vga, 'aarch64');
    is($vga->{type}, $expected, 'primary passthrough resolves the actual ARM display');
    is(
        !!PVE::QemuServer::vga_conf_uses_spice({ arch => 'aarch64', %$conf }),
        !!PVE::QemuServer::vga_uses_spice($vga),
        'reported SPICE capability matches the display selected during command generation',
    );
}

for my $case (
    [{}, qr/requires a graphics hostpci/, 'missing display device'],
    [{ hostpci0 => '0000:02:00.0,display=1' }, qr/requires a PCI graphics/, 'NIC display'],
    [
        { hostpci0 => '0000:02:00.0,mdev=accelerator,display=1' },
        qr/requires a PCI graphics/,
        'non-GPU mdev',
    ],
    [
        { hostpci0 => '0000:00:02.0,ramfb=1' },
        qr/ramfb requires display=1/,
        'RAMFB without display',
    ],
    [
        { hostpci0 => '0000:00:02.0,display=1,legacy-igd=1' },
        qr/not compatible with legacy-igd/,
        'legacy IGD conflict',
    ],
    [{ %$mixed, bios => 'seabios' }, qr/requires UEFI/, 'legacy firmware with RAMFB'],
    [
        { %$mixed, hostpci2 => '0000:01:00.0,display=1,ramfb=1' },
        qr/only one VFIO/,
        'duplicate firmware framebuffer',
    ],
) {
    eval { command($case->[0]); };
    like($@, $case->[1], "reject $case->[2]");
}
push @alternatives, '0000:02:00.0';
eval { command({ hostpci0 => 'mapping=gpu,mdev=i915-test,display=1' }); };
like($@, qr/requires a PCI graphics/, 'reject a non-graphics alternative before mdev selection');
pop @alternatives;

my $tools = Test::MockModule->new('PVE::Tools');
$tools->mock(dir_glob_regex => sub { return 1; });
is(
    PVE::QemuServer::print_egl_headless({ type => 'mdev' }),
    'egl-headless,gl=core',
    'DMA-BUF rendering is enabled by default',
);
is(
    PVE::QemuServer::print_egl_headless({ type => 'mdev', gl => 0 }),
    undef,
    'CPU region display can explicitly disable EGL',
);
is(
    PVE::QemuServer::print_egl_headless({ type => 'mdev', rendernode => '/dev/dri/renderD129' }),
    'egl-headless,gl=core,rendernode=/dev/dri/renderD129',
    'explicit host render node is passed',
);
is(
    PVE::QemuServer::print_egl_headless({ type => 'virtio-gl' }),
    'egl-headless,gl=core',
    'VirGL keeps its EGL backend',
);
$tools->mock(dir_glob_regex => sub { return 0; });
eval { PVE::QemuServer::print_egl_headless({ type => 'mdev' }); };
like($@, qr/no DRM render node/, 'missing host render node has an actionable error');

for my $type (qw(mdev ramfb virtio virtio-gl qxl qxl4)) {
    ok(PVE::QemuServer::vga_uses_spice({ type => $type }), "$type enables the SPICE console");
}
for my $type (qw(std none serial0)) {
    ok(!PVE::QemuServer::vga_uses_spice({ type => $type }),
        "$type keeps its previous console mode");
}
is(PVE::QemuServer::vga_conf_has_spice('mdev'), 0, 'mdev is never treated as a QXL monitor count');
is(PVE::QemuServer::vga_conf_has_spice('qxl4'), 4, 'QXL monitor count is preserved');
is(
    PVE::QemuServer::print_vga_device({ bios => 'ovmf' }, { type => 'ramfb' }, 'x86_64', '11.0'),
    'ramfb,id=vga,x-migrate=on',
    'standalone RAMFB preserves state on older machines and has no PCI properties',
);
eval { PVE::QemuServer::print_vga_device({}, { type => 'ramfb' }, 'x86_64', '11.0'); };
like($@, qr/requires UEFI/, 'standalone RAMFB rejects legacy firmware');

my $schema = {
    type => 'object',
    additionalProperties => 0,
    properties => PVE::QemuServer::json_config_properties({}, 0),
};
for my $vga ('mdev', 'mdev,gl=0', 'mdev,rendernode=/dev/dri/renderD128', 'ramfb') {
    eval { PVE::JSONSchema::validate({ vga => $vga }, $schema); };
    is($@, '', "API accepts $vga");
}
eval {
    PVE::JSONSchema::validate({ vga => 'mdev,rendernode=/dev/dri/renderD128,foo=bar' },
        $schema);
};
ok($@, 'API rejects unknown display properties');
eval { PVE::JSONSchema::validate({ vga => 'mdev,rendernode=/tmp/renderD128' }, $schema); };
ok($@, 'API rejects non-DRM render paths');
my $filename = '/etc/pve/qemu-server/8006.conf';
my $raw = "vga: mdev,gl=0\nhostpci0: $mixed->{hostpci0}\n\n[PENDING]\nvga: ramfb\n\n"
    . "[snap]\nvga: mdev,rendernode=/dev/dri/renderD128\nhostpci0: $mixed->{hostpci0}\nsnaptime: 1\n";
my $config = PVE::QemuServer::parse_vm_config($filename, $raw, 1);
my $roundtrip = PVE::QemuServer::parse_vm_config(
    $filename, PVE::QemuServer::write_vm_config($filename, $config), 1,
);
is($roundtrip->{vga}, 'mdev,gl=0', 'display mode survives config serialization');
is($roundtrip->{hostpci0}, $mixed->{hostpci0}, 'per-device switches survive serialization');
is($roundtrip->{pending}->{vga}, 'ramfb', 'pending display survives serialization');
is(
    $roundtrip->{snapshots}->{snap}->{hostpci0},
    $mixed->{hostpci0},
    'snapshot configuration preserves display switches',
);

{
    my $qemu = Test::MockModule->new('PVE::QemuServer');
    my @monitor;
    $qemu->mock(load_defaults => sub { return {}; });
    $qemu->mock(mon_cmd => sub { push @monitor, [@_]; });
    my $config_mock = Test::MockModule->new('PVE::QemuConfig');
    $config_mock->mock(write_config => sub { });
    my $cgroup = Test::MockModule->new('PVE::QemuServer::CGroup');
    $cgroup->mock(new => sub { return bless {}, 'PVE::QemuServer::CGroup'; });
    my $pending = {
        vga => 'std',
        hostpci0 => '0000:00:02.0',
        pending => { vga => 'mdev,gl=0', hostpci0 => $mixed->{hostpci0} },
    };
    my $errors = {};
    PVE::QemuServer::vmconfig_hotplug_pending(8006, $pending, {}, undef, $errors);
    is_deeply($errors, {}, 'display updates remain pending without hotplug errors');
    is($pending->{vga}, 'std', 'running display mode is not replaced');
    is($pending->{hostpci0}, '0000:00:02.0', 'running PCI assignment is not replaced');
    is($pending->{pending}->{hostpci0}, $mixed->{hostpci0}, 'RAMFB update waits for shutdown');
    $pending->{pending} = { delete => 'hostpci0,vga' };
    PVE::QemuServer::vmconfig_hotplug_pending(8006, $pending, {}, undef, $errors);
    is($pending->{pending}->{delete}, 'hostpci0,vga', 'display removal waits for shutdown');
    is_deeply(\@monitor, [], 'display updates and removal never send hotplug commands');
}

{
    my $card = 'pcie=1,tb-dock=tbdock0,tb-slot=2';
    my $vm = {
        machine => 'q35',
        thunderbolt0 => 'usb4-generic',
        tbdock0 => 'host=thunderbolt0,port=1',
        hostpci0 => "0000:01:00,$card,rombar=0,vendor-id=0x1234",
        hostpci1 => 'mapping=gpu,pcie=1,tb-dock=tbdock0,tb-slot=1',
        boot => 'order=hostpci0;hostpci1',
    };
    my $eight = join(';', map { "03:00.$_" } 0 .. 7);
    my $seven = join(';', map { "03:00.$_" } 0 .. 6);
    for my $case (
        ['00:02.0;0000:00:02.0', qr/overlaps/],
        ['01:00;0000:01:00.1', qr/overlaps/],
        ["$eight;02:00.0", qr/eight functions/],
        ["$seven;01:00", qr/eight functions/],
        ['01:00,mdev=test', qr/single PCI function/],
        ['01:00.0;02:00.0,mdev=test', qr/single PCI function/],
        ['01:00.0,mapping=gpu', qr/either host or mapping/],
    ) {
        my $changes = { hostpci0 => "$case->[0],$card" };
        eval { PVE::QemuServer::NVMe::validate_update($vm, $changes, []) };
        like($@, $case->[1], "reject invalid dock assignment $case->[0]");
    }
    my $validate = sub($changes, $deletions = [], $pending = {}) {
        eval {
            PVE::QemuServer::NVMe::validate_update(
                { %$vm, pending => $pending },
                $changes,
                $deletions,
            );
        };
        return $@;
    };
    is($validate->({ hostpci0 => "$eight,$card" }), '', 'eight functions fit in a dock slot');
    like($validate->({ hostpci2 => '01:00.1' }), qr/overlaps/,
        'board function conflicts with dock');
    like(
        $validate->({ hostpci0 => "02:00,$card" }, [], { hostpci2 => '02:00.0' }),
        qr/overlaps/,
        'pending board assignment conflicts with new dock',
    );
    is(
        $validate->({ hostpci0 => "02:00,$card" }, ['hostpci2'], { hostpci2 => '02:00.0' }),
        '',
        'deleting the other assignment in the same update frees its address',
    );
    is($validate->({ hostpci2 => '0001:01:00.0' }), '', 'different PCI domains do not overlap');
    is(
        $validate->({ hostpci0 => "01:00.0,$card", hostpci2 => '01:00.1' }),
        '',
        'sibling functions can be selected separately',
    );
    is(
        $validate->({ hostpci0 => "00:02.0,mdev=test,$card", hostpci2 => '00:02.0,mdev=test' }),
        '',
        'MDev instances may share a parent',
    );

    my $devices = [];
    {
        local $pci{'0000:01:00.0'}->{iommugroup} = 0;
        local $pci{'0000:01:00.1'}->{iommugroup} = 0;
        local $pci{'0000:00:02.0'}->{iommugroup} = 1;
        my $other = 'pcie=1,tb-dock=tbdock0,tb-slot=1';
        my $first = "01:00.0,$card";
        like(
            $validate->({ hostpci0 => $first, hostpci1 => '01:00.1' }),
            qr/IOMMU group 0 cannot span/,
            'separate DMA spaces reject a split group including group zero',
        );
        is(
            $validate->({ hostpci0 => $first, hostpci1 => "01:00.1,$other" }),
            '',
            'same dock shares a DMA space',
        );
        is(
            $validate->({ hostpci0 => $first, hostpci1 => "01:00.1,mdev=test,$other" }),
            '',
            'MDev parents do not reserve a physical group',
        );
        like(
            $validate->({ hostpci0 => $first }, [], { hostpci2 => '01:00.1' }),
            qr/IOMMU group 0 cannot span/,
            'pending assignment reserves its group',
        );
        is(
            $validate->({ hostpci0 => $first }, ['hostpci2'], { hostpci2 => '01:00.1' }),
            '',
            'atomic move frees the old group',
        );

        my $choose = sub($fixed, $candidates) {
            my $parsed = {
                hostpci0 => { 'tb-dock' => 'tbdock0', ids => $candidates },
                hostpci10 => { ids => [[$fixed]] },
            };
            return PVE::QemuServer::PCI::choose_hostpci_devices($parsed, 8006, 1)->{hostpci0}
                ->{ids}->[0]->{id};
        };
        my $one = { id => '01:00.0', iommugroup => 0 };
        my $two = { id => '01:00.1', iommugroup => 0 };
        my $free = { id => '02:00.0', iommugroup => 2 };
        is($choose->($one, [[$one], [$free]]), $free->{id}, 'later fixed address has priority');
        is($choose->($one, [[$two], [$free]]), $free->{id}, 'skip conflicting group');
        my @large = map { { id => "03:00.$_", iommugroup => 3 } } 0 .. 8;
        is($choose->($one, [\@large, [$free]]), $free->{id}, 'skip oversized alternative');
        is(
            $choose->($one, [[$large[0], $large[0]], [$free]]),
            $free->{id},
            'skip repeated function',
        );
        my $pair = {
            hostpci0 => { 'tb-dock' => 'tbdock0', ids => [[$one], [$free]] },
            hostpci1 => { 'tb-dock' => 'tbdock1', ids => [[$one], [$two]] },
        };
        my $got = PVE::QemuServer::PCI::choose_hostpci_devices($pair, 8006, 1);
        is(
            $got->{hostpci0}->{ids}->[0]->{id},
            $free->{id},
            'leave the only usable group to the other dock',
        );
        is($got->{hostpci1}->{ids}->[0]->{id}, $one->{id}, 'keep preferred compatible candidate');
        eval { $choose->($one, [[$two], [$one]]) };
        like($@, qr/could not find a free device/, 'all mappings conflict');
    }
    my (undef, undef, undef, $chosen) = PVE::QemuServer::PCI::print_hostpci_devices(
        8006, $vm, $devices, {}, 0, 'x86_64', {}, 1,
    );
    is_deeply($devices, [], 'internal cards do not allocate mainboard root ports');
    is_deeply($chosen->{hostpci0}->{dock_functions}, [
        { host => '0000:01:00.0', id => 'hostpci0.0', rombar => '0',
            'x-pci-vendor-id' => '0x1234' },
        { host => '0000:01:00.1', id => 'hostpci0.1' },
    ], 'keep every function, with overrides on the first');
    is($chosen->{hostpci1}->{dock_functions}->[0]->{host}, '0000:00:02.0',
        'mapped card uses the reserved alternative');
    is_deeply(PVE::QemuServer::device_bootorder($vm), {}, 'do not boot through a dock');
    for my $model (qw(usb4-generic tb3-titan-ridge tb3-alpine-ridge tb3-ice-lake)) {
        my ($hosts, $docks, $order) = PVE::QemuServer::Thunderbolt::topology(
            { %$vm, thunderbolt0 => $model }, {},
        );
        my @args = PVE::QemuServer::Thunderbolt::devices(
            $hosts, $docks, $order, undef, 1, 8006, $chosen,
        );
        like(join(' ', @args), qr/x-pcie-slot1=.*hostpci1.*x-pcie-slot2=.*hostpci0\.1/,
            "$model accepts both internal slots");
    }
    for my $source ('mapping=gpu', '0000:00:02.0') {
        my $config = {
            %$vm,
            hostpci1 => "$source,mdev=i915-GVTg_V5_8,$card,rombar=0",
        };
        delete $config->{hostpci0};
        my $args = [];
        my (undef, undef, undef, $selected) = PVE::QemuServer::PCI::print_hostpci_devices(
            8006, $config, $args, {}, 0, 'x86_64', {}, 1,
        );
        is_deeply($args, [], 'no mainboard mdev');
        my $sysfsdev = '/sys/bus/mdev/devices/00000001-0000-0000-0000-000000008006';
        is_deeply(
            $selected->{hostpci1}->{dock_functions},
            [{ id => 'hostpci1', sysfsdev => $sysfsdev, rombar => '0' }],
            "$source uses exactly one mediated instance, never the parent",
        );
        my ($hosts, $docks, $order) = PVE::QemuServer::Thunderbolt::topology($config, {});
        my @ports = PVE::QemuServer::Thunderbolt::devices(
            $hosts, $docks, $order, undef, 1, 8006, $selected,
        );
        like(join(' ', @ports), qr/x-pcie-slot2=.*sysfsdev.*000000008006/, 'mdev on slot 2');
    }
    my $chain = {
        %$vm,
        tbdock3 => 'parent=tbdock0,port=1,disconnected=1',
        hostpci1 => 'mapping=gpu,pcie=1,tb-dock=tbdock3,tb-slot=1',
    };
    my ($hosts, $docks, $order) = PVE::QemuServer::Thunderbolt::topology($chain, {});
    my @ports = PVE::QemuServer::Thunderbolt::devices(
        $hosts, $docks, $order, undef, 1, 8006, $chosen,
    );
    like(
        join(' ', @ports),
        qr/id=thunderbolt0-port1,\S*mem-reserve=256M,pref64-reserve=8G/,
        'reserve both MMIO windows before connecting the child GPU',
    );
    like(
        join(' ', @ports),
        qr/id=thunderbolt0-port2,\S*mem-reserve=32M/,
        'unrelated port keeps its default window',
    );
    for my $bad (
        ["0000:00:02.7,$card", qr/already in use/],
        ['0000:00:02.7,pcie=1,tb-slot=1', qr/specify both/],
        ['0000:00:02.7,pcie=1,tb-dock=tbdock3,tb-slot=1', qr/missing Thunderbolt/],
        ['0000:00:02.7,tb-dock=tbdock0,tb-slot=1', qr/requires pcie/],
        ['0000:00:02.7,pcie=1,tb-dock=tbdock0,tb-slot=1,x-vga=1', qr/x-vga/],
        ['0000:00:02.7,pcie=1,tb-dock=tbdock0,tb-slot=1,mdev=test,display=1', qr/display/],
    ) {
        eval { PVE::QemuServer::NVMe::validate_update($vm, { hostpci1 => $bad->[0] }, []) };
        like($@, $bad->[1], "reject $bad->[0]");
    }
    eval { PVE::QemuServer::NVMe::validate_update($vm, {}, ['tbdock0']) };
    like($@, qr/missing Thunderbolt/, 'prevent removal of a referenced dock');
}

done_testing();
