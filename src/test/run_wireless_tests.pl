use strict;
use warnings;
use utf8;
use Test::More;
use Test::MockModule;
use PVE::QemuServer;
use JSON qw(encode_json decode_json);
use MIME::Base64 qw(encode_base64);
use Encode qw(encode_utf8);
use PVE::QemuServer::Wireless;

my $base = 'family=rtw88,bridge=vmbr0,chip=';
{
    my $conf = { machine => 'azw-me-mini-v1-0', hostpci9 => '00:02.0,pcie=1' };
    my $board = PVE::QemuServer::Board::resolve($conf);
    isnt($board->{root_address}->{hostpci9}, '0xd', 'passthrough avoids the second xHCI');
    like(join(' ', $board->{devices}->@*), qr/qemu-xhci,id=xhci-tb,bus=pcie\.0,addr=d\.0/, 'second xHCI');
    my @empty = PVE::QemuServer::Wireless::devices(100, $conf, 1, $board);
    is(scalar(@empty), 0, 'no implicit radio');
    for my $chip (qw(8822ce 8822cu 8822cs)) {
        my @cmd = PVE::QemuServer::Wireless::devices(
            100, { %$conf, wlan0 => "$base$chip,bluetooth=1" }, 1, $board,
        );
        my $dev = decode_json(pop @cmd);
        if ($chip eq '8822ce') {
            is_deeply([@$dev{qw(bus addr)}], ['pcie.0', '14.3'], 'ME mini integrated Wi-Fi');
            like(join(' ', @cmd), qr/bus=xhci\.0,port=10/, 'internal Bluetooth port');
            unlike(join(' ', @cmd), qr/wlan-xhci/, 'no redundant USB controller');
        } else {
            is($dev->{bus}, $chip eq '8822cu' ? 'wlan-xhci.0' : 'pci.2/sdhci-wlan0/sd-bus',
                "$chip stays on the selected transport");
        }
    }
}
my %types = (
    pcie => [qw(8822ce 8822be 8812ae 8821ae 8814ae 8821ce 8723de)],
    usb => [qw(8811au 8811cu 8812au 8812bu 8812cu 8814au 8821au 8821cu 8822bu 8822cu 8723du)],
    sdio => [qw(8822cs 8822bs 8821cs 8723ds 8723bs 8723cs)],
);
for my $type (sort keys %types) {
    for my $chip (@{$types{$type}}) {
        my @args = PVE::QemuServer::Wireless::devices(100, { wlan3 => "$base$chip" }, 1);
        my $dev = decode_json(pop @args);
        is($dev->{driver}, "rtw88-$type", "$chip transport");
        is($dev->{chip}, $chip, "$chip identity");
        my $peer = $chip =~ /^881/ ? undef : $type eq 'sdio'
            ? '/chardevs/bt-wlan3' : '/machine/peripheral/bt-wlan3';
        is($dev->{'bt-peer'}, $peer, "$chip coexistence peer");
        ok(!exists($dev->{'wake-rx'}), "$chip suspend receive defaults off");
        ok(!exists($dev->{'radio-profile'}), "$chip radio defaults");
        my $aps = decode_json($dev->{air});
        is(scalar(@$aps), $chip =~ /^8723/ ? 6 : 12, "$chip bands");
        like(join(' ', @args), qr/ifname=tap100i83,/, "$chip unique TAP");
        my $companion = $type eq 'sdio' ? qr/^rtw88-h5,/ : qr/^rtw88-bt,/;
        is(scalar(grep { /$companion/ } @args), $chip =~ /^881/ ? 0 : 1, "$chip companion");
        if ($type eq 'sdio') {
            like(join(' ', @args), qr/pci-serial,id=uart-wlan3,chardev=bt-wlan3,.*addr=0x1c\.1/, "$chip PCI UART");
            ok(!grep(/^qemu-xhci,/, @args), "$chip needs no USB controller");
        }
    }
}

my @args = PVE::QemuServer::Wireless::devices(101, {
    wlan0 => $base . '8822ce,bluetooth=0', wlan1 => $base . '8812bu', wlan3 => $base . '8822cu',
}, 1);
is(scalar(grep { /^qemu-xhci,/ } @args), 1, 'share one wireless xHCI');
is(scalar(grep { /^rtw88-bt,/ } @args), 1, 'Bluetooth switch');

my $ap = {
    ssid => '测试', security => 'open', channel => 6, rssi => -1,
    bssid => '02:88:11:22:33:44', hidden => JSON::true,
};
sub config {
    return $base . '8822ce,rate=1.5,tag=10,air=' . encode_base64(encode_json([@_]), '');
}
my $net = PVE::QemuServer::Wireless::parse(config($ap));
is_deeply(PVE::QemuServer::Wireless::air($net), [$ap], 'preserve UTF-8 SSID and hidden state');
for my $bad ([$ap, $ap], [{%$ap, channel => 35}], [{%$ap, rssi => -101}],
    [{%$ap, rssi => 0}], [{%$ap, ssid => '测' x 11}], [{%$ap, bssid => 'ff:00:00:00:00:01'}]) {
    ok(!eval { PVE::QemuServer::Wireless::air(PVE::QemuServer::Wireless::parse(config(@$bad))); 1 },
        'invalid hotspot rejected');
}
my $conf = { wlan0 => config($ap) };
my $saved = $conf->{wlan0};
my $json = Encode::decode_utf8(encode_json([$ap]));
my $qmp = sub {
    my ($cmd, %p) = @_;
    is($p{path}, '/machine/peripheral/wlan0', 'correct target');
    return $json if $cmd eq 'qom-get';
    $json = $p{value};
};
PVE::QemuServer::Wireless::runtime($conf, { adapter => 'wlan0', bssid => $ap->{bssid}, rssi => -100 }, $qmp);
is(decode_json(encode_utf8($json))->[0]->{rssi}, -100, 'live update');
is($conf->{wlan0}, $saved, 'temporary input does not touch rate or persisted signal');
PVE::QemuServer::Wireless::runtime($conf, { adapter => 'wlan0', restore => 1 }, $qmp);
is_deeply(decode_json(encode_utf8($json)), [$ap], 'restore startup signal');
my $change = sub {
    my ($action, $target, $item) = @_;
    my $params = { adapter => 'wlan0', action => $action };
    $params->{bssid} = $target if defined($target);
    $params->{hotspot} = encode_base64(encode_json($item), '') if $item;
    PVE::QemuServer::Wireless::runtime($conf, $params, $qmp);
};
my $other = { %$ap, bssid => '02:88:11:22:33:aa', security => 'wep', password => 'abcde' };
$change->('add', undef, $other);
my $before = $json;
eval { $change->('add', undef, $other) };
my $err = $@;
is(ref($err) && $err->{code}, 400, 'duplicate rejected as invalid input');
is($json, $before, 'rejected edit leaves live list intact');
$change->('remove', $ap->{bssid});
$change->('edit', uc($other->{bssid}), { %$other, password => 'vwxyz' });
my $current = decode_json(encode_utf8($json));
$current->[0]->{connected} = JSON::true;
$json = Encode::decode_utf8(encode_json($current));
my $view = PVE::QemuServer::Wireless::runtime($conf, {}, $qmp, 0);
ok($view->{wlan0}->[0]->{connected} && !exists($view->{wlan0}->[0]->{password}), 'audit status');
is(PVE::QemuServer::Wireless::runtime($conf, {}, $qmp, 1)->{wlan0}->[0]->{password}, 'vwxyz', 'live password');
PVE::QemuServer::Wireless::runtime($conf, { adapter => 'wlan0', bssid => $other->{bssid}, rssi => -20 }, $qmp);
is_deeply(decode_json(encode_utf8($json)), [{ %$other, password => 'vwxyz', rssi => -20 }], 'preserve password and strip status');
$change->('remove', $other->{bssid});
is($json, '[]', 'last removed');
ok(!eval { $change->('edit', $other->{bssid}, $other); 1 }, 'stale edit rejected');
$change->('add', undef, $ap);
is($conf->{wlan0}, $saved, 'runtime edits leave startup config unchanged');
my $combo = { wlan0 => "$saved,group=test_group" };
my @pair = PVE::QemuServer::Wireless::devices(666, $combo, 1);
ok(grep(/^rtw88-bt,.*group=test_group$/, @pair), 'Bluetooth uses the wireless group');
is(decode_json($pair[-1])->{group}, 'test_group', 'Wi-Fi peer group');
my $mock = sub {
    my ($cmd, %p) = @_;
    is($p{path}, '/machine/peripheral/bt-wlan0', 'paired controller target');
    return '[]' if $p{property} eq 'peripherals';
    return '[{"seq":3},{"seq":2},{"seq":1}]' if $p{property} eq 'radio-events';
    return '{"battery":13,"temperature":-100}' if $cmd eq 'qom-get';
    $json = $p{value};
};
my $bt = PVE::QemuServer::Wireless::bluetooth($combo, { after => 1, limit => 1 }, $mock);
is_deeply($bt->{wlan0}->{events}, [{ seq => 2 }], 'page from oldest unread event');
is($bt->{wlan0}->{sensor}->{temperature}, -100, 'negative temperature');
PVE::QemuServer::Wireless::bluetooth($combo, { adapter => 'wlan0', restore => 1 }, $mock);
is_deeply(decode_json($json), { battery => 85, temperature => 2350 }, 'sensor restore');
for my $field (qw(battery temperature)) {
    PVE::QemuServer::Wireless::bluetooth($combo, { adapter => 'wlan0', $field => 0 }, $mock);
    is_deeply(decode_json($json), { battery => 13, temperature => -100, $field => 0 },
        "updating $field preserves the other sensor");
}
for my $params ({}, { restore => 1, battery => 0 }, { action => 'mouse', temperature => 0 },
    { action => 'keyboard', restore => 1 }) {
    ok(!eval { PVE::QemuServer::Wireless::bluetooth($combo, { adapter => 'wlan0', %$params }, $mock); 1 },
        'reject missing or conflicting Bluetooth operations');
}
my $secure = { wlan0 => config({ %$ap, security => 'wpa2', password => 'rtw-test-password' }) };
my @private = PVE::QemuServer::Wireless::devices(666, $secure, 1);
ok(!grep(/rtw-test-password/, @private), 'no custom password in command arguments');
ok(decode_json($private[-1])->{'air-file'}, 'private file for custom password');
my $radio = { wlan0 => "${base}8822ce,wake-rx=1,interference=20,rx-loss=100,coex-rate=15" };
my @boot = PVE::QemuServer::Wireless::devices(100, $radio, 1);
ok(decode_json($boot[-1])->{'wake-rx'}, 'explicit WoWLAN receive');
my $profile = decode_json(decode_json($boot[-1])->{'radio-profile'});
is_deeply($profile, { interference => 20, 'rx-loss' => 100, 'tx-loss' => 0, 'coex-rate' => 15 },
    'boot preset with zero defaults');
my $value;
my $monitor = sub {
    my ($op, %args) = @_;
    is($args{path}, '/machine/peripheral/wlan0', 'target only selected adapter');
    is($args{property}, 'radio-profile', 'radio QOM property');
    return $value = $args{value} if $op eq 'qom-set';
    return $value;
};
my $call = sub { PVE::QemuServer::Wireless::radio($radio, { adapter => 'wlan0', %{$_[0]} }, $monitor, $_[1]) };
$call->($profile, 1);
is_deeply($call->({}, 0), $profile, 'runtime profile round trip');
$call->({ restore => 1 }, 1);
is($value, 'restore', 'restore startup values');
for my $bad ({}, { 'rx-loss' => 20 }, { %$profile, restore => 1 }, { adapter => 'wlan1', restore => 1 }) {
    ok(!eval { $call->($bad, 1); 1 }, 'reject incomplete or conflicting updates');
}
my @wake;
PVE::QemuServer::Wireless::radio($radio, { adapter => 'wlan0', event => 'magic' },
    sub { @wake = @_ }, 1);
is_deeply(\@wake, ['qom-set', path => '/machine/peripheral/wlan0', property => 'wake-event',
    value => 'magic'], 'wake targets only the requested device');
{
    my $qemu = Test::MockModule->new('PVE::QemuServer');
    my $config = Test::MockModule->new('PVE::QemuConfig');
    my $cgroup = Test::MockModule->new('PVE::QemuServer::CGroup');
    $config->mock(write_config => sub { });
    $cgroup->mock(new => sub { return bless {}, 'PVE::QemuServer::CGroup'; });
    my @writes;
    $qemu->mock(mon_cmd => sub { push @writes, [@_]; });
    my $nic = "${base}8822ce";
    for my $key (qw(interference rx-loss tx-loss coex-rate wake-rx)) {
        for my $pair ([$nic, "$nic,$key=1,air=W10="], ["$nic,$key=1", $nic]) {
            my ($old, $next) = @$pair;
            my $conf = { wlan0 => $old, pending => { wlan0 => $next } };
            my $errors = {};
            PVE::QemuServer::vmconfig_hotplug_pending(8006, $conf, {}, undef, $errors);
            is_deeply($errors, {}, "$key can be staged");
            is($conf->{wlan0}, $old, "$key preserves running config");
            is($conf->{pending}->{wlan0}, $next, "$key waits for cold boot");
        }
    }
    is_deeply(\@writes, [], 'staged updates do not partially replace hotspots');
    my $next = "$nic,interference=0,wake-rx=0,air=W10=";
    my $conf = { wlan0 => $nic, pending => { wlan0 => $next } };
    my $errors = {};
    PVE::QemuServer::vmconfig_hotplug_pending(8006, $conf, {}, undef, $errors);
    is_deeply($errors, {}, 'equivalent defaults allow online hotspot updates');
    is($conf->{wlan0}, $next, 'live update is recorded');
    is_deeply(\@writes, [[8006, 'qom-set', path => '/machine/peripheral/wlan0',
        property => 'air', value => '[]']], 'only the live hotspot list is changed');
}
done_testing();
