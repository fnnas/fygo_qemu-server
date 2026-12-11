#!/usr/bin/perl

use strict;
use warnings;

use Test::Exception;
use Test::More;

use PVE::QemuServer::Battery;

my $validate = \&PVE::QemuServer::Battery::validate_config;
my $live = \&PVE::QemuServer::Battery::live_state_update;
my $device = \&PVE::QemuServer::Battery::device;
my $changes = 'design-capacity=62000,full-capacity=58000,remaining-capacity=19000';

my $acpi = $validate->({ arch => 'x86_64', battery0 => 'acpi' });
is($device->($acpi), 'isa-acpi-battery,id=battery0,state=1:50000:50000:50000:0:0:11400,'
        . 'interface=acpi,manufacturer=QEMU,model=Virtual Battery,serial=1,chemistry=LION',
    'default ACPI device');

my $sbs = $validate->({ arch => 'x86_64', battery0 => "sbs,model=QA Battery,disconnected=1,$changes" });
is($live->('sbs', 'sbs,status=discharging'), '1:50000:50000:50000:1:11400:11400',
    'SBS defaults to a 1 A discharge');
is($live->('sbs', 'sbs,status=charging,voltage=12000'), '1:50000:50000:50000:2:12000:12000',
    'SBS default follows voltage');
is($live->('sbs', 'sbs,status=charging,rate=12'), '1:50000:50000:50000:2:12:11400',
    'accept the smallest power yielding a nonzero current');
is($live->('acpi', 'acpi,status=charging'), '1:50000:50000:50000:2:0:11400',
    'ACPI rate default unchanged');
like($device->($sbs), qr/state=0:62000:58000:19000:0:0:11400,interface=sbs,.*model=QA Battery,/,
    'cold device starts configured but disconnected');
is($live->('sbs,disconnected=1', "sbs,$changes,status=discharging,rate=5000"),
    '1:62000:58000:19000:1:5000:11400', 'online reconnection and state update');
is($live->('sbs', 'sbs,disconnected=1'),
    '0:50000:50000:50000:0:0:11400', 'online disconnect');
is($live->('acpi', 'acpi,design-capacity=43000'),
    '1:43000:43000:43000:0:0:11400', 'omitted capacities inherit the preceding capacity');
is($live->('sbs,serial=0001', 'sbs,serial=1'), '1:50000:50000:50000:0:0:11400',
    'equivalent SBS serial keeps runtime updates enabled');
is($live->('acpi', 'sbs'), undef, 'interface changes require cold start');
is($live->('acpi', 'acpi,model=Other'), undef, 'identity changes require cold start');
is($live->(undef, 'acpi'), undef, 'adding a missing battery requires cold start');

for my $case (
    [{ arch => 'aarch64', battery0 => 'acpi' }, qr/requires an x86_64/],
    [{ arch => 'x86_64', acpi => 0, battery0 => 'acpi' }, qr/requires an x86_64/],
    [{ arch => 'x86_64', battery0 => 'acpi,remaining-capacity=51000' }, qr/must not exceed/],
    [{ arch => 'x86_64', battery0 => 'sbs,serial=text' }, qr/serial must be/],
    [{ arch => 'x86_64', battery0 => 'sbs,remaining-capacity=1003' }, qr/multiples of 10/],
    [{ arch => 'x86_64', battery0 => 'sbs,voltage=1' }, qr/exceeds 65534 mAh/],
    [{ arch => 'x86_64', battery0 => 'sbs,rate=800000' }, qr/exceeds 32767 mA/],
    [{ arch => 'x86_64', battery0 => 'sbs,status=charging,rate=0' }, qr/at least 1 mA/],
    [{ arch => 'x86_64', battery0 => 'sbs,status=discharging,rate=11' }, qr/at least 1 mA/],
) {
    my ($config, $error) = @$case;
    throws_ok { $validate->($config) } $error, "invalid battery configuration ($error)";
}

lives_ok {
    PVE::QemuServer::Battery::validate_update(
        { arch => 'x86_64', battery0 => 'sbs', pending => { delete => 'battery0' } },
        { acpi => 0 },
        [],
    );
} 'allow disabling ACPI with a pending battery removal';

done_testing();
