#!/usr/bin/perl

use strict;
use warnings;

use Test::Exception;
use Test::More;

use PVE::QemuServer::PCI;
use PVE::QemuServer::UPS;

my $parse = \&PVE::QemuServer::UPS::parse;
my $live = \&PVE::QemuServer::UPS::live_state_update;
my $options = 'model=QA UPS,disconnected=1';

is(PVE::QemuServer::UPS::state($parse->('online=1')), '1:1:0:100:20:3600:20',
    'default state and capacity');
is($live->($options, 'model=QA UPS,online=0,charge=17,runtime=600,load=51'),
    '1:0:0:17:51:600:20', 'connect and update state in one operation');
is($live->('online=1', 'online=1,disconnected=1'), '0:1:0:100:20:3600:20',
    'disconnect without dropping the device or port');
is($live->('online=1', 'model=Other,online=1'), undef, 'identity change requires cold start');
is($live->(undef, 'online=1'), undef, 'USB UPS must be configured at cold boot');
throws_ok { $parse->('online=0,charging=1') } qr/cannot charge/, 'invalid charging state';
throws_ok { $parse->('charge=101') } qr/maximum/, 'invalid remaining capacity';

for my $arch (qw(x86_64 aarch64)) {
    my $config = { ups0 => $options };
    my @device = PVE::QemuServer::UPS::devices($parse->($options), $arch);
    is_deeply(\@device, [
        '-device', 'qemu-xhci,id=ups-xhci,p2=1,p3=0,bus=pci.4,addr=0x1d',
        '-device', 'usb-hid-ups,id=ups0,bus=ups-xhci.0,port=1,state=0:1:0:100:20:3600:20,'
            . 'manufacturer=QEMU,model=QA UPS,serial=1',
    ], "$arch has a dedicated port even when the USB UPS is disconnected");
    my $bridges = PVE::QemuServer::PCI::get_pci_bridges($config, $arch, 0, 0, sub { 0 }, {});
    like(join(' ', @$bridges), qr/pci-bridge,id=pci\.4,/, "$arch creates the required PCI bridge");
}

done_testing();
