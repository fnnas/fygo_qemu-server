use strict;
use warnings;
use Test::More;
use JSON qw(encode_json);
use MIME::Base64 qw(encode_base64);
use PVE::QemuServer::Board;
use PVE::QemuServer::ScriptDisk;

sub pack_config { return encode_base64(encode_json($_[0]), ''); }
sub resolve { return PVE::QemuServer::Board::resolve($_[0]); }

my $vm = { machine => 'azw-me-pro-6', meta => 'creation-qemu=11.0.3,ctime=1797330867' };
is(resolve($vm)->{profile}->{name}, 'azw-me-pro-6', 'board name matches machine ID');
is(resolve($vm)->{profile}->{alias}, 'azw-me-pro-6', 'board alias matches machine ID');
my $identity = { uuid => 'keep' };
PVE::QemuServer::Board::initialize_serial($vm, $identity, 1797330868);
is($identity->{serial}, 'TESTAZWMEPRO6V10G01D20261215183428', 'create time, independent of meta');
PVE::QemuServer::Board::initialize_serial($vm, $identity, 1797330870);
is($identity->{serial}, 'TESTAZWMEPRO6V10G01D20261215183428', 'stored serial is stable');
is($identity->{uuid}, 'keep', 'preserve uuid');
my $encoded = { base64 => 1 };
PVE::QemuServer::Board::initialize_serial({ machine => $vm->{machine} }, $encoded, 1797330867);
is($encoded->{serial}, encode_base64('TESTAZWMEPRO6V10G01D20261215183427', ''), 'encoded without meta');
ok(!defined(PVE::QemuServer::Board::smbios_defaults($vm)->{serial}), 'no regeneration on boot');
is_deeply(PVE::QemuServer::Board::smbios_defaults({ machine => 'q35' }), {}, 'ordinary PC unchanged');
is(scalar keys %{resolve($vm)->{ports}}, 6, 'six ports with no media');
my $r = resolve({ %$vm, sata0 => 'disk', ide2 => 'none,media=cdrom' });
is($r->{drives}->{ide2}->{bus}, 'asm0.1', 'optical drive takes free port');
my $controller = { type => 'asmedia1062', id => 'fygoasm0', addr => '1e.0', ports => [6,7] };
for my $machine ('q35', 'pc', 'azw-me-pro-6') {
    my $conf = { machine => $machine, components => pack_config([$controller]), sata7 => 'disk' };
    is(resolve($conf)->{drives}->{sata7}->{bus}, 'fygoasm0.1', "additional controller on $machine");
    delete $conf->{components};
    ok(!eval { resolve($conf) }, 'cannot remove occupied controller');
}
my $opts = pack_config({ 'temp1-mc' => -5000, 'fan2-rpm' => 555 });
like(join(' ', @{resolve({ %$vm, superio => $opts })->{devices}}), qr/fan2-rpm=555/, 'VM override');
for my $bad ({ 'fan2-rpm' => -1 }, { 'temp1-mc' => 500000 }, { unknown => 1 }) {
    ok(!eval { resolve({ %$vm, superio => pack_config($bad) }) }, 'reject invalid sensor');
}
my $script = "#!/bin/sh\nexit 0\n";
my $image = PVE::QemuServer::ScriptDisk::image(encode_base64($script, ''));
is(length($image), 32768, 'fixed FAT size');
is(substr($image, 2048, length($script)), $script, 'script data');
ok(!eval { PVE::QemuServer::ScriptDisk::content(encode_base64('x' x 30721, '')) }, 'size limit');
my $gpio = 'PORT_RESET_PRESS_SECONDS';
is_deeply(PVE::QemuServer::Board::gpio_command($vm, $gpio, 0, 5),
    { id => $gpio, value => 0, duration => 5 }, 'GPIO pulse');
for my $args (['asm0', 1], [$gpio, 65536], [$gpio, 0, 0]) {
    ok(!eval { PVE::QemuServer::Board::gpio_command($vm, @$args) }, 'invalid GPIO request');
}
my $root = { type => 'root-port', id => 'fygo0', slot => 'fygo0', addr => '4.0' };
my $asm = { %$controller, bus => 'fygo0' };
delete $asm->{addr};
my $plug = sub { resolve({ machine => 'q35', components => pack_config([@_]) }) };
like(join(' ', @{$plug->($root, $asm)->{devices}}), qr/bus=fygo0,addr=0/, 'PCIe endpoint');
ok(!eval { $plug->($asm) }, 'no dangling endpoint');
ok(!eval { $plug->($root, $asm, { type => 'qemu-xhci', id => 'fygo2', bus => 'fygo0' }) },
    'root port already occupied');
my $extra_root = { %$root, id => 'fygoOther', slot => 'fygoOther' };
my $roots = $plug->($root, $extra_root, { %$root, id => 'fygoNext', slot => 'fygoNext', addr => '5.0' });
is($roots->{ids}->{fygoOther}->{addr}, '6.0', 'manual root avoids occupied and preferred addresses');
is($roots->{ids}->{fygoNext}->{addr}, '5.0', 'later free preferred address is retained');
my $with_pci = resolve({ machine => 'azw-me-mini-v1-0', components => pack_config([$root]),
    hostpci0 => '00:02.0,pcie=1', hostpci1 => '00:03.0,pcie=1' });
is($with_pci->{root_address}->{hostpci0}, '0x6', 'passthrough avoids the add-on root and hostpci1');
my @slots = PVE::QemuServer::Board::expansion_slots();
my $usb = $plug->(map { +{ type => 'qemu-xhci', id => "fygo$_", addr => $slots[0] } } 1 .. 2);
is($usb->{ids}->{fygo2}->{addr}, $slots[1], 'second add-on avoids first PCI bridge address');
my %live = ('fan2-rpm' => 222, 'temp1-mc' => 40000);
my $fail = 1;
my $qmp = sub {
    my ($cmd, %a) = @_;
    my $key = $a{property};
    return [{ name => 'temp1-mc', 'default-value' => 40000 }] if $cmd eq 'device-list-properties';
    return $live{$key} if $cmd eq 'qom-get';
    die "write failed\n" if $fail && $key eq 'temp1-mc';
    $live{$key} = $a{value};
};
eval { PVE::QemuServer::Board::live_sensors($vm, $opts, $qmp) };
like($@, qr/write failed/, 'failed change reported');
is($live{'fan2-rpm'}, 222, 'previous write rolled back');
$fail = 0;
PVE::QemuServer::Board::live_sensors($vm, $opts, $qmp);
is($live{'fan2-rpm'}, 555, 'live fan change');
PVE::QemuServer::Board::live_sensors({ %$vm, superio => $opts }, undef, $qmp);
is_deeply(\%live, { 'fan2-rpm' => 222, 'temp1-mc' => 40000 }, 'board and chip defaults');
my $usb = { %$vm, usbdisk0 => 'local:disk,usb-port=xhci:3,disconnected=1' };
is(resolve($usb)->{usb}->{xhci}->{3}, 'usbdisk0', 'disconnected USB retains port');
for my $port ('xhci:1', 'xhci:2', 'xhci:3', 'xhci:5', 'missing:1') {
    ok(!eval { resolve({ %$usb, usbdisk1 => "local:disk2,usb-port=$port" }) }, "reject USB $port");
}
is(resolve({ %$usb, tablet => 0, usbdisk1 => 'local:disk2,usb-port=xhci:2' })->{usb}->{xhci}->{2},
    'usbdisk1', 'disabled tablet frees its port');
ok(!eval { resolve({ usbdisk0 => 'a', usbdisk1 => 'b,usb-port=usbdisk-xhci:1' }) },
    'automatic USB port blocked');
{
    my $profile = PVE::QemuServer::Board::profile($vm);
    local $profile->{bindings} = {};
    local $profile->{tablet} = { bus => 'other-usb', port => 4 };
    local $profile->{devices} = [
        { type => 'qemu-xhci', id => 'other-usb', addr => '15.0' },
        { type => 'root-port', id => 'slot7', addr => '6.0', slot => 'nvme7' },
    ];
    my $other = resolve($vm);
    like(join(' ', @{$other->{devices}}), qr/id=other-usb,bus=pcie\.0,addr=15\.0/, 'profile controls PCI address');
    like($other->{tablet}, qr/bus=other-usb\.0,port=4/, 'profile controls tablet wiring');
    is($other->{slots}->{nvme7}->[0], 'slot7', 'profile controls NVMe slot map');
}
{
    my $profile = PVE::QemuServer::Board::profile($vm);
    local $profile->{bindings} = {};
    local $profile->{tablet};
    local $profile->{devices} = [];
    local $profile->{nativeSata} = 1;
    local $profile->{nativeUsb} = 1;
    my $native = resolve({ %$vm, sata3 => 'disk' });
    is($native->{drives}->{sata3}->{bus}, 'ide.3', 'native Q35 AHCI port');
    is_deeply($native->{platform}, ['sata=on', 'usb=on'], 'profile enables native controllers');
    $profile->{nativeSata} = 0;
    for my $count (0, 2, 8) {
        $profile->{devices} = [map {
            { type => 'asmedia1062', id => "asm$_", addr => sprintf('%x.0', 4 + $_),
              ports => [2 * $_, 2 * $_ + 1] }
        } 0 .. $count / 2 - 1];
        my $extra = { %$controller, ports => [$count, $count + 1] };
        my $conf = { %$vm, components => pack_config([$extra]), "sata$count" => 'disk' };
        is(resolve($conf)->{drives}->{"sata$count"}->{bus}, 'fygoasm0.0', "extend $count SATA ports");
    }
    local $profile->{base} = 'i440fx';
    $profile->{devices} = [];
    is_deeply(resolve($vm)->{platform}, ['usb=on'], 'i440fx without tablet or SATA');
}
my $regs = [{ type => 'gpio', id => 'fygoA', addr => 0xfd000000, size => 1 },
    { type => 'gpio', id => 'fygoB', addr => 0xfd000002, size => 2 },
    { type => 'gpio', id => 'fygoC', addr => 0xfd012000, size => 4 },
    { type => 'pm1', id => 'fygoPM', addr => 6208 }];
is_deeply(resolve({ components => pack_config($regs) })->{flags},
    ['fygo-pm1=6208', 'fygo-gpio-page=' . 0xfd000000, 'fygo-gpio-page1=' . 0xfd012000],
    'deduplicate GPIO pages and allow nondefault PM1');
$regs->[-1]->{addr}++;
ok(!eval { resolve({ components => pack_config($regs) }) }, 'unaligned PM1');
use PVE::QemuServer::Hardware;
for my $case (['teiron-fs4', [0,1,2,3], '1d.3'], ['orico-cf500', [0,1,2,4,3], '1c.2']) {
    my ($name, $slots, $bridge) = @$case;
    my $conf = { machine => $name };
    my $board = resolve($conf);
    is($board->{profile}->{smbios}->{sku}, '', "$name empty SKU");
    is($board->{slots}->{nvme0}->[0], "pcie.00.$bridge", "$name primary NVMe");
    is_deeply([map { $board->{ports}->{$_}->{port} } 0 .. $#$slots], $slots, "$name SATA wiring");
    ok($board->{script}, "$name default initialization disk");
    my $caps = PVE::QemuServer::Hardware::capabilities($board);
    is($caps->{'board-temperature'}->{unit}, "m\x{b0}C", 'temperature unit survives JSON');
    ok(!$caps->{'status-blue'}->{writable}, 'LED is read only');
    ok(!eval { PVE::QemuServer::Board::gpio_command($conf, $caps->{'status-blue'}->{device}, 1) },
        'raw GPIO cannot override LED');
    my @calls;
    my $qmp = sub {
        return [] if $_[0] eq 'qom-list';
        push @calls, [@_];
        return { oldest => 10, cursor => 11 };
    };
    my $invoke = sub { PVE::QemuServer::Hardware::request($conf, @_, $qmp) };
    $invoke->('action', { id => 'reset-button', action => 'pulse', duration => 3 });
    my %args = @{$calls[-1]}[1..$#{$calls[-1]}];
    is($args{duration}, 3, 'pulse in seconds');
    is($args{value}, 0, 'active low reset');
    is($invoke->('events', { after => 4 })->{lost}, 5, 'detect overwritten history');
    ok(!eval { $invoke->('set', { id => 'cpu-fan', value => 9 }) }, 'reject invalid tach count');
    ok(!eval { $invoke->('set', { id => 'board-temperature', value => -1 }) }, 'board temperature bounds');
    is(scalar @calls, 2, 'invalid values rejected before QMP');
    is(!!$caps->{'in0-mv'}, !!($name eq 'teiron-fs4'), 'curve bank reserves shared inputs');
}
my $ahci = { type => 'pcie-ahci', bus => 'fygo0', id => 'fygo1', ports => [6,7,8] };
my $extra = { machine => 'q35', components => pack_config([$root, $ahci]) };
is(resolve($extra)->{ports}->{8}->{bus}, 'fygo1.2', 'standalone PCIe AHCI');
$extra->{machine} = 'pc';
ok(!eval { resolve($extra) }, 'PCIe AHCI needs PCIe');
for my $n (2 .. 5) {
    my @bank = (0) x 256;
    my $reg = (0x16, 0x17, 0x1e, 0x1f)[$n - 2];
    $bank[0x6b + ($n - 2) * 8] = 77;
    for my $control (35, 163) {
        $bank[$reg] = $control;
        my $v = PVE::QemuServer::Hardware::sensor_state(
            { type => 'fan', channel => $n, property => "fan$n-rpm" },
            { banks => [\@bank], inputs => {} },
        );
        is($v->{mode}, $control == 35 ? 'manual' : 'auto', "fan$n control mode");
        is($v->{pwm}, 35, "fan$n PWM excludes mode bit");
        is($v->{control}, $control, "fan$n raw control");
        is($v->{curve}->[3], 77, "fan$n independent curve start");
    }
}
my $fs = PVE::QemuServer::Hardware::capabilities(resolve({ machine => 'teiron-fs4' }));
for my $case (
    ['rtc', 'alarm', 1, ['alarm']],
    ['pm1', 'pm1-en', 2, ['pm1']],
    ['it8613e', 'rpm', 2, ['cpu-fan']],
    ['it8613e', 'hwm', 0x220, ['cpu-fan']],
    ['it8613e', 'hwm', 0x20, ['in0-mv']],
    [$fs->{'status-blue'}->{device}, 'register', 0, ['network-blue', 'status-blue']],
) {
    my ($dev, $kind, $index, $ids) = @$case;
    is_deeply(PVE::QemuServer::Hardware::event_components($fs,
        { device => $dev, kind => $kind, index => $index }), $ids, "$dev $kind $index mapping");
}
{
    my $qmp = sub {
        my ($cmd, %args) = @_;
        return [] if $cmd eq 'qom-list';
        if ($cmd eq 'device-list-properties') {
            return [
                { name => 'temp2-mc', 'default-value' => 42000 },
                { name => 'fan2-rpm', 'default-value' => 123 },
            ];
        }
        is($cmd, 'query-hardware-events', 'query event page');
        is(encode_json([$args{after}, $args{limit}]), '[12,100]', 'REST cursor and limit are JSON numbers');
        return { oldest => 1, items => [] };
    };
    my $request = sub { PVE::QemuServer::Hardware::request($vm, $_[0], $_[1] // {}, $qmp) };
    $request->('events', { after => '12', limit => '100' });
    my $caps = $request->('index')->{capabilities};
    is_deeply($caps, $request->('capabilities'), 'index includes all live defaults');
    is($caps->{'board-temperature'}->{start}, 42000, 'chip default');
    is(encode_json([$caps->{'cpu-fan'}->{start}]), '[222]', 'numeric profile override wins');
}
for my $name (sort keys %{PVE::QemuServer::Board::profiles()}) {
    my $r = resolve({ machine => $name });
    ok($r->{script}, "$name has a script disk");
    ok($r->{coretemp}, "$name defaults to CPU temperature enabled");
    my $caps = PVE::QemuServer::Hardware::capabilities($r);
    ok(keys %$caps, "$name has runtime controls");
    my %assigned;
    for my $d (@{$r->{profile}->{devices}}) {
        next unless $d->{type} eq 'root-port';
        $assigned{hex((split(/\./, $d->{addr}))[0])} = 1;
    }
    ok(!$assigned{$r->{profile}->{displaySlot} // 1}, "$name reserves VGA");
    ok(!$assigned{$r->{profile}->{sharedMemorySlot} // 2}, "$name reserves shared memory");
}
{
    my $ec = { id => 'fygoEC', type => 'it5570', sio => 78, mailbox => 1 };
    for my $machine ('pc', 'q35') {
        my $r = resolve({ machine => $machine, components => pack_config([$ec]) });
        is($r->{devices}->[0], 'it5570,id=fygoEC,sio-addr=78,mailbox=on', "$machine standalone EC");
    }
    ok(!eval { $plug->({ %$ec, sio => 47 }) }, 'reject invalid Super I/O address');
    ok(!eval { $plug->({ %$ec, options => { 'vin0-mv' => 3001 } }) }, 'reject ADC overflow');
    ok(!eval { resolve({ %$vm, components => pack_config([$ec]) }) }, 'reject duplicate Super I/O');
    my $r = resolve({ machine => 'lenovo-minix' });
    my $caps = PVE::QemuServer::Hardware::capabilities($r);
    my @writes;
    my $qmp = sub {
        my ($cmd, %arg) = @_;
        if ($cmd eq 'qom-set') {
            push @writes, [$arg{property}, $arg{value}];
            return;
        }
        my $ram = "\0" x 65536;
        substr($ram, 0x1820, 2) = pack('v', 1797);
        substr($ram, 0x1803, 1) = chr(63);
        return $arg{property} eq 'registers' ? encode_base64($ram, '') : 1200;
    };
    my $v = PVE::QemuServer::Hardware::snapshot($r, $caps, $qmp, 'cpu-fan');
    is($v->{'cpu-fan'}->{value}, 1200, 'IT5570 tachometer clock');
    is($v->{'cpu-fan'}->{pwm}, 63, 'firmware duty readback');
    for my $op ({ action => 'set', value => 1800 }, { action => 'restore' }) {
        PVE::QemuServer::Hardware::apply_input($r, $caps->{'cpu-fan'}, $op, $qmp);
    }
    is_deeply(\@writes, [['fan2-rpm', 1800], ['fan2-rpm', 1200]], 'IT5570 set and restore');
}
{
    my $r = PVE::QemuServer::Board::resolve({ machine => 'lenovo-homestation-x40' });
    my $caps = PVE::QemuServer::Hardware::capabilities($r);
    my @leds = grep { $caps->{$_}->{type} eq 'led' } keys $caps->%*;
    is(scalar(@leds), 16, 'X40 exposes sixteen LEDs');
    for my $id (@leds) {
        for my $level (0, 1) {
            my $s = PVE::QemuServer::Hardware::snapshot($r, $caps, sub { $level }, $id);
            is($s->{$id}->{value}, $level, "X40 $id active high at $level");
        }
    }
}
{
    require PVE::QemuServer::Machine;
    my $profiles = PVE::QemuServer::Board::profiles();
    my %models = map { $_ => 1 }
        map { PVE::QemuServer::Board::required_devices($_) } values %$profiles;
    my %calls;
    no warnings 'redefine';
    local *PVE::Tools::run_command = sub {
        my ($cmd, %opts) = @_;
        return if $cmd->[1] eq '-machine';
        my $arg = $cmd->[2];
        $calls{$arg}++;
        if ($arg eq 'help') {
            $opts{outfunc}->(qq{name "$_"}) for keys %models;
        } elsif ($arg eq 'pcie-root-port,help') {
            $opts{outfunc}->("board-$_=<uint16>") for qw(device vendor);
            $opts{outfunc}->('board-revision=<uint8>');
        } elsif ($arg eq 'gpio,help') {
            $opts{outfunc}->('addr=<uint32>');
        }
    };
    my $entries = PVE::QemuServer::Machine::installed_custom_machines('x86_64');
    my %available = map { $_->{id} => 1 } @$entries;
    for my $name (sort keys %$profiles) {
        my $missing = grep {
            $_->{gpioData} || ($_->{type} eq 'gpio' && $_->{addr} > 0xffffffff)
                || ($_->{identity} && $_->{type} ne 'root-port')
        } @{$profiles->{$name}->{devices}};
        is($available{$name} // 0, $missing ? 0 : 1, "$name checks its own device properties");
    }
    is($calls{$_}, 1, "one shared probe for $_") for sort keys %calls;
}
{
    my $ec = { machine => 'lenovo-minix' };
    my $before = resolve($ec);
    my $vm = { %$ec, superio => pack_config({ 'fan2-rpm' => 2150, 'vin1-mv' => 975 }) };
    my $r = resolve($vm);
    like(join(' ', @{$r->{devices}}), qr/it5570,[^ ]*fan2-rpm=2150,vin1-mv=975/, 'EC boot inputs');
    is($r->{ids}->{$r->{it5570}}->{options}->{'vin1-mv'}, 975, 'EC restore uses VM settings');
    is_deeply(resolve($ec), $before, 'EC settings isolated per VM');
    eval { resolve({ %$ec, superio => pack_config({ 'fan2-rpm' => 32 }) }) };
    like($@, qr/below tachometer range/, 'reject unsupported EC tachometer input');
}
{
    my $caps = { alarm => { type => 'rtc', device => 'rtc', cmosOffset => 80 } };
    for my $index (79, 80, 84, 85) {
        my $ids = PVE::QemuServer::Hardware::event_components(
            $caps, { device => 'rtc', kind => 'cmos', index => $index },
        );
        is_deeply($ids, $index >= 80 && $index <= 84 ? ['alarm'] : [], "RTC CMOS range $index");
    }
    my $chip = PVE::QemuServer::BoardChip::preset('it5570');
    is(scalar(keys %{$chip->{inputs}}), 11, 'EC preset exposes three fans and eight voltages');
    my $profile = PVE::QemuServer::Board::profile({ machine => 'lenovo-minix' });
    local $profile->{bindings}->{'cpu-fan'}->{property} = 'fan4-rpm';
    eval { resolve({machine => 'lenovo-minix'}) };
    like($@, qr/invalid EC channel/, 'reject a sensor absent on this chip');
}
{
    ok(!resolve({machine => 'q35'})->{coretemp}, 'ordinary PCs default off');
    ok(!resolve({%$vm, coretemp => 0})->{coretemp}, 'custom board explicit off');
    ok(!eval { resolve({arch => 'aarch64', coretemp => 1}) }, 'reject non-x86');
    my $conf = { machine => 'q35', coretemp => 1 };
    my $temp = 40;
    my $id = 'cpu-temperature';
    my $qmp = sub {
        my ($cmd, %args) = @_;
        is($args{path}, '/machine', 'machine scope');
        return [{ name => $id }] if $cmd eq 'qom-list';
        is($args{property}, $id, 'CPU sensor property');
        return $temp if $cmd eq 'qom-get';
        die if $cmd ne 'qom-set';
        $temp = $args{value};
    };
    my $call = sub { PVE::QemuServer::Hardware::request($conf, $_[0], $_[1], $qmp) };
    my $caps = $call->('capabilities', {});
    is($caps->{$id}->{start}, 40, 'CPU temperature startup value');
    $call->('set', { id => $id, value => '73' });
    is_deeply($call->('get', { id => $id }), { input => 73, value => 73 }, 'CPU readback');
    is_deeply(PVE::QemuServer::Hardware::event_components($caps,
        {device => 'cpu', kind => 'temperature', index => 0}), [$id], 'CPU event');
    for my $v (-1, 101, '3.5') {
        ok(!eval { $call->('set', { id => $id, value => $v }); 1 }, "reject $v");
    }
    is($temp, 73, 'invalid updates do not change the input');
    $call->('action', { id => 'all', action => 'restore' });
    is($temp, 40, 'restore CPU temperature');
    my $old = PVE::QemuServer::Hardware::request($conf, 'capabilities', {}, sub { [] });
    ok(!$old->{$id}, 'hide sensor on an older running machine');
}
{
    my $status = { value => 0, completed => 2, 'last-hz' => 880, 'last-ms' => 200 };
    my $call = sub {
        my ($new) = @_;
        return PVE::QemuServer::Hardware::request(
            { machine => 'azw-me-pro-6' }, 'get', { id => 'beeper' }, sub {
                my ($cmd, %args) = @_;
                return $new ? [{ name => 'speaker-status' }] : [] if $cmd eq 'qom-list';
                return $status if $args{property} eq 'speaker-status';
                return 440 if $args{property} eq 'speaker-hz';
                die "unexpected speaker request";
            },
        );
    };
    is_deeply($call->(1), $status, 'retain short beep after silence');
    is_deeply($call->(0), { value => 440 }, 'running speaker without history');
}
done_testing();
