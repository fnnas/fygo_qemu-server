package PVE::QemuServer::UPS;

use strict;
use warnings;

use PVE::Exception qw(raise_param_exc);
use PVE::JSONSchema qw(parse_property_string);
use PVE::QemuServer::PCI;

my @identity = qw(manufacturer model serial);
my $text = '^[!-+\x2d-~](?:[ -+\x2d-~]{0,61}[!-+\x2d-~])?$';
my $format = {
    (map {
        my ($field, $default) = @$_;
        $field => {
            type => 'string',
            format_description => 'text',
            optional => 1,
            pattern => $text,
            maxLength => 63,
            default => $default,
            description => "UPS $field shown to the guest.",
        }
    } (['manufacturer', 'QEMU'], ['model', 'Virtual USB UPS'], ['serial', '1'])),
    (map {
        my ($field, $default, $description) = @$_;
        $field => {
            type => 'boolean',
            optional => 1,
            default => $default,
            description => $description,
        }
    } (
        ['disconnected', 0, 'Disconnect the USB UPS while retaining its port.'],
        ['online', 1, 'AC utility power is available.'],
        ['charging', 0, 'The UPS battery is charging.'],
    )),
    (map {
        my ($field, $default, $max, $description) = @$_;
        $field => {
            type => 'integer',
            optional => 1,
            minimum => 0,
            maximum => $max,
            default => $default,
            description => $description,
        }
    } (
        ['charge', 100, 100, 'Remaining battery capacity in percent.'],
        ['load', 20, 100, 'Output load in percent.'],
        ['runtime', 3600, 65534, 'Estimated battery run time in seconds.'],
        ['low-charge', 20, 100, 'Low battery threshold in percent.'],
    )),
};

sub config_description {
    return {
        type => 'string',
        format => $format,
        optional => 1,
        description => 'Virtual USB HID uninterruptible power supply.',
    };
}

sub parse {
    my ($value) = @_;
    return if !defined($value);
    my $ups = parse_property_string($format, $value);
    $ups->{$_} //= $format->{$_}->{default} for keys %$format;
    raise_param_exc({ ups0 => 'the UPS battery cannot charge while utility power is offline' })
        if !$ups->{online} && $ups->{charging};
    return $ups;
}

sub state {
    my ($ups) = @_;
    return join(
        ':',
        $ups->{disconnected} ? 0 : 1,
        map { $ups->{$_} } qw(online charging charge load runtime low-charge),
    );
}

sub devices {
    my ($ups, $arch) = @_;
    my $address = PVE::QemuServer::PCI::print_pci_addr('ups-xhci', $arch);
    return (
        '-device',
        "qemu-xhci,id=ups-xhci,p2=1,p3=0$address",
        '-device',
        join(
            ',', 'usb-hid-ups', 'id=ups0', 'bus=ups-xhci.0', 'port=1',
            'state=' . state($ups),
            map { "$_=$ups->{$_}" } @identity,
        ),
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
