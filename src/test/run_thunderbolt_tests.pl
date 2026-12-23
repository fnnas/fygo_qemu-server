use strict;
use warnings;

use PVE::JSONSchema;
use PVE::QemuMigrate::Helpers;
use PVE::QemuServer;
use PVE::QemuServer::NVMe;
use PVE::QemuServer::Thunderbolt;
use Test::MockModule;
use Test::More;

for my $case (
    ['usb4-generic'],
    ['intel-adl', '8086', '466e', '463f'],
    ['asm4242', '1b21', '2423', '2423'],
    ['amd', '1022', '14cd', '14cd'],
    ['tb3-ice-lake', '8086', '8a1d', '8a1f'],
) {
    my ($model, $vendor, @ids) = @$case;
    my ($h, $d, $o) = PVE::QemuServer::Thunderbolt::topology(
        { machine => 'q35', thunderbolt1 => $model }, {},
    );
    my @args = PVE::QemuServer::Thunderbolt::devices($h, $d, $o, undef, 1, 123);
    my $tail = $model eq 'tb3-ice-lake' ? 'ffff-ffffffffffff' : '8000-564d54420000';
    like(join(' ', @args), qr/uuid=0000007b-5442-4001-$tail/, "$model peer UUID matches Linux");
    for my $port (1, 2) {
        my ($bridge) = grep { /^usb4-tunnel-port,id=thunderbolt1-port$port,/ } @args;
        if (!$vendor) {
            ok($bridge, "generic tunnel port $port exists");
            unlike($bridge, qr/board-(vendor|device)=/, "port $port keeps the QEMU root port ID");
            next;
        }
        my $device = $ids[$port - 1];
        like(
            $bridge,
            qr/,board-vendor=0x$vendor,board-device=0x$device(?:,|$)/,
            "$model port $port has the expected PCI identity without a dock",
        );
    }
    unlike(join("\n", @args), qr/usb4-host,.*board-vendor/, "$model keeps its NHI identity");
}

my $conf = {
    arch => 'x86_64',
    machine => 'q35',
    thunderbolt0 => 'usb4-generic',
    thunderbolt1 => 'tb3-alpine-ridge',
    tbdock0 => 'host=thunderbolt0,port=2',
    tbdock1 => 'host=thunderbolt1,port=1',
    nvme0 => 'local:vm-100-disk-0,nvme-dock=tbdock0,serial=Dock%201',
    nvme1 => 'local:vm-100-disk-1',
};

PVE::JSONSchema::validate(
    $conf,
    { type => 'object', properties => PVE::QemuServer::json_config_properties({}, 1) },
);
my $groups = PVE::QemuServer::NVMe::topology($conf);
ok(!$groups->{nvme0} && $groups->{nvme1}, 'a dock disk does not allocate a direct NVMe controller');
is_deeply(
    PVE::QemuServer::get_default_bootdevices($conf),
    ['nvme1'],
    'the direct disk remains the default boot device',
);

my ($hosts, $docks, $order) = PVE::QemuServer::Thunderbolt::topology(
    $conf,
    { nvme0 => PVE::QemuServer::Drive::parse_drive('nvme0', $conf->{nvme0}) },
);
my $devices = join("\n", PVE::QemuServer::Thunderbolt::devices($hosts, $docks, $order, undef, 1));
unlike($devices, qr/id=thunderbolt1-.*board-vendor/, 'Alpine Ridge uses native switch IDs');
like($devices, qr/tunnel-port2=thunderbolt0-port2/, 'the second port has its own tunnel');
like($devices, qr/id=thunderbolt0-port2,.*usb4-port=2/, 'USB4 ACPI port numbering is one-based');
like(
    $devices,
    qr/usb4-host,id=thunderbolt1,.*ports=1,profile=tb3-alpine-ridge/,
    'Alpine Ridge profile',
);
like(
    $devices,
    qr/usb4-tb3-tunnel-dsp,id=thunderbolt1-port1,bus=thunderbolt1-switch/,
    'Alpine Ridge places the tunnel below the discrete controller switch',
);
unlike($devices, qr/id=thunderbolt1-port2\b/, 'Alpine Ridge has only one tunnel port');
like(
    $devices,
    qr/usb4-device,id=tbdock0,bus=thunderbolt0\.0,port=2,dock=on,downstream-ports=3,serial=Dock 1,drive=drive-nvme0/,
    'the dock references the existing block backend and uses the decoded serial',
);

{
    my ($titan_hosts, $titan_docks, $titan_order) = PVE::QemuServer::Thunderbolt::topology(
        {
            machine => 'azw-me-pro-6',
            thunderbolt0 => 'tb3-titan-ridge',
            thunderbolt1 => 'tb3-titan-ridge',
            tbdock0 => 'host=thunderbolt0,port=2',
        },
        { nvme0 => { 'nvme-dock' => 'tbdock0' } },
    );
    my $cmd = join(
        "\n",
        PVE::QemuServer::Thunderbolt::devices(
            $titan_hosts, $titan_docks, $titan_order, undef, 1,
        ),
    );
    for my $host (qw(thunderbolt0 thunderbolt1)) {
        like($cmd, qr/usb4-tr-usp,id=$host-switch,bus=$host-root/,
            "$host has a Titan Ridge switch");
        like(
            $cmd,
            qr/usb4-tr-dsp,id=$host-nhi,bus=$host-switch/,
            "$host routes the NHI via its switch",
        );
        like(
            $cmd,
            qr/usb4-host,id=$host,bus=$host-nhi,.*profile=tb3-titan-ridge/,
            "$host attaches the NHI",
        );
        like($cmd, qr/usb4-tr-xhci,id=$host-xhci,bus=$host-xhci-port/, "$host has a separate xHCI");
        for my $port (1, 2) {
            like(
                $cmd,
                qr/usb4-tr-tunnel-dsp,id=$host-port$port,bus=$host-switch.*usb4-port=$port/,
                "$host tunnel $port uses its own downstream switch port",
            );
        }
    }
    unlike($cmd, qr/board-vendor/, 'Titan Ridge uses native switch IDs');
    my @chassis = $cmd =~ /\bchassis=(\d+)/g;
    my %chassis = map { $_ => 1 } @chassis;
    is(scalar(keys %chassis), scalar(@chassis), 'dual controllers use distinct PCIe chassis IDs');
    like(
        $cmd,
        qr/id=tbdock0,bus=thunderbolt0\.0,port=2,.*drive=drive-nvme0/,
        'disk stays on dock port 2',
    );
}

{
    my $tools = Test::MockModule->new('PVE::Tools');
    my $probe_mode = 'supported';
    $tools->mock(
        run_command => sub {
            my ($command, %options) = @_;
            is_deeply([@$command[0, 1]], ['/usr/bin/kvm', '-device'], 'probes the selected binary');
            if ($command->[2] eq 'help') {
                die "QEMU probe terminated by signal\n" if $probe_mode eq 'crash';
                $options{outfunc}->('name "usb4-device", bus usb4-bus');
                $options{outfunc}->('name "usb4-tunnel-port", bus PCI');
                $options{outfunc}->('name "usb4-host", bus PCI') if $probe_mode ne 'missing';
                for my $type (qw(usp dsp tunnel-dsp xhci)) {
                    next if $probe_mode eq 'missing-switch' && $type eq 'tunnel-dsp';
                    $options{outfunc}->(qq(name "usb4-tb3-$type", bus PCI));
                }
            } elsif ($command->[2] eq 'usb4-tunnel-dsp,help') {
                $options{outfunc}->('  x-reserve-for-dock=<bool>');
            } elsif ($command->[2] eq 'usb4-device,help') {
                $options{outfunc}->('  x-dock-nvme-hotplug=<bool>') if $probe_mode eq 'supported';
                $options{outfunc}->('  x-cable=<bool>') if $probe_mode eq 'supported';
            } else {
                die "unexpected QEMU probe: @$command\n";
            }
        },
    );

    my @args = ($hosts, $docks, $order, '/usr/bin/kvm', 0);
    my @live_devices = PVE::QemuServer::Thunderbolt::devices(@args);
    is_deeply(\@live_devices, [split("\n", $devices)], 'the registered devices pass the probe');

    $probe_mode = 'missing';
    eval { PVE::QemuServer::Thunderbolt::devices(@args) };
    like($@, qr/missing: usb4-host/, 'an incomplete device list fails even with exit status zero');

    $probe_mode = 'missing-switch';
    eval { PVE::QemuServer::Thunderbolt::devices(@args) };
    like($@, qr/missing: usb4-tb3-tunnel-dsp/, 'the selected switch type is required');

    $probe_mode = 'crash';
    eval { PVE::QemuServer::Thunderbolt::devices(@args) };
    like($@, qr/Could not query.*terminated by signal/, 'probe failures retain the actual error');
}

my $chain = {
    %$conf,
    tbdock0 => 'parent=tbdock2,port=3',
    tbdock2 => 'host=thunderbolt0,port=2',
    nvme1 => 'local:vm-100-disk-1,nvme-dock=tbdock2,nvme-dock-port=1,serial=One%252C',
    nvme2 => 'local:vm-100-disk-2,nvme-dock=tbdock2,nvme-dock-port=2,serial=Two%2C',
};
PVE::JSONSchema::validate(
    $chain,
    { type => 'object', properties => PVE::QemuServer::json_config_properties({}, 1) },
);
is_deeply(PVE::QemuServer::NVMe::topology($chain), {}, 'all disks use the Thunderbolt fabric');
my %chain_drives =
    map { $_ => PVE::QemuServer::Drive::parse_drive($_, $chain->{$_}) } qw(nvme0 nvme1 nvme2);
my ($chain_hosts, $chain_docks, $chain_order) =
    PVE::QemuServer::Thunderbolt::topology($chain, \%chain_drives);
my $chain_cmd = join(
    "\n",
    PVE::QemuServer::Thunderbolt::devices($chain_hosts, $chain_docks, $chain_order, undef, 1),
);
{
    my $detached = { %$chain, tbdock2 => "$chain->{tbdock2},disconnected=1" };
    PVE::JSONSchema::validate(
        $detached,
        { type => 'object', properties => PVE::QemuServer::json_config_properties({}, 1) },
    );
    my ($h, $d, $o) = PVE::QemuServer::Thunderbolt::topology($detached, \%chain_drives);
    my $cmd = join("\n", PVE::QemuServer::Thunderbolt::devices($h, $d, $o, undef, 1));
    like($cmd, qr/id=tbdock2,.*x-cable=off/, 'a disconnected dock starts with its cable out');
    unlike($cmd, qr/id=thunderbolt0-port2,.*x-force-tunnel=on/, 'no forced tunnel for a detached dock');
    like($cmd, qr/id=tbdock0,.*parent=tbdock2/, 'the downstream dock stays configured');
    like($cmd, qr/id=tb-nvme1,.*drive=drive-nvme1/, 'the disk stays configured');
    eval {
        PVE::QemuServer::NVMe::validate_update(
            $detached, { tbdock1 => 'host=thunderbolt0,port=2' }, [],
        );
    };
    like($@, qr/port 2 already has a dock/, 'a disconnected dock keeps its upstream port');

    my $qemu = Test::MockModule->new('PVE::QemuServer');
    my $config = Test::MockModule->new('PVE::QemuConfig');
    my $cgroup = Test::MockModule->new('PVE::QemuServer::CGroup');
    $config->mock(write_config => sub { });
    $cgroup->mock(new => sub { return bless {}, 'PVE::QemuServer::CGroup'; });
    my $cable = 1;
    my @changes;
    my @removed;
    my @vf_checks;
    $qemu->mock(
        mon_cmd => sub {
            my (undef, $command, %args) = @_;
            if ($command eq 'qom-list') {
                push @vf_checks, $cable ? 1 : 0;
                return $cable ? [{ name => 'hostpci3' }] : [];
            }
            is($args{path}, '/machine/peripheral/tbdock2', 'operate on the selected dock');
            is($args{property}, 'x-cable', 'use the virtual cable');
            return $cable if $command eq 'qom-get';
            die "unexpected QMP command '$command'" if $command ne 'qom-set';
            $cable = $args{value};
            push @changes, $cable ? 1 : 0;
        },
    );
    $qemu->mock(qemu_devicedelverify => sub { push @removed, $_[1]; });
    my $running = {
        %$chain,
        hostpci3 => '0000:00:02.7,pcie=1,tb-dock=tbdock0,tb-slot=1',
        hotplug => 'disk,usb',
        pending => {},
    };
    my $toggle = sub {
        my ($value) = @_;
        $running->{pending}->{tbdock2} = $value;
        my $errors = {};
        PVE::QemuServer::vmconfig_hotplug_pending(8006, $running, {}, undef, $errors);
        is_deeply($errors, {}, 'dock connection change reports no hotplug errors');
    };
    $toggle->($detached->{tbdock2});
    is($running->{tbdock2}, $detached->{tbdock2}, 'dock reports disconnected after drain');
    is_deeply([sort @removed], [qw(nvme0 nvme1 nvme2)], 'wait for disks throughout the subtree');
    $toggle->($chain->{tbdock2});
    is_deeply(\@vf_checks, [0, 1], 'verify child PCI removal and return on parent cable change');
    is_deeply(\@changes, [0, 1], 'reconnecting restores the same dock');
    is($running->{tbdock2}, $chain->{tbdock2}, 'upstream connection is preserved');
    is($running->{nvme0}, $chain->{nvme0}, 'child disk configuration is preserved');
    is_deeply($running->{pending}, {}, 'both connection changes apply immediately');

    $running->{hotplug} = 'disk';
    $toggle->($detached->{tbdock2});
    is($running->{pending}->{tbdock2}, $detached->{tbdock2}, 'USB hotplug disabled defers the change');
    is_deeply(\@changes, [0, 1], 'no runtime cable change when hotplug is disabled');
}

cmp_ok(
    index($chain_cmd, 'usb4-device,id=tbdock2,'),
    '<',
    index($chain_cmd, 'usb4-device,id=tbdock0,'),
    'parent dock precedes its child regardless of config index',
);
like(
    $chain_cmd,
    qr/id=tb-nvme1,bus=thunderbolt0\.0,parent=tbdock2,port=1,drive=drive-nvme1,serial=One%2C/,
    'a downstream disk keeps its own backend and serial is decoded once',
);
like(
    $chain_cmd,
    qr/id=tb-nvme2,bus=thunderbolt0\.0,parent=tbdock2,port=2,drive=drive-nvme2,serial=Two,,/,
    'different ports carry independent storage and commas are escaped',
);

for my $case (
    [{ tbdock2 => 'parent=tbdock0,port=1' }, [], qr/cannot form a cycle/],
    [{ tbdock2 => 'host=thunderbolt0,parent=tbdock0,port=2' }, [], qr/specify only one/],
    [{ tbdock2 => 'host=thunderbolt0,port=3' }, [], qr/has only two ports/],
    [{ tbdock2 => 'host=thunderbolt0' }, [], qr/an upstream port is required/],
    [{ tbdock2 => 'port=2,disconnected=1' }, [], qr/must be disconnected and have no port/],
    [{ tbdock3 => 'parent=tbdock0,port=1' }, [], qr/only one level of Thunderbolt dock cascading/],
    [{ tbdock3 => 'parent=tbdock2,port=1' }, [], qr/already has a chained dock/],
    [
        { nvme2 => 'local:vm-100-disk-2,nvme-dock=tbdock2,nvme-dock-port=3' },
        [],
        qr/already in use/,
    ],
    [
        { nvme2 => 'local:vm-100-disk-2,nvme-dock=tbdock2,nvme-dock-port=1' },
        [],
        qr/already in use/,
    ],
    [{ nvme2 => 'local:vm-100-disk-2,nvme-dock-port=1' }, [], qr/requires nvme-dock/],
    [{}, ['tbdock2'], qr/dock 'tbdock2' does not exist/],
) {
    my ($changes, $deletions, $expected) = @$case;
    eval { PVE::QemuServer::NVMe::validate_update($chain, $changes, $deletions) };
    like($@, $expected, "chained topology rejects $expected");
}

{
    my $parked = PVE::QemuServer::Thunderbolt::unbind_deleted_controllers(
        $chain, {}, ['thunderbolt0'],
    );
    is_deeply($parked, { tbdock2 => 'disconnected=1' }, 'deleting a host unbinds its root dock');
    is_deeply(
        PVE::QemuServer::NVMe::validate_update($chain, $parked, ['thunderbolt0']),
        {},
        'deleting the host preserves cascaded docks and disks',
    );
    my $unbound = { %$chain, %$parked };
    delete $unbound->{thunderbolt0};
    my ($h, $d, $o) = PVE::QemuServer::Thunderbolt::topology($unbound, \%chain_drives);
    is_deeply($o, [qw(tbdock2 tbdock0 tbdock1)], 'unbound docks are still ordered for config edits');
    my $cmd = join("\n", PVE::QemuServer::Thunderbolt::devices($h, $d, $o, undef, 1));
    unlike($cmd, qr/id=(?:tbdock[02]|tb-nvme[12]),/, 'unbound subtree has no device frontends');
    like($cmd, qr/id=tbdock1,/, 'another host still has its own dock');
    is_deeply(
        PVE::QemuServer::Thunderbolt::unbind_deleted_controllers(
            $chain, { tbdock2 => 'host=thunderbolt1,port=1' }, ['thunderbolt0'],
        ),
        {},
        'explicit dock changes take precedence over automatic unbind',
    );

    my $qemu = Test::MockModule->new('PVE::QemuServer');
    my $config = Test::MockModule->new('PVE::QemuConfig');
    my $cgroup = Test::MockModule->new('PVE::QemuServer::CGroup');
    $config->mock(write_config => sub { });
    $cgroup->mock(new => sub { return bless {}, 'PVE::QemuServer::CGroup'; });
    $qemu->mock(mon_cmd => sub { die "unbound dock must not call QMP\n"; });
    my $running = {
        %$unbound,
        hotplug => 'disk',
        pending => { tbdock3 => 'disconnected=1' },
    };
    my $errors = {};
    PVE::QemuServer::vmconfig_hotplug_pending(8006, $running, {}, undef, $errors);
    is_deeply($errors, {}, 'empty dock can be added without USB hotplug');
    is($running->{tbdock3}, 'disconnected=1', 'empty dock occupies a configured slot');
    PVE::QemuConfig->add_to_pending_delete($running, 'tbdock3', 0);
    PVE::QemuServer::vmconfig_hotplug_pending(8006, $running, {}, undef, $errors);
    is_deeply($errors, {}, 'empty dock can be removed without USB hotplug');
    ok(!exists($running->{tbdock3}), 'removing an empty dock releases the configured slot');
}

{
    my $usb4 = {
        %$conf,
        thunderbolt1 => 'intel-adl',
        tbdock1 => 'host=thunderbolt1,port=2',
        nvme1 => 'local:vm-100-disk-1,nvme-dock=tbdock1,nvme-dock-port=2,serial=first',
        nvme2 => 'local:vm-100-disk-2,nvme-dock=tbdock1,nvme-dock-port=3',
        tbdock2 => 'parent=tbdock1,port=1',
    };
    my $change = { thunderbolt1 => 'tb3-titan-ridge' };
    is_deeply(
        PVE::QemuServer::NVMe::validate_update($usb4, $change, []),
        {},
        'two-port USB4 host can be changed to a two-port Thunderbolt 3 host',
    );
    my %drives =
        map { $_ => PVE::QemuServer::Drive::parse_drive($_, $usb4->{$_}) } qw(nvme0 nvme1 nvme2);
    my ($h, $d, $o) = PVE::QemuServer::Thunderbolt::topology({ %$usb4, %$change }, \%drives);
    is($d->{tbdock1}->{drive_id}, 'nvme1', 'Thunderbolt 3 uses the lowest configured disk port');
    my $cmd = join("\n", PVE::QemuServer::Thunderbolt::devices($h, $d, $o, undef, 1));
    like($cmd, qr/id=tbdock1,.*downstream-ports=0,serial=first,drive=drive-nvme1/, 'disk is presented through the built-in NVMe slot');
    unlike($cmd, qr/id=(?:tbdock2|tb-nvme[12]),/, 'unsupported dock and extra disk are parked');
    $drives{nvme1}->{disconnected} = 1;
    ($h, $d, $o) = PVE::QemuServer::Thunderbolt::topology({ %$usb4, %$change }, \%drives);
    is($d->{tbdock1}->{drive_id}, 'nvme1', 'an unplugged disk still owns its compatible slot');
    ok($d->{tbdock1}->{drive_disconnected}, 'the unplugged state goes to the built-in slot');
    delete $drives{nvme1}->{disconnected};
    ($h, $d, $o) = PVE::QemuServer::Thunderbolt::topology($usb4, \%drives);
    $cmd = join("\n", PVE::QemuServer::Thunderbolt::devices($h, $d, $o, undef, 1));
    like($cmd, qr/id=tb-nvme1,.*parent=tbdock1,port=2,drive=drive-nvme1/, 'USB4 restores original port');
    like($cmd, qr/id=tb-nvme2,.*parent=tbdock1,port=3,drive=drive-nvme2/, 'USB4 restores the extra disk');
    like($cmd, qr/id=tbdock2,.*parent=tbdock1/, 'USB4 restores the cascaded dock');
}

for my $case (
    [{}, ['thunderbolt0'], qr/controller 'thunderbolt0' does not exist/],
    [{}, ['tbdock0'], qr/dock 'tbdock0' does not exist/],
    [{ machine => 'pc' }, [], qr/requires an x86_64 Q35/],
    [{ tbdock0 => 'host=thunderbolt1,port=2' }, [], qr/Alpine Ridge has only port 1/],
    [{ tbdock1 => 'host=thunderbolt0,port=2' }, [], qr/port 2 already has a dock/],
    [{ nvme1 => 'local:vm-100-disk-1,nvme-dock=tbdock0' }, [], qr/already has an NVMe disk/],
    [{ nvme1 => 'local:vm-100-disk-1,nvme-controller=0' }, [], qr/cannot own another disk/],
    [
        { nvme0 => 'local:vm-100-disk-0,nvme-dock=tbdock0,zoned=1' },
        [],
        qr/do not support zoned/,
    ],
    [{ boot => 'order=nvme0' }, [], qr/remove the Thunderbolt disk from the boot order/],
) {
    my ($changes, $deletions, $expected) = @$case;
    eval { PVE::QemuServer::NVMe::validate_update($conf, $changes, $deletions) };
    like($@, $expected, "reject $expected");
}

{
    my $usb4 = {
        %$conf,
        nvme0 => "$conf->{nvme0},model=Dock%2C%20Example,firmware-version=AB1,use-intel-id=0",
        nvme1 => "$conf->{nvme1},nvme-dock=tbdock0,nvme-dock-port=2,model=Enclosure,use-intel-id=1",
    };
    is_deeply(PVE::QemuServer::NVMe::topology($usb4), {}, 'accept Thunderbolt NVMe identity');
    my %drives = map {
        $_ => PVE::QemuServer::Drive::parse_drive($_, $usb4->{$_})
    } qw(nvme0 nvme1);
    my ($h, $d, $o) = PVE::QemuServer::Thunderbolt::topology($usb4, \%drives);
    my $cmd = join("\n", PVE::QemuServer::Thunderbolt::devices($h, $d, $o, undef, 1));
    like($cmd, qr/id=tbdock0,.*nvme-firmware-version=AB1,nvme-model=Dock,, Example,nvme-use-intel-id=off/,
        'built-in NVMe receives escaped model, firmware, and explicit PCI ID mode');
    like($cmd, qr/id=tb-nvme1,.*nvme-model=Enclosure,nvme-use-intel-id=on/,
        'downstream NVMe gets its own identity');
    my $without_builtin = { %$usb4, thunderbolt0 => 'tb3-titan-ridge' };
    delete($without_builtin->{nvme0});
    delete($drives{nvme0});
    ($h, $d, $o) = PVE::QemuServer::Thunderbolt::topology($without_builtin, \%drives);
    $cmd = join("\n", PVE::QemuServer::Thunderbolt::devices($h, $d, $o, undef, 1));
    like($cmd, qr/id=tbdock0,.*nvme-model=Enclosure,nvme-use-intel-id=on/,
        'Thunderbolt 3 slot mapping preserves disk identity');
}

my @blockers = PVE::QemuMigrate::Helpers::check_non_migratable_resources(
    { thunderbolt0 => 'usb4-generic' },
    1,
    1,
);
is_deeply(\@blockers, ['thunderbolt0'], 'a controller without a disk still blocks RAM state');

my $blockdev = Test::MockModule->new('PVE::QemuServer::Blockdev');
$blockdev->mock(
    mon_cmd => sub {
        return [
            {
                qdev => '/machine/peripheral/thunderbolt0-port2-dock1-nvme/legacy[0]',
                inserted => { 'node-name' => 'drive-nvme0' },
            },
            {
                qdev => '/machine/peripheral/thunderbolt1-port1-dock1-nvme/legacy[0]',
                device => 'drive-nvme1',
                inserted => { 'node-name' => '#block123' },
            },
            {
                qdev => 'ide2',
                device => 'drive-ide2',
            },
        ];
    },
);
my $block_info = PVE::QemuServer::Blockdev::get_block_info(100);
is(
    $block_info->{nvme0}->{inserted}->{'node-name'},
    'drive-nvme0',
    'block queries find a dock disk despite the QEMU frontend name',
);
is($block_info->{nvme1}->{device}, 'drive-nvme1', 'also find disks with a legacy block backend');
ok(exists($block_info->{ide2}) && !exists($block_info->{ide2}->{inserted}), 'ejected CD is empty');
my $local = 'host=thunderbolt0,port=1,vmid=101,remote-host=thunderbolt1,remote-port=2';
my $remote = 'host=thunderbolt1,port=2,vmid=100,remote-host=thunderbolt0,remote-port=1';
my $left = PVE::QemuServer::Thunderbolt::peer_spec(100, 'tbpeer0', $local);
my $right = PVE::QemuServer::Thunderbolt::peer_spec(101, 'tbpeer2', $remote);
is($left->{path}, $right->{path}, 'reciprocal cable endpoints share one socket');
ok($left->{server} && !$right->{server}, 'lower VM ID listens independent of startup order');
like($right->{device}, qr/bus=thunderbolt1\.0,port=2,/, 'use the selected remote port');
my $peer_conf = { %$conf, tbpeer0 => $local };
my (undef, undef, undef, $peers) = PVE::QemuServer::Thunderbolt::topology($peer_conf, {});
my @args = PVE::QemuServer::Thunderbolt::peer_devices(100, $peer_conf, $peers);
like($args[1], qr/server=on,wait=off/, 'cold boot never waits for the remote VM');
my $off = "$local,disconnected=1";
my @off_args = PVE::QemuServer::Thunderbolt::peer_devices(100, { tbpeer0 => $off }, $peers);
is(scalar(@off_args), 0, 'disconnected cables do not create socket backends');
eval { PVE::QemuServer::Thunderbolt::peer_spec(101, 'tbpeer0', $local) };
like($@, qr/same VM/, 'reject self connections');
eval { PVE::QemuServer::Thunderbolt::topology({ %$peer_conf, tbpeer1 => $off }, {}) };
like($@, qr/already occupied/, 'disconnected cables reserve their port');
eval { PVE::QemuServer::Thunderbolt::topology({ %$peer_conf, tbdock2 => 'host=thunderbolt0,port=1' }, {}) };
like($@, qr/already occupied/, 'dock and cable cannot share a port');
my $bridge = 'host=thunderbolt0,port=1,bridge=enp1s0-ovs';
my $net = PVE::QemuServer::Thunderbolt::peer_spec(100, 'tbpeer0', $bridge);
like($net->{netdev}, qr/type=tap,id=tbnet-tbpeer0,ifname=tap100i90,/, 'independent bridge TAP');
like($net->{device}, qr/netdev=tbnet-tbpeer0$/, 'USB4 endpoint receives network backend');
my @boot = PVE::QemuServer::Thunderbolt::peer_devices(100, { tbpeer0 => $bridge }, $peers);
is($boot[0], '-netdev', 'host bridge does not create a peer socket');
ok(!PVE::QemuServer::Thunderbolt::peer_spec(100, 'tbpeer0', "$bridge,disconnected=1"),
    'disconnected host endpoint has no TAP');
for my $bad ($local . ',bridge=vmbr0', "$bridge,vmid=101", 'host=thunderbolt0,port=1') {
    eval { PVE::QemuServer::Thunderbolt::parse_peer($bad) };
    like($@, qr/select a bridge/, 'reject ambiguous or incomplete endpoint');
}
{
    my $live = { machine => 'q35', thunderbolt1 => 'asm4242,port1=gen3x1,port2=gen2x2' };
    my ($h, $d, $o) = PVE::QemuServer::Thunderbolt::topology($live, {});
    my @args = PVE::QemuServer::Thunderbolt::devices($h, $d, $o, undef, 1, 900);
    like(join(' ', @args), qr/port1-mode=2,port2-mode=1/, 'independent cold presets');
    my @calls;
    my $qmp = sub {
        push @calls, [@_];
        return '{"events":[{"seq":8},{"seq":9},{"seq":10}]}';
    };
    my $result = PVE::QemuServer::Thunderbolt::runtime($live, { after => 8, limit => 1 }, $qmp, 0);
    is_deeply($result->{thunderbolt1}, { events => [{ seq => 9 }], oldest => 8, latest => 10 },
        'page retains sequence bounds');
    for my $mode (qw(gen3x2 gen2x2 gen3x1 gen2x1 down up restore)) {
        my $param = { host => 'thunderbolt1', port => 2, mode => $mode };
        PVE::QemuServer::Thunderbolt::runtime($live, $param, $qmp, 1);
        my $value = $mode =~ /^gen/ ? scalar(@calls) - 2 : $mode;
        is_deeply($calls[-1], ['qom-set', path => '/machine/peripheral/thunderbolt1',
            property => 'link-control', value => "2:$value"], "temporary $mode");
    }
    is($live->{thunderbolt1}, 'asm4242,port1=gen3x1,port2=gen2x2', 'presets unchanged');
    eval { PVE::QemuServer::Thunderbolt::runtime($live, { host => 'thunderbolt0' }, $qmp, 1) };
    like($@, qr/not configured/, 'refuse absent controller');
    my $apply = sub {
        my ($action, $delay) = @_;
        my $args = { host => 'thunderbolt1', action => $action, delay => $delay };
        PVE::QemuServer::Thunderbolt::fault($live, $args, $qmp, 1);
    };
    for my $case (
        [drop => undef, 'x-reply-faults', 'act=drop'],
        [delay => 500, 'x-reply-faults', 'act=delay delay=500'],
        [clear => undef, 'x-reply-faults', ''],
        [router => undef, 'x-host-reset', 'router'],
        [interface => undef, 'x-host-reset', 'interface'],
    ) {
        $apply->($case->[0], $case->[1]);
        is_deeply($calls[-1], ['qom-set', path => '/machine/peripheral/thunderbolt1',
            property => $case->[2], value => $case->[3]], "controller action $case->[0]");
    }
    my $before = scalar(@calls);
    for my $case ([delay => 0], [delay => 60001], ['delay'], [clear => 1], ['invalid']) {
        eval { $apply->(@$case) };
        ok($@, 'reject invalid fault options');
    }
    is(scalar(@calls), $before, 'invalid actions did not reach QMP');
    my $status = PVE::QemuServer::Thunderbolt::fault($live, { host => 'thunderbolt1' }, sub {
        return 'act=drop' if $_[-1] eq 'x-reply-faults';
        return 'rule0=7/1 dropped=3 delayed=4 pending=1 resets=router:2,interface:5 icm-mode=3';
    }, 0);
    is_deeply($status, { rule => 'act=drop', matched => 7, fired => 1, dropped => 3,
        delayed => 4, pending => 1, router => 2, interface => 5 }, 'controller fault counters');
}
{
    my $conf = {};
    my $capture = sub { PVE::QemuServer::Thunderbolt::display_frame($conf, shift) };
    eval { $capture->(undef) };
    like($@, qr/No Thunderbolt display/, 'no capture without a monitor');
    $conf->{thunderbolt1} = 'intel-adl,display-port=2';
    eval { $capture->(sub { return '{"display":false}' }) };
    like($@, qr/disconnected/, 'reject stale frames after disconnect');
    my $tmp = File::Temp->newdir();
    my $temp = Test::MockModule->new('File::Temp');
    my $new = File::Temp->can('new');
    $temp->mock(new => sub { my ($class, %opts) = @_; return $new->($class, %opts, DIR => "$tmp") });
    my $path;
    my $frame = $capture->(sub {
        my ($op, %args) = @_;
        if ($op eq 'qom-get') {
            is($args{path}, '/machine/peripheral/thunderbolt1', 'selected controller');
            return '{"display":true}';
        }
        $path = delete $args{filename};
        is_deeply([$op, \%args], ['screendump', {device => 'vga', head => 1, format => 'png'}],
            'capture only secondary head');
        open(my $fh, '>', $path) or die $!;
        print $fh 'png';
        close($fh);
    });
    is($frame->{png}, 'cG5n', 'frame read back as base64');
    ok(!-e $path, 'frame removed after read');
    $conf->{thunderbolt0} = 'amd,display-port=1';
    eval { $capture->(undef) };
    like($@, qr/Only one/, 'reject competing monitor assignments');
}
{
    my $profiles = PVE::QemuServer::Board::profiles();
    for my $name (sort keys %$profiles) {
        next unless $profiles->{$name}->{base} eq 'q35';
        my $conf = { machine => $name, thunderbolt0 => 'tb3-titan-ridge', thunderbolt1 => 'intel-adl' };
        my $board = PVE::QemuServer::Board::resolve($conf);
        my $map = $board->{root_address};
        my ($h, $d, $o) = PVE::QemuServer::Thunderbolt::topology($conf, {});
        my @args = PVE::QemuServer::Thunderbolt::devices($h, $d, $o, undef, 1, 100, {}, $map);
        my %seen;
        my @duplicates;
        for (@{$board->{devices}}, @args) {
            next unless /,bus=pcie\.0,addr=(?:0x)?([0-9a-f]+)(?:\.(\d))?(?:,|$)/;
            my $key = hex($1) . '.' . ($2 // 0);
            push @duplicates, $key if $seen{$key}++;
        }
        is_deeply(\@duplicates, [], "$name: fixed devices and both controllers have distinct BDFs");
        like(join("\n", @args), qr/id=thunderbolt0-root,bus=pcie\.0,addr=\Q$map->{thunderbolt0}\E,/,
            "$name: discrete root uses assigned address");
        like(join("\n", @args), qr/id=thunderbolt1,bus=pcie\.0,addr=\Q$map->{thunderbolt1}\E,/,
            "$name: integrated NHI uses assigned address");
    }
    my $mini = { machine => 'azw-me-mini-v1-0', thunderbolt0 => 'tb3-titan-ridge', thunderbolt1 => 'amd' };
    is_deeply(PVE::QemuServer::Board::resolve($mini)->{root_address},
        { thunderbolt0 => '0x1c.4', thunderbolt1 => '0x1c.5' }, 'ME mini has both preferred functions free');
    my $full = { %$mini, machine => 'azw-me-pro-s-4', hostpci15 => '00:02.0,pcie=1' };
    my $map = PVE::QemuServer::Board::resolve($full)->{root_address};
    is($map->{hostpci15}, '0x13', 'keep sparse passthrough address');
    isnt($map->{thunderbolt0}, '0x13', 'fallback avoids passthrough');
    $full->{"hostpci$_"} = '00:02.0,pcie=1' for 0 .. 15;
    eval { PVE::QemuServer::Board::resolve($full) };
    like($@, qr/no free PCIe root address/, 'exhaustion fails before starting QEMU');
}
{
    my $conf = { machine => 'q35', vga => 'virtio', thunderbolt0 => 'tb3-titan-ridge' };
    for my $mode (qw(1920x1080 1280x720 1024x768 1280x1024 1600x900 1080x1920)) {
        my ($h, $d, $o) = PVE::QemuServer::Thunderbolt::topology(
            { %$conf, thunderbolt0 => "tb3-titan-ridge,display-port=1,display-mode=$mode" }, {});
        my ($arg) = grep { /^usb4-host,/ } PVE::QemuServer::Thunderbolt::devices($h, $d, $o, undef, 1);
        is(($arg =~ /,display-mode=([0-9x]+)/)[0] // '1920x1080', $mode, "secondary mode $mode");
    }
    for my $bad ('display-mode=1280x720', 'display-port=1,display-mode=0x0') {
        eval { PVE::QemuServer::Thunderbolt::topology({ %$conf, thunderbolt0 => "intel-adl,$bad" }, {}) };
        ok($@, "reject $bad");
    }
}
done_testing();
