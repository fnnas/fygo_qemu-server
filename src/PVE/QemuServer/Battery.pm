package PVE::QemuServer::Battery;

use strict;
use warnings;

use PVE::AbstractConfig;
use PVE::Exception qw(raise_param_exc);
use PVE::JSONSchema qw(parse_property_string);
use PVE::QemuServer::Helpers;

my $identity_pattern = qr/^[!-+\x2d-~](?:[ -+\x2d-~]{0,29}[!-+\x2d-~])?$/;
my %mode = (idle => 0, discharging => 1, charging => 2);
my @identity = qw(type manufacturer model serial chemistry);

my $format = {
    type => {
        type => 'string',
        enum => [qw(acpi sbs)],
        default => 'acpi',
        default_key => 1,
        optional => 1,
        description => 'ACPI control method battery or Smart Battery System.',
    },
    (map {
        my ($field, $default) = @$_;
        $field => {
            type => 'string',
            pattern => "$identity_pattern",
            maxLength => 31,
            format_description => 'text',
            optional => 1,
            default => $default,
            description => "Battery $field shown to the guest.",
        }
    } (
        ['manufacturer', 'QEMU'],
        ['model', 'Virtual Battery'],
        ['serial', '1'],
        ['chemistry', 'LION'],
    )),
    disconnected => {
        type => 'boolean',
        optional => 1,
        default => 0,
        description => 'Report the battery as removed while retaining the battery interface.',
    },
    'design-capacity' => {
        type => 'integer',
        minimum => 1,
        maximum => 2147483647,
        optional => 1,
        default => 50000,
        description => 'Design capacity in mWh.',
    },
    'full-capacity' => {
        type => 'integer',
        minimum => 1,
        maximum => 2147483647,
        optional => 1,
        description => 'Full charge capacity in mWh. Defaults to the design capacity.',
    },
    'remaining-capacity' => {
        type => 'integer',
        minimum => 0,
        maximum => 2147483647,
        optional => 1,
        description => 'Remaining capacity in mWh. Defaults to the full charge capacity.',
    },
    status => {
        type => 'string',
        enum => [qw(idle discharging charging)],
        optional => 1,
        default => 'idle',
        description => 'Current battery charging status.',
    },
    rate => {
        type => 'integer',
        minimum => 0,
        maximum => 2147483647,
        optional => 1,
        description => 'Charge or discharge power in mW. Defaults to 1 A for active SBS batteries and zero otherwise.',
    },
    voltage => {
        type => 'integer',
        minimum => 1,
        maximum => 65535,
        optional => 1,
        default => 11400,
        description => 'Battery voltage in mV.',
    },
};

sub config_description {
    return {
        type => 'string',
        format => $format,
        optional => 1,
        description => 'Virtual notebook battery.',
    };
}

sub parse {
    my ($value) = @_;
    my $battery = parse_property_string($format, $value);
    for my $key (keys %$format) {
        $battery->{$key} //= $format->{$key}->{default}
            if defined($format->{$key}->{default});
    }
    my $design = $battery->{'design-capacity'};
    my $full = $battery->{'full-capacity'} //= $design;
    my $remaining = $battery->{'remaining-capacity'} //= $full;
    my $active_sbs = $battery->{type} eq 'sbs' && $battery->{status} ne 'idle';
    # SBS reports signed whole mA. A zero current loses the direction.
    $battery->{rate} //= $active_sbs ? $battery->{voltage} : 0;
    raise_param_exc({
        battery0 => 'remaining capacity must not exceed full capacity or design capacity',
    }) if $remaining > $full || $full > $design;

    if ($battery->{type} eq 'sbs') {
        raise_param_exc({ battery0 => 'Smart Battery serial must be between 0 and 65535' })
            if $battery->{serial} !~ /^[0-9]{1,5}$/ || $battery->{serial} > 65535;
        $battery->{serial} = 0 + $battery->{serial};
        raise_param_exc({
            battery0 => 'Smart Battery capacities must be multiples of 10 mWh, up to 655340 mWh',
        }) if $design > 655340 || $design % 10 || $full % 10 || $remaining % 10;
        raise_param_exc({ battery0 => 'Smart Battery design capacity exceeds 65534 mAh' })
            if int($design * 1000 / $battery->{voltage} + 0.5) > 65534;
        my $current = int($battery->{rate} * 1000 / $battery->{voltage});
        raise_param_exc({ battery0 => 'Smart Battery charge/discharge current must be at least 1 mA' })
            if $active_sbs && !$current;
        raise_param_exc({ battery0 => 'Smart Battery charge/discharge current exceeds 32767 mA' })
            if $current > 32767;
    }
    return $battery;
}

sub validate_config {
    my ($conf) = @_;
    return if !defined($conf->{battery0});
    raise_param_exc({ battery0 => 'requires an x86_64 VM with ACPI enabled' })
        if PVE::QemuServer::Helpers::get_vm_arch($conf) ne 'x86_64' || !($conf->{acpi} // 1);
    return parse($conf->{battery0});
}

sub validate_update {
    my ($conf, $changes, $deletions) = @_;
    my %next = (%$conf, %{ $conf->{pending} // {} });
    my $pending_delete = PVE::AbstractConfig->parse_pending_delete($next{delete});
    delete @next{keys %$pending_delete};
    delete @next{@$deletions};
    @next{keys %$changes} = values %$changes;
    validate_config(\%next);
}

sub state {
    my ($battery) = @_;
    return join(
        ':',
        $battery->{disconnected} ? 0 : 1,
        $battery->{'design-capacity'},
        $battery->{'full-capacity'},
        $battery->{'remaining-capacity'},
        $mode{ $battery->{status} },
        $battery->{rate},
        $battery->{voltage},
    );
}

sub device {
    my ($battery) = @_;
    return join(
        ',',
        'isa-acpi-battery',
        'id=battery0',
        'state=' . state($battery),
        'interface=' . $battery->{type},
        map { "$_=$battery->{$_}" } grep { $_ ne 'type' } @identity,
    );
}

sub live_state_update {
    my ($old, $new) = @_;
    return if !defined($old) || !defined($new);
    my ($before, $after) = (parse($old), parse($new));
    return if grep { $before->{$_} ne $after->{$_} } @identity;
    return state($after);
}

1;
