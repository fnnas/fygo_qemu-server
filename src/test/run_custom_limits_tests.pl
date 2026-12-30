#!/usr/bin/perl
use strict;
use warnings;
use Test::More;
use PVE::API2::Qemu;
use PVE::QemuServer::GroupPolicy;

my $env = bless {}, 'LimitTest';
sub LimitTest::check { return $_[2] =~ m!/allowed$!; }
my $gib = 2**30;
my $lim = {
    'max-vcpus' => 4,
    'max-memory' => 1024,
    'max-disk-bytes' => 4 * $gib,
    'pci-mappings' => 'allowed,private',
    'usb-mappings' => 'allowed,private',
};
my $v = 'local:100/vm-100-disk-0.raw';
my $u = 'local:100/vm-100-disk-1.raw';

sub problems {
    my ($conf) = @_;
    my $result = PVE::QemuServer::GroupPolicy::inspect($env, 'guest@pve', $lim, $conf, {}, {});
    return [sort keys %{ $result->{violations} }];
}
{
    no warnings 'redefine';
    local *PVE::QemuServer::GroupPolicy::volume_size = sub { return 3 * $gib; };
    local *PVE::QemuServer::GroupPolicy::limits = sub { return $lim; };
    is_deeply(
        problems({ memory => 1024, sockets => 2, cores => 2, scsi0 => 'local:4' }),
        [],
        'inclusive thresholds',
    );
    is_deeply(
        problems({ memory => 2048, balloon => 512, sockets => 2, cores => 4, vcpus => 2 }),
        ['max-memory', 'max-vcpus'],
        'maximum threads and memory',
    );
    is_deeply(problems({ unused0 => $v, scsi0 => $v }), [], 'unique volumes');
    is_deeply(problems({ unused0 => $v, nvme0 => $u }), ['max-disk-bytes'], 'unused disks count');
    is_deeply(
        problems({ unused0 => $v, ide2 => 'none,media=cdrom', efidisk0 => $u, tpmstate0 => $u }),
        [],
        'exclude auxiliary media',
    );

    for my $dev (qw(sata0 virtio0 scsi0 ide0 nvme0 sdcard0 emmc0 usbdisk0)) {
        is_deeply(problems({ $dev => 'local:4.5' }), ['max-disk-bytes'], "virtual size for $dev");
    }
    is_deeply(
        problems({ usb0 => 'spice', usb1 => 'mapping=allowed', hostpci0 => 'mapping=allowed' }),
        [],
        'allowed mappings and SPICE',
    );
    is_deeply(
        problems({ usb0 => 'host=1234:abcd', hostpci1 => '0000:00:02.0' }),
        ['hostpci1', 'usb0'],
        'physical devices',
    );
    is_deeply(
        problems({ usb0 => 'mapping=private', hostpci0 => 'mapping=other' }),
        ['hostpci0', 'usb0'],
        'mapping ACL and list',
    );
    is_deeply(problems({ smp => 8, cores => 2 }), ['max-vcpus'], 'legacy SMP is normalized');
    is_deeply(problems({ smp => 8, sockets => 2, cores => 2 }), [], 'explicit topology wins');
    is_deeply(problems({ vcpus => 8 }), ['max-vcpus'], 'online CPU request above limit');
    my @args = ($env, 'guest@pve', 100);
    my $update = sub {
        my ($before, $patch, $del) = @_;
        PVE::QemuServer::GroupPolicy::update(@args, $before, {}, $patch, $del // [], 0);
        1;
    };
    ok(eval { $update->({ memory => 4096 }, { memory => 2048 }) }, 'partial remediation');
    ok(
        !eval { $update->({ memory => 4096 }, { memory => 2048, cores => 2 }) },
        'no unrelated changes while remediating',
    );
    ok(
        !eval { $update->({ memory => 4096 }, { name => 'guest' }) },
        'no unrelated changes while over limit',
    );
    ok(
        !eval { $update->({ scsi0 => $v }, { sata0 => 'local:2' }, ['scsi0']) },
        'detaching does not free quota',
    );
    ok(eval { $update->({ scsi0 => $v, unused0 => $u }, {}, ['unused0']) }, 'delete unused volume');
    ok(!eval { $update->({ pending => { sockets => 2 } }, { cores => 3 }) }, 'pending topology');
    ok(
        !eval {
            PVE::QemuServer::GroupPolicy::move(@args, { scsi0 => $v }, {}, $v, 0, 5 * $gib);
            1;
        },
        'resize',
    );
    ok(
        !eval { PVE::QemuServer::GroupPolicy::move(@args, { scsi0 => $v }, {}, $v, 1); 1 },
        'keep source on move',
    );
    ok(
        eval { PVE::QemuServer::GroupPolicy::clone(@args, { scsi0 => $v, unused0 => $u }, {}); 1 },
        'clone excludes unused',
    );
    ok(
        !eval { PVE::QemuServer::GroupPolicy::clone(@args, { cores => 5 }, {}); 1 },
        'clone CPU check',
    );
}
{
    no warnings qw(once redefine);
    my $deleted = 0;
    my $raw;
    local *PVE::QemuConfig::lock_config = sub { return $_[2]->(); };
    local *PVE::QemuConfig::config_file = sub { return 'test'; };
    local *PVE::Tools::file_get_contents = sub { return $raw; };
    local *PVE::QemuConfig::destroy_config = sub { $deleted++; };
    for my $body ('', "lock: backup\n", "lock: create\nmemory: 256\n", "# saved\nlock: create\n") {
        $raw = $body;
        ok(!PVE::QemuServer::GroupPolicy::discard_restore_reservation(100), 'keep changed config');
    }
    is($deleted, 0, 'no other configs deleted');
    $raw = "lock: create\n";
    ok(PVE::QemuServer::GroupPolicy::discard_restore_reservation(100), 'drop empty reservation');
    is($deleted, 1, 'only reservation deleted');
}
done_testing();
