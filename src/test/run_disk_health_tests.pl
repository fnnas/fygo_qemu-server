use strict;
use warnings;
use Test::More;
use JSON ();
use MIME::Base64 qw(encode_base64url);
use PVE::QemuServer::DiskHealth;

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
done_testing();
