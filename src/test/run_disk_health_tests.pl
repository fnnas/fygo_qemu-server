use strict;
use warnings;
use Test::More;
use JSON ();
use MIME::Base64 qw(encode_base64url);
use PVE::QemuServer::DiskHealth;
use PVE::API2::Qemu;

sub spec {
    my ($bus, $profile, %other) = @_;
    return PVE::QemuServer::DiskHealth::spec({
        interface => $bus, health => encode_base64url(JSON::encode_json($profile)), %other,
    });
}

is(spec('nvme', { temp => 0, hours => '18446744073709551615', used => 0 }),
    'active:1;hours:18446744073709551615;kelvin:273;used:0', 'full width and zero');
is(spec('emmc', { lifeA => 3, lifeB => 11, eol => 2 }),
    'active:1;eol:2;lifeA:3;lifeB:11', 'EXT_CSD');
is(spec('scsi', { used => 14 }, ssd => 1), 'active:1;rpm:1;used:14', 'SSD');
is(spec('usbdisk', { mode => 'sat', rpm => 5400, attrs => [[5,3,90,80,4,6]] }),
    'active:1;sat:1;rpm:5400;table:1;a:5:3:90:80:4:6', 'USB HDD');
is(spec('sata', { rpm => 7200 }), 'active:1;rpm:7200', 'no vendor lifetime by default');
for my $case (
    ['ide', { attrs => [[1,0,0,0,0,0]] x 2 }],
    ['scsi', { rpm => 1 }], ['sata', { rpm => 100 }],
    ['usbdisk', {}], ['nvme', { hours => '18446744073709551616' }],
    ['nvme', { temp => '0;used:1' }], ['emmc', { lifeB => 12 }],
    ['sdcard', {}], ['virtio', {}], ['scsi', {}, scsiblock => 1],
    ['ide', {}, media => 'cdrom'], ['ide', { attrs => [[1,0,0,0,0,281474976710656]] }],
) {
    eval { spec(@$case); };
    ok($@, "reject invalid $case->[0] override");
}
{
    my $conf = { nvme0 => 'local:900/vm-900-disk-0.raw,nvme-paths=4' };
    my $health = encode_base64url(JSON::encode_json({ used => 80 }));
    my %state = map { $_ => "active:1;used:$_" } 0 .. 3;
    my @restored;
    no warnings 'redefine';
    local *PVE::QemuServer::mon_cmd = sub {
        my ($vmid, $op, %args) = @_;
        my ($path) = $args{path} =~ /-path(\d+)$/;
        $path //= 0;
        return $state{$path} if $op eq 'qom-get';
        die "update path 3 failed\n" if $path == 3;
        if ($args{value} ne 'active:1;used:80') {
            push @restored, $path;
            die "restore path 2 failed\n" if $path == 2;
        }
        $state{$path} = $args{value};
    };
    eval {
        PVE::QemuServer::vmconfig_update_disk(
            {}, $conf, {}, 900, 'nvme0', "$conf->{nvme0},health=$health", 'x86_64', 'pc-q35-11.0',
        );
    };
    like($@, qr/update path 3 failed.*nvme-ctrl-nvme0-path2: restore path 2 failed/s,
        'report the original update and the failed rollback');
    is_deeply(\@restored, [2, 1, 0], 'continue rollback after one path fails');
    is($state{0}, 'active:1;used:0', 'restore the first controller');
    is($state{1}, 'active:1;used:1', 'restore the other working path to its own value');
}
{
    no warnings 'redefine';
    my @calls;
    local *PVE::QemuServer::Blockdev::set_io_throttle = sub { push @calls, 'rate' };
    local *PVE::QemuServer::mon_cmd = sub { push @calls, $_[1] };
    for my $bus (qw(ide sata scsi usbdisk nvme emmc)) {
        my $id = "${bus}0";
        my $disk = 'local:900/vm-900-disk-0.raw';
        my $profile = $bus eq 'emmc' ? { lifeA => 5 } : { failed => 1 };
        $profile = { used => 37 } if $bus eq 'nvme';
        $profile->{mode} = 'scsi' if $bus eq 'usbdisk';
        my $custom = "$disk,health=" . encode_base64url(JSON::encode_json($profile));
        for my $pair ([$disk, $custom], [$custom, $disk]) {
            my ($old, $new) = @$pair;
            @calls = ();
            eval {
                PVE::QemuServer::vmconfig_update_disk(
                    {}, { $id => $old }, {}, 900, $id, "$new,mbps=12", 'x86_64', 'pc-q35-11.0',
                );
            };
            is($@, "skip\n", "$bus defers mixed health and bandwidth changes");
            is_deeply(\@calls, [], "$bus has no partial runtime changes");
        }
    }
}
done_testing();
