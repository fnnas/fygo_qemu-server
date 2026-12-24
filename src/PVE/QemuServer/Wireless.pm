package PVE::QemuServer::Wireless;

use strict;
use warnings;
use File::Path qw(make_path);
use JSON qw(encode_json decode_json);
use MIME::Base64 qw(decode_base64 encode_base64);
use Encode qw(encode_utf8);

use PVE::JSONSchema qw(get_standard_option parse_property_string print_property_string);
use PVE::Tools;
use PVE::Exception qw(raise_param_exc);

my @chips = qw(8822ce 8822be 8812ae 8821ae 8814ae 8821ce 8723de
    8811au 8811cu 8812au 8812bu 8812cu 8814au 8821au 8821cu 8822bu 8822cu 8723du
    8822cs 8822bs 8821cs 8723ds 8723bs 8723cs);

my %profile = (
    map { $_ => { type => 'integer', minimum => 0, maximum => 100,
        optional => 1, description => 'Per-adapter packet loss in percent.' } }
        qw(interference rx-loss tx-loss)
);
$profile{'coex-rate'} = { type => 'integer', minimum => 0, maximum => 1000000,
    optional => 1, description => 'Busy 2.4 GHz coexistence limit in kbit/s per direction.' };

sub profile_schema {
    return { map { $_ => { %{$profile{$_}} } } keys %profile };
}

sub profile_json {
    my ($net) = @_;
    return JSON->new->canonical->encode({ map { $_ => int($net->{$_} // 0) } keys %profile });
}

sub radio {
    my ($conf, $param, $qmp, $write) = @_;
    my $id = $param->{adapter};
    raise_param_exc({ adapter => 'wireless adapter not configured' }) if !$conf->{$id};
    if ($write && defined($param->{event})) {
        $qmp->('qom-set', path => "/machine/peripheral/$id", property => 'wake-event',
            value => $param->{event});
        return undef;
    }
    my @args = (path => "/machine/peripheral/$id", property => 'radio-profile');
    return decode_json($qmp->('qom-get', @args)) if !$write;
    my @given = grep { defined($param->{$_}) } keys %profile;
    raise_param_exc({ adapter => 'supply all radio settings or restore' })
        if $param->{restore} ? scalar(@given) : scalar(@given) != scalar(keys %profile);
    $qmp->('qom-set', @args, value => $param->{restore} ? 'restore' : profile_json($param));
    return undef;
}

my $format = {
    %profile,
    family => { type => 'string', enum => ['rtw88'], description => 'Wireless adapter family.' },
    chip => { type => 'string', enum => \@chips, description => 'Realtek chipset and transport.' },
    bridge => get_standard_option('pve-bridge-id'),
    macaddr => get_standard_option('mac-addr', { optional => 1 }),
    group => { type => 'string', optional => 1, format_description => 'group', pattern => '^[A-Za-z0-9_-]{1,32}$',
        description => 'Node-local radio group for guest-hosted access points.' },
    tag => { type => 'integer', minimum => 1, maximum => 4094, optional => 1, description => 'VLAN tag.' },
    rate => { type => 'number', minimum => 0, optional => 1, description => 'Rate limit in MB/s.' },
    'wake-rx' => {
        type => 'boolean', optional => 1, default => 0,
        description => 'Allow armed WoWLAN packet filters to receive traffic during S3.',
    },
    bluetooth => { type => 'boolean', optional => 1, description => 'Enable the Bluetooth companion on combo adapters.' },
    air => {
        type => 'string', optional => 1, maxLength => 16384,
        pattern => '^[A-Za-z0-9+/]+={0,2}$', format_description => 'base64',
        description => 'Base64 encoded JSON array of simulated hotspots.',
    },
};

sub description {
    return { type => 'string', optional => 1, format => $format, description => 'Wireless network adapter.' };
}

sub parse {
    my ($value) = @_;
    my $net = parse_property_string($format, $value);
    die "invalid wireless adapter\n" if !$net;
    my $combo = $net->{chip} =~ /^(?:8723|8821|8822)/;
    $net->{bluetooth} //= $combo ? 1 : 0;
    die "selected adapter has no Bluetooth companion\n" if !$combo && $net->{bluetooth};
    return $net;
}

sub air {
    my ($net) = @_;
    my $single = $net->{chip} =~ /^8723/;
    my @modes = qw(open wep wpa wpa2 wpa3 mixed);
    my @channels = (1, 6, 11, 1, 6, 11, 36, 40, 44, 48, 36, 40);
    if (!defined($net->{air})) {
        return [map {
            my $band = $_ < 6 ? '2G4' : '5G';
            my $mode = $modes[$_ % 6];
            +{
                ssid => "RTW88-$band-" . uc($mode), security => $mode,
                channel => $channels[$_], rssi => -30 - 5 * $_,
                bssid => sprintf("02:88:00:00:00:%02x", $_ + 1),
            }
        } 0 .. ($single ? 5 : 11)];
    }
    my $aps = decode_json(decode_base64($net->{air}));
    die "expected up to 32 hotspots\n" if ref($aps) ne 'ARRAY' || @$aps > 32;
    my %seen;
    my @active;
    for my $ap (@$aps) {
        die "invalid hotspot\n" if ref($ap) ne 'HASH'
            || grep { !/^(ssid|bssid|security|channel|rssi|hidden|enabled|password)$/ } keys %$ap;
        my ($name, $mac, $mode, $ch, $rssi) = $ap->@{qw(ssid bssid security channel rssi)};
        die "invalid SSID\n" if !defined($name) || ref($name) || !length($name)
            || length(encode_utf8($name)) > 32 || $name =~ /\x00/;
        die "invalid or duplicate BSSID\n" if !defined($mac)
            || $mac !~ /^[0-9a-f][02468ace](?::[0-9a-f]{2}){5}\z/i
            || $mac eq '00:00:00:00:00:00' || $seen{lc($mac)}++;
        die "invalid security mode\n" if !defined($mode) || !grep { $mode eq $_ } @modes;
        if (defined(my $pw = $ap->{password})) {
            die "invalid hotspot password\n" if ref($pw) || $pw =~ /[\0\r\n]/;
            my $size = length(encode_utf8($pw));
            die "invalid hotspot password length\n"
                if $mode eq 'open' || ($mode eq 'wep' ? ($size != 5 && $size != 13)
                    : ($size < 8 || $size > 63));
            $ap->{password} = "$pw";
        }
        die "invalid signal strength\n" if !defined($rssi) || $rssi !~ /^-\d{1,3}\z/
            || $rssi < -100 || $rssi > -1;
        die "invalid channel for $net->{chip}\n" if !defined($ch) || $ch !~ /^\d{1,3}\z/
            || !(($ch >= 1 && $ch <= 14) || (!$single && (
                (($ch >= 36 && $ch <= 64) || ($ch >= 100 && $ch <= 144)) && $ch % 4 == 0
                || ($ch >= 149 && $ch <= 165 && $ch % 4 == 1))));
        for my $flag (qw(enabled hidden)) {
            die "invalid $flag\n" if exists($ap->{$flag}) && !JSON::is_bool($ap->{$flag});
        }
        next if exists($ap->{enabled}) && !delete($ap->{enabled});
        $ap->{ssid} = "$name";
        $ap->{channel} = int($ch);
        $ap->{rssi} = int($rssi);
        push @active, $ap;
    }
    return \@active;
}

sub prepare {
    my ($param, $clone) = @_;
    for my $key (grep { /^wlan[0-3]$/ } keys %$param) {
        my $net = parse($param->{$key});
        air($net);
        if ($clone || !$net->{macaddr}) {
            my $dc = PVE::Cluster::cfs_read_file('datacenter.cfg');
            $net->{macaddr} = PVE::Tools::random_ether_addr($dc->{mac_prefix});
            $param->{$key} = print_property_string($net, $format);
        }
    }
}

sub devices {
    my ($vmid, $conf, $dry_run, $board) = @_;
    my @args;
    my $usb;
    for my $i (0 .. 3) {
        my $id = "wlan$i";
        next if !$conf->{$id};
        my $net = parse($conf->{$id});
        my $type = $net->{chip} =~ /u$/ ? 'usb' : $net->{chip} =~ /s$/ ? 'sdio' : 'pcie';
        my $slot = $type eq 'pcie' ? $board->{wireless}->{$id} : undef;
        my $addr = sprintf('0x%x', 25 + $i);
        my $dir = '/usr/libexec/qemu-server';
        my $iface = "tap" . $vmid . "i8$i";
        push @args, '-netdev', "tap,id=net-$id,ifname=$iface,script=$dir/pve-bridge,downscript=$dir/pve-bridgedown";
        my $dev = {
            driver => "rtw88-$type", id => $id, chip => "$net->{chip}", netdev => "net-$id",
        };
        $dev->{'radio-profile'} = profile_json($net) if grep { $net->{$_} } keys %profile;
        my $aps = air($net);
        my $json = JSON->new->canonical->utf8->encode($aps);
        if (grep { defined($_->{password}) } @$aps) {
            my $path = "/var/run/qemu-server/$vmid.$id.json";
            PVE::Tools::file_set_contents($path, $json, 0600) if !$dry_run;
            $dev->{'air-file'} = $path;
        } else {
            $dev->{air} = Encode::decode_utf8($json);
        }
        # Preserve normal QEMU suspend behaviour unless explicitly enabled.
        $dev->{'wake-rx'} = JSON::true if $net->{'wake-rx'};
        $dev->{group} = "$net->{group}" if defined($net->{group});
        $dev->{mac} = $net->{macaddr} if $net->{macaddr};
        if (($type eq 'usb' || ($net->{bluetooth} && $type eq 'pcie' && !$slot)) && !$usb++) {
            push @args, '-device', 'qemu-xhci,id=wlan-xhci,p2=8,p3=8,bus=pci.2,addr=0x1d';
        }
        if ($net->{bluetooth}) {
            $dev->{'bt-peer'} = $type eq 'sdio'
                ? "/chardevs/bt-$id" : "/machine/peripheral/bt-$id";
            my $dir = '/var/lib/qemu-server/rtw88';
            if (!$dry_run && !-d $dir) {
                make_path($dir, { mode => 0700 });
            }
            my $mac = $net->{macaddr} // sprintf('02:88:%02x:%02x:%02x:%02x',
                ($vmid >> 16) & 255, ($vmid >> 8) & 255, $vmid & 255, $i);
            $mac =~ s/://g;
            if ($type eq 'sdio') {
                my $group = $net->{group} // '';
                push @args, '-chardev', "rtw88-h5,id=bt-$id,path=$net->{chip}:$mac:$group:$vmid-$id";
            } else {
                my $bus = $slot ? $slot->{bus} : 'wlan-xhci.0';
                my $port = $slot ? $slot->{port} : $i + 5;
                my $group = defined($net->{group}) ? ",group=$net->{group}" : '';
                push @args, '-device', "rtw88-bt,id=bt-$id,chip=$net->{chip},address=0x$mac,bond-id=$vmid-$id,bus=$bus,port=$port$group";
            }
        }
        if ($type eq 'usb') {
            $dev->{bus} = 'wlan-xhci.0';
            $dev->{port} = '' . ($i + 1);
        } elsif ($type eq 'sdio') {
            my $multi = $net->{bluetooth} ? ',multifunction=on' : '';
            push @args, '-device', "sdhci-pci,id=sdhci-$id,sd-spec-version=3,bus=pci.2,addr=$addr$multi";
            push @args, '-device', "pci-serial,id=uart-$id,chardev=bt-$id,bus=pci.2,addr=$addr.1"
                if $net->{bluetooth};
            $dev->{bus} = "pci.2/sdhci-$id/sd-bus";
        } else {
            $dev->{bus} = $slot ? 'pcie.0' : 'pci.2';
            $dev->{addr} = $slot ? $slot->{addr} : $addr;
        }
        push @args, '-device', JSON->new->canonical->utf8->encode($dev);
    }
    return @args;
}

sub bluetooth {
    my ($conf, $param, $qmp) = @_;
    my $result = {};
    for my $id (sort grep { /^wlan[0-3]$/ } keys %$conf) {
        my $net = parse($conf->{$id});
        next if !$net->{bluetooth};
        my $path = $net->{chip} =~ /s$/ ? "/chardevs/bt-$id" : "/machine/peripheral/bt-$id";
        if ($param->{adapter}) {
            next if $param->{adapter} ne $id;
            my $set_sensor = defined($param->{battery}) || defined($param->{temperature});
            raise_param_exc({ adapter => "select exactly one Bluetooth operation" })
                if (!!$param->{restore} + !!$param->{action} + $set_sensor) != 1;
            if (my $action = $param->{action}) {
                $qmp->('qom-set', path => $path, property => 'peripherals', value => $action);
                return undef;
            }
            my $sensor = { battery => 85, temperature => 2350 };
            if ($set_sensor) {
                if (!defined($param->{battery}) || !defined($param->{temperature})) {
                    $sensor = decode_json($qmp->('qom-get', path => $path, property => 'sensor'));
                }
                for my $field (qw(battery temperature)) {
                    $sensor->{$field} = int($param->{$field}) if defined($param->{$field});
                }
            }
            $qmp->('qom-set', path => $path, property => 'sensor', value => encode_json($sensor));
            return undef;
        }
        my $read = sub {
            return decode_json(encode_utf8($qmp->('qom-get', path => $path, property => shift)));
        };
        my @events = grep { $_->{seq} > ($param->{after} // 0) } reverse @{$read->('radio-events')};
        my $limit = $param->{limit} // 64;
        splice(@events, $limit) if @events > $limit;
        $result->{$id} = { sensor => $read->('sensor'), peripherals => $read->('peripherals'), events => \@events };
    }
    die "Bluetooth adapter not configured\n" if $param->{adapter};
    return $result;
}

sub runtime {
    my ($conf, $param, $qmp, $reveal) = @_;
    my $id = $param->{adapter};
    my $read = sub {
        my ($key) = @_;
        my $json = $qmp->('qom-get', path => "/machine/peripheral/$key", property => 'air-status');
        return decode_json(encode_utf8($json));
    };
    if (!$id) {
        my $result = {};
        for my $key (grep { /^wlan[0-3]$/ } keys %$conf) {
            my $aps = $read->($key);
            if (!$reveal) {
                delete $_->{password} for @$aps;
            }
            $result->{$key} = $aps;
        }
        return $result;
    }
    raise_param_exc({ adapter => 'wireless adapter not configured' }) if !$conf->{$id};
    my $net = parse($conf->{$id});
    my $aps;
    if ($param->{restore}) {
        raise_param_exc({ restore => 'restore cannot be combined with hotspot edits' })
            if grep { defined($param->{$_}) } qw(action hotspot bssid rssi);
        $aps = air($net);
    } else {
        my $action = $param->{action} // 'signal';
        raise_param_exc({ action => 'invalid hotspot parameters' })
            if ($action eq 'signal') != defined($param->{rssi})
            || ($action ne 'add') != defined($param->{bssid})
            || ($action eq 'add' || $action eq 'edit') != defined($param->{hotspot});
        $aps = $read->($id);
        delete $_->{connected} for @$aps;
        my $index;
        if ($action ne 'add') {
            ($index) = grep { lc($aps->[$_]->{bssid}) eq lc($param->{bssid}) } 0 .. $#$aps;
            raise_param_exc({ bssid => 'hotspot no longer exists' }) if !defined($index);
        }
        if ($action eq 'signal') {
            $aps->[$index]->{rssi} = int($param->{rssi});
        } elsif ($action eq 'remove') {
            splice(@$aps, $index, 1);
        } else {
            my $ap = eval { decode_json(decode_base64($param->{hotspot})) };
            raise_param_exc({ hotspot => 'invalid hotspot' })
                if ref($ap) ne 'HASH' || exists($ap->{enabled});
            $aps->[$index // scalar(@$aps)] = $ap;
        }
        $aps = eval { air({ %$net, air => encode_base64(encode_json($aps), '') }) };
        raise_param_exc({ hotspot => $@ }) if $@;
    }
    $qmp->('qom-set', path => "/machine/peripheral/$id", property => 'air',
        value => Encode::decode_utf8(encode_json($aps)));
    return undef;
}

1;
