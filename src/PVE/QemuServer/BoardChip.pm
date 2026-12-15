package PVE::QemuServer::BoardChip;

use strict;
use warnings;
use utf8;

# Physical channels and their encoding are chip properties. A board only
# assigns roles, masks reserved channels and narrows the valid input range.
my %chips = (
    'it8613e-superio' => {
        space => 'hwm',
        sensors => {
            fan => ['fan%d-rpm', 1, 5, 0, 61363, 'RPM'],
            temperature => ['temp%d-mc', 1, 3, -128000, 127000, 'm°C'],
            voltage => ['in%d-mv', 0, 12, 0, 2805, 'mV'],
        },
        tach => [[0x0d, 0x18], [0x0e, 0x19], [0x0f, 0x1a], [0x80, 0x81], [0x82, 0x83]],
        pwm => [0x15, 0x16, 0x17, 0x1e, 0x1f],
        voltage => [0x20 .. 0x28, 0x2f, 0x2c, 0x2d, 0x2e],
        clock => 675000,
        min_rpm => 10,
    },
    it5570 => {
        space => 'ec',
        sensors => {
            fan => ['fan%d-rpm', 1, 3, 0, 65535, 'RPM', 1200],
            voltage => ['vin%d-mv', 0, 7, 0, 3000, 'mV', 1500],
        },
        tach => [0x181e, 0x1820, 0x1845],
        pwm => [0x1802 .. 0x1809],
        voltage => [0x1918, 0x1907, 0x190a, 0x190d, 0x1939, 0x193c, 0x193f, 0x1942],
        clock => 2156250,
        min_rpm => 33,
    },
);

for my $chip (values %chips) {
    for my $kind (keys %{$chip->{sensors}}) {
        my ($fmt, $first, $last, $lo, $hi, $unit, $start) = @{$chip->{sensors}->{$kind}};
        for my $n ($first .. $last) {
            my $key = sprintf($fmt, $n);
            my $input = $chip->{inputs}->{$key} = {
                type => $kind, channel => $n, min => $lo, max => $hi, unit => $unit,
                property => $key, writable => 1,
            };
            $input->{start} = $start if defined($start);
            $input->{space} = 'ec' if $chip->{space} eq 'ec';
        }
    }
}

# Treat the descriptors as immutable. Per-VM overrides go on the binding copy.
sub preset {
    my ($type) = @_;
    return $chips{$type} // die "unknown board chip\n";
}

1;
