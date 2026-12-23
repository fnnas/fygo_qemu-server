package PVE::QemuServer::Board;

use strict;
use warnings;
use JSON qw(decode_json);
use POSIX qw(strftime);
use MIME::Base64 qw(decode_base64 encode_base64);
use File::Basename qw(dirname);
use PVE::Tools ();
use PVE::QemuServer::BoardChip;
use PVE::QemuServer::ScriptDisk;

my %profiles;

sub profiles {
    return \%profiles if %profiles;
    my $dir = dirname(__FILE__) . '/../../usr/boards';
    $dir = '/usr/share/qemu-server/boards' if !-d $dir;
    my %loaded;
    for my $file (sort glob("$dir/*.json")) {
        my ($id) = $file =~ m{/([a-z][a-z0-9-]{1,32})\.json\z} or die "bad board path $file\n";
        # pvedaemon runs under perl -T. Check packaged strings before decoding
        # so QEMU arguments are untainted and JSON numbers retain their type.
        my $raw = PVE::Tools::file_get_contents($file);
        my ($json) = $raw =~ m{\A((?:[{}\[\],: \t\r\n0-9.a-zE+-]++|"[a-zA-Z0-9 ._:+/()-]*+")++)\z};
        die "invalid board data in $file\n" if !defined($json);
        my $p = decode_json($json);
        die "unsupported board base in $file\n" unless ($p->{base} // '') =~ /^(?:q35|i440fx)\z/
            && ($p->{version} // '') =~ /^\d+\.\d+\z/;
        die "board name must match $id in $file\n" if ($p->{name} // '') ne $id;
        $loaded{$id} = $p;
    }
    %profiles = %loaded;
    return \%profiles;
}

sub profile {
    my ($conf) = @_;
    my ($id) = ($conf->{machine} // '') =~ /(?:^|,)(?:type=)?([a-z][a-z0-9-]*)(?:\+pve\d+)?(?:,|$)/;
    return $id ? profiles()->{$id} : undef;
}

sub smbios_defaults {
    my ($conf) = @_;
    my $p = profile($conf) or return {};
    return { %{ $p->{smbios} // {} } };
}

# Only creation allocates a serial. Subsequent edits and restores use smbios1.
sub initialize_serial {
    my ($conf, $fields, $now) = @_;
    my $p = profile($conf) or return;
    my $rule = $p->{serial} or return;
    return if length($fields->{serial} // '') || defined($p->{smbios}->{serial});
    my $stem = uc(join('', map { $p->{smbios}->{$_} // '' } qw(manufacturer product version sku)));
    $stem =~ s/[^A-Z0-9]//g;
    my $stamp = strftime('%Y%m%d%H%M%S', gmtime(($now // time()) + 60 * $rule->{utcOffset}));
    my $serial = $rule->{prefix} . $stem . 'D' . $stamp;
    $fields->{serial} = $fields->{base64} ? encode_base64($serial, '') : $serial;
    return 1;
}

sub unpack_json {
    my ($text) = @_;
    my $raw = decode_base64($text);
    die "invalid Fygo configuration encoding\n" if encode_base64($raw, '') ne $text;
    return JSON->new->utf8->max_depth(10)->decode($raw);
}

sub number {
    my ($value, $min, $max, $name) = @_;
    die "invalid $name (expected $min..$max)\n"
        if !defined($value) || ref($value) || $value !~ /^-?\d+\z/ || $value < $min || $value > $max;
    return int($value);
}

sub it5570_input {
    my ($key, $value) = @_;
    my $chip = PVE::QemuServer::BoardChip::preset('it5570');
    my $input = $chip->{inputs}->{$key} or die "unknown IT5570 input\n";
    my $v = number($value, $input->{min}, $input->{max}, $key);
    die "IT5570 speed below tachometer range\n"
        if $input->{type} eq 'fan' && $v && $v < $chip->{min_rpm};
    return $v;
}

sub sensors {
    my ($values, $profile) = @_;
    die "invalid IT8613E settings\n" if ref($values) ne 'HASH';
    for my $k (keys %$values) {
        die "IT8613E register reserved for board fan curve\n"
            if grep { $_ eq $k } @{ $profile->{reservedInputs} // [] };
        my $chip = PVE::QemuServer::BoardChip::preset('it8613e-superio');
        my $input = $chip->{inputs}->{$k};
        my ($lo, $hi) =
              $input ? @$input{qw(min max)}
            : $k =~ /^fan[2-5]-max-rpm\z/ ? (0, $chip->{inputs}->{'fan2-rpm'}->{max})
            : $k =~ /^fan[2-5]-(?:lock|mode)\z/ ? (0, 1)
            : $k eq 'pme-f4-default' ? (0, 255)
            : die "unknown IT8613E option '$k'\n";
        if ($k =~ /^temp(\d+)-mc$/) {
            my $ch = $1;
            for my $b (values %{ $profile->{bindings} // {} }) {
                next unless $b->{type} eq 'temperature' && $b->{channel} == $ch;
                $lo = $b->{min} // $lo;
                $hi = $b->{max} // $hi;
            }
        }
        $values->{$k} = number($values->{$k}, $lo, $hi, $k);
        die "fan speed below counter range\n"
            if $k =~ /-rpm$/ && $values->{$k} && $values->{$k} < $chip->{min_rpm};
    }
}

# Board profiles are read-only package data. Only add-ons and overrides live in VM config.
# Only emit known device properties. No profile field is a QEMU argument.
sub usb_target {
    my ($drive) = @_;
    my $location = $drive->{'usb-port'};
    return ('usbdisk-xhci', 1 + $drive->{index}) unless defined($location);
    die "invalid USB controller and port\n"
        unless $location =~ /^([a-zA-Z][a-zA-Z0-9_-]{0,35}):([1-8])\z/;
    return ($1, int($2));
}

# pci.4 is shared with the normal PVE peripherals. Keep their slots reserved
# even when the VM has not yet attached the corresponding devices.
sub expansion_slots {
    require PVE::QemuServer::PCI;
    my $map = PVE::QemuServer::PCI::get_pci_addr_map();
    my %used = map { $_->{addr} => 1 } grep { ($_->{bus} // -1) eq '4' } values %$map;
    return map { sprintf('%x.0', $_) } grep { !$used{$_} } 1 .. 31;
}

# Only installed presets may change guest-visible PCI identification.
my sub pci_identity {
    my ($d, $fixed) = @_;
    return '' if !defined($d->{identity});
    die "invalid board PCI identity\n" if !$fixed || ref($d->{identity}) ne 'HASH';
    my $id = $d->{identity};
    my $vendor = number($id->{vendor}, 1, 65534, 'PCI vendor');
    my $device = number($id->{device}, 0, 65534, 'PCI device');
    my $revision = number($id->{revision} // 0, 0, 255, 'PCI revision');
    return ",board-vendor=$vendor,board-device=$device,board-revision=$revision";
}

sub required_devices {
    my ($profile) = @_;
    my %models;
    for my $d (@{$profile->{devices}}) {
        my $type = $d->{type};
        next if $type eq 'rtc' || $type eq 'pm1';
        $type = $d->{model} // 'pcie-root-port' if $type eq 'root-port';
        $type = 'usb-storage' if $type eq 'fnoscheck';
        $models{$type} = 1;
    }
    $models{'usb-tablet'} = 1 if $profile->{tablet};
    return sort keys %models;
}

# Keep fixed functions and non-conflicting preferred addresses in place.
# A fallback must not take another controller's preferred address.
my sub assign_root_addresses {
    my ($conf, $r, $used) = @_;
    my @slots = map { "$_.0" } @{$r->{profile}->{pcieSlots} // [4 .. 19]};
    my @requests;
    for my $i (0 .. 15) {
        my $id = "hostpci$i";
        my $spec = $conf->{$id} // next;
        next if $spec =~ /(?:^|,)tb-dock=/ || $spec !~ /(?:^|,)pcie=(?:1|on|yes|true)(?:,|$)/;
        push @requests, [$id, (4 + $i) . '.0', \@slots];
    }
    # Only function zero on a board root port enables multifunction.
    my @tb = reverse @slots;
    unshift @tb, map { "28.$_" } reverse 1 .. 7 if $used->{'28.0'};
    for my $i (0, 1) {
        my $id = "thunderbolt$i";
        next unless $conf->{$id};
        push @requests, [$id, '28.' . (4 + $i), \@tb];
    }
    my %taken = %$used;
    for my $request (@requests) {
        my ($id, $preferred) = @$request;
        next if $taken{$preferred};
        next if $preferred =~ /^28\./ && !$used->{'28.0'};
        $taken{$preferred} = 1;
        $r->{root_address}->{$id} = $preferred;
    }
    for my $request (@requests) {
        my ($id, undef, $pool) = @$request;
        my $addr = $r->{root_address}->{$id};
        if (!defined($addr)) {
            ($addr) = grep { !$taken{$_} } @$pool;
            die "$id: no free PCIe root address on this board\n" if !defined($addr);
            $taken{$addr} = 1;
        }
        my ($slot, $fn) = split(/\./, $addr);
        $r->{root_address}->{$id} = sprintf('0x%x', $slot) . ($fn ? ".$fn" : '');
    }
}

sub resolve {
    my ($conf) = @_;
    my $board = profile($conf);
    my $custom = defined($board);
    my $extras = $conf->{components} ? unpack_json($conf->{components}) : [];
    my $profile = $board // { devices => [] };
    die "invalid component list\n" unless ref($profile) eq 'HASH'
        && ref($profile->{devices}) eq 'ARRAY' && ref($extras) eq 'ARRAY'
        && @{$profile->{devices}} + @$extras <= 64;
    if ($custom) {
        number($profile->{revision}, 1, 999999, 'revision');
        die "invalid board name\n" unless ($profile->{name} // '') =~ /^[\pL\pN ._-]{1,64}\z/;
    }
    if (defined(my $brand = $profile->{cpuBrand})) {
        die "invalid CPU brand\n" if $brand !~ /^[a-zA-Z0-9 ().+_-]{1,48}\z/;
    }
    my $smbios = $profile->{smbios} // {};
    die "invalid SMBIOS defaults\n" if ref($smbios) ne 'HASH';
    for my $k (keys %$smbios) {
        next if $k eq 'sku' && defined($smbios->{$k}) && $smbios->{$k} eq '';
        die "invalid SMBIOS field '$k'\n" unless $k =~ /^(?:manufacturer|product|sku|version|serial|family)\z/
            && $smbios->{$k} =~ /^[a-zA-Z0-9 _.:+-]{1,64}\z/;
    }

    my $r = { profile => $profile, ports => {}, slots => {}, devices => [], flags => [],
        ids => {}, fixed => {}, usb => {}, custom => $custom };
    $r->{coretemp} = $conf->{coretemp} // $custom;
    die "CPU temperature requires x86_64\n"
        if $r->{coretemp} && ($conf->{arch} // 'x86_64') ne 'x86_64';
    my (%used, %roots, %single, %io);
    my $q35 = $custom ? $profile->{base} eq 'q35' : ($conf->{machine} // '') =~ /q35/;
    if ($custom) {
        die "native SATA requires Q35\n" if !$q35 && $profile->{nativeSata};
        push @{$r->{platform}}, 'sata=' . ($profile->{nativeSata} ? 'on' : 'off') if $q35;
        push @{$r->{platform}}, 'usb=' . ($profile->{nativeUsb} ? 'on' : 'off');
        if ($profile->{nativeSata}) {
            for my $n (0 .. 5) {
                $r->{ports}->{$n} = { controller => 'ich9', port => $n, bus => "ide.$n" };
            }
        }
    }
    my %pages;
    my (%preferred, %pci4_preferred);
    for my $extra (@$extras) {
        next unless ref($extra) eq 'HASH';
        if (($extra->{type} // '') ne 'root-port') {
            $pci4_preferred{$extra->{addr}} = 1 if defined($extra->{addr});
            next;
        }
        $preferred{$extra->{addr}} = 1 if defined($extra->{addr});
    }
    if (!$custom && $q35) {
        # Extra Q35 passthrough bridges use functions of slots 10 and 11.
        for my $i (4 .. 15) {
            my $spec = $conf->{"hostpci$i"} // next;
            next if $spec =~ /(?:^|,)tb-dock=/ || $spec !~ /(?:^|,)pcie=(?:1|on|yes|true)(?:,|$)/;
            $used{($i < 12 ? 16 : 17) . '.0'} = 1;
        }
    }
    my @all = (@{$profile->{devices}}, @$extras);
    die "board components are only supported on x86_64\n" if @all && ($conf->{arch} // 'x86_64') ne 'x86_64';
    for my $i (0 .. $#all) {
        my $d = $all[$i];
        die "invalid device definition\n" if ref($d) ne 'HASH';
        my ($id, $type) = @$d{qw(id type)};
        die "invalid device ID\n" unless ($id // '') =~ /^[a-zA-Z][a-zA-Z0-9_.-]{0,35}\z/;
        die "invalid add-on ID\n" if $i >= @{$profile->{devices}}
            && $id !~ /^fygo[-_a-zA-Z0-9]{1,32}\z/;
        die "duplicate device $id\n" if $r->{ids}->{$id};
        $r->{ids}->{$id} = $d;
        $r->{fixed}->{$id} = 1 if $i < @{$profile->{devices}};
        die "unknown component $id\n" unless ($type // '') =~ /^(?:root-port|x3130-upstream|xio3130-downstream|asmedia1062|pcie-ahci|qemu-xhci|fnoscheck|it8613e-superio|it5570|gpio|rtc|pm1)\z/;
        die "duplicate $type\n" if $type !~ /^(root-port|x3130-upstream|xio3130-downstream|asmedia1062|pcie-ahci|qemu-xhci|gpio)$/ && $single{$type}++;
        next unless $type eq 'root-port';
        die "PCIe requires Q35\n" if !$q35;
        my $a = $d->{addr} // '';
        my $model = $d->{model} // 'pcie-root-port';
        die "invalid root port $id\n" unless $a =~ /^(?:0?[1-9a-f]|1[0-9a-d])\.[0-7]\z/
            && $model =~ /^(?:pcie-root-port|adl-n-pcie-root-port-1(?:c[01236]|d[0-3]))\z/;
        my $fixed = $r->{fixed}->{$id};
        my $identity = pci_identity($d, $fixed);
        die "PCI identity requires a generic root port\n" if $identity && $model ne 'pcie-root-port';
        my @slots = @{$profile->{pcieSlots} // [4 .. 19]};
        die "address $a is reserved\n" if !$fixed && !grep { sprintf('%x.0', $_) eq $a } @slots;
        die "address $a conflicts with native USB\n" if $profile->{nativeUsb} && $a =~ /^1d\./;
        my ($slot, $fn) = split(/\./, $a);
        my $num = hex($slot);
        if (!$fixed && $used{"$num.$fn"}) {
            my @free = grep { !$used{"$_.0"} } @slots;
            my ($next) = grep { !$preferred{sprintf('%x.0', $_)} } @free;
            $num = $next // $free[0] // die "$id: no free PCIe root address on this board\n";
            $a = sprintf('%x.0', $num);
            $d->{addr} = $a;
        }
        die "occupied PCI address $a\n" if $used{"$num.$fn"}++;
        my $role = $d->{slot} // '';
        die "invalid or duplicate root port role\n" if $role !~ /^(?:nvme(?:[0-9]|1[0-5])|net\d{1,2}|asm\d+|fygo[-_a-zA-Z0-9]{1,32})\z/ || $r->{slots}->{$role};
        my $index = 1 + keys %roots;
        $roots{$id} = $role;
        $r->{slots}->{$role} = [$id, sprintf('00:%02x.%d-%02x:00.0', $num, $fn, $index)];
        my $port = ($num == 28 || $num == 29) ? ($num-28)*8+$fn : 32+$num+($fn*28);
        if (defined($d->{portNumber})) {
            die "only fixed root ports can specify a port number\n" if !$fixed;
            $port = number($d->{portNumber}, 0, 255, 'PCIe port number');
        }
        my $chassis = $custom ? $index : 50 + $index;
        my $multi = $fn ? '' : ',multifunction=on';
        # Reserve one contiguous non-prefetchable window for the switch.
        my $window = grep { $_->{type} eq 'x3130-upstream' && ($_->{bus} // '') eq $id } @all;
        $identity .= ',mem-reserve=32M' if $window;
        push @{$r->{devices}}, "$model,id=$id,bus=pcie.0,addr=$a,port=$port,chassis=$chassis,slot=$chassis$multi$identity";
    }
    # Switch addresses are relative to their parent bus, including device 00.
    my %upstream;
    for my $d (@{$profile->{devices}}) {
        next if $d->{type} ne 'x3130-upstream';
        my ($id, $bus) = @$d{qw(id bus)};
        die "invalid switch parent\n" unless defined($bus) && ($roots{$bus} // '') eq $id
            && !$used{"root.$bus"}++;
        $upstream{$id} = 1;
        push @{$r->{devices}}, "x3130-upstream,id=$id,bus=$bus,addr=0";
    }
    for my $d (@all) {
        next unless $d->{type} =~ /^(?:x3130-upstream|xio3130-downstream)$/;
        die "a switch requires a board preset\n" if !$r->{fixed}->{$d->{id}};
        next if $d->{type} eq 'x3130-upstream';
        my ($id, $bus, $a, $role) = @$d{qw(id bus addr slot)};
        die "invalid switch port\n" unless $upstream{$bus} && $a =~ /^([0-9a-f]|1[0-9a-f])\.0\z/
            && !$used{"switch.$bus.$a"}++;
        my $port = 1 + hex($1);
        die "invalid switch slot\n" if $role !~ /^(?:nvme(?:[0-9]|1[0-5])|asm\d+)\z/ || $r->{slots}->{$role};
        my $index = 1 + keys %roots;
        $roots{$id} = $role;
        $r->{slots}->{$role} = [$id, "$bus-$a"];
        my $identity = pci_identity($d, 1);
        push @{$r->{devices}}, "xio3130-downstream,id=$id,bus=$bus,addr=$a,port=$port,chassis=$index,slot=$index$identity";
    }
    for my $a (keys %used) {
        next unless $a =~ /^\d+\.\d+\z/;
        my ($num,$fn) = split(/\./,$a);
        die "missing PCI function zero at $num\n" if $fn && !$used{"$num.0"};
    }
    for my $d (@all) {
        my ($id, $type) = @$d{qw(id type)};
        my $addr = $d->{addr};
        if ($type eq 'asmedia1062' || $type eq 'pcie-ahci' || $type eq 'qemu-xhci') {
            my $bus = $d->{bus};
            # A board-integrated AHCI function may sit directly on the Q35 root bus.
            if ($type eq 'pcie-ahci' && !defined($bus)) {
                die "PCIe AHCI requires an upstream root port\n" if !$r->{fixed}->{$id} || !$q35;
            }
            my $location;
            if (defined($bus)) {
                die "invalid upstream root port for $id\n"
                    if !defined($roots{$bus}) || ($roots{$bus} ne $id && $roots{$bus} ne $bus)
                    || $used{"root.$bus"}++;
                $location = "bus=$bus,addr=0";
            } elsif ($r->{fixed}->{$id}) {
                die "invalid onboard PCI address\n" unless ($addr // '') =~ /^([0-9a-f]{1,2})\.0\z/;
                my $num = hex($1);
                die "occupied onboard PCI address $addr\n"
                    if !$num || $num >= 30 || $used{"$num.0"}++;
                die "address $addr conflicts with native USB\n" if $profile->{nativeUsb} && $num == 29;
                my $root = $q35 ? 'pcie.0' : 'pci.0';
                $location = "bus=$root,addr=$addr";
            } else {
                my @slots = expansion_slots();
                die "invalid expansion PCI address\n"
                    if !defined($addr) || !grep({ $_ eq $addr } @slots);
                if ($used{"pci4.$addr"}) {
                    my @free = grep { !$used{"pci4.$_"} } @slots;
                    ($addr) = grep { !$pci4_preferred{$_} } @free;
                    $addr //= $free[0] // die "$id: no free PCI expansion address\n";
                    $d->{addr} = $addr;
                }
                $used{"pci4.$addr"} = 1;
                $location = "bus=pci.4,addr=$addr";
                $r->{bridge} = 1;
            }
            my $parameters = '';
            # A chipset can expose Wi-Fi as a sibling PCI function of xHCI.
            # Reserve the internal Bluetooth USB2 port outside the four user ports.
            if (defined(my $slot = $d->{wirelessSlot})) {
                die "wireless slot requires an onboard Q35 xHCI controller\n"
                    if !$q35 || !$r->{fixed}->{$id} || $type ne 'qemu-xhci' || defined($bus);
                die "invalid wireless slot\n" unless ref($slot) eq 'HASH'
                    && ($slot->{id} // '') =~ /^wlan[0-3]\z/ && !$r->{wireless}->{$slot->{id}};
                my $fn = number($slot->{function}, 1, 7, 'wireless PCI function');
                my $port = number($slot->{bluetoothPort}, 5, 15, 'internal Bluetooth port');
                my ($dev) = split(/\./, $addr);
                die "occupied PCI function $dev.$fn\n" if $used{hex($dev) . ".$fn"}++;
                $r->{wireless}->{$slot->{id}} = { addr => "$dev.$fn", bus => "$id.0", port => $port };
                $parameters = ",multifunction=on,p2=$port";
            }
            if ($type eq 'pcie-ahci') {
                die "invalid SATA port list\n" unless ref($d->{ports}) eq 'ARRAY';
                my $count = number(scalar @{$d->{ports}}, 1, 30, 'SATA port count');
                $parameters = ",ports=$count" . pci_identity($d, $r->{fixed}->{$id});
            }
            push @{$r->{devices}}, "$type,id=$id,$location$parameters";
            if ($type eq 'qemu-xhci') {
                die "invalid USB controller ID\n" if $id =~ /\./ || $id eq 'usbdisk-xhci';
                $r->{usb}->{$id} = {};
                next;
            }
            die "ASM1062 requires two SATA slots\n" if $type eq 'asmedia1062'
                && (ref($d->{ports}) ne 'ARRAY' || @{$d->{ports}} != 2);
            for my $p (0 .. $#{$d->{ports}}) {
                my $n = number($d->{ports}->[$p],0,29,"$id SATA port");
                die "SATA $n already assigned\n" if (!$custom && $n < 6) || $r->{ports}->{$n};
                $r->{ports}->{$n} = { controller => $id, port => $p, bus => "$id.$p" };
            }
        } elsif ($type eq 'it5570') {
            die "only one Super I/O is supported\n" if $single{'it8613e-superio'};
            my $sio = number($d->{sio} // 46, 46, 78, 'sio');
            die "invalid IT5570 port\n" unless $sio == 46 || $sio == 78;
            my $mailbox = number($d->{mailbox} // 0, 0, 1, 'mailbox');
            my $cmd = "it5570,id=$id,sio-addr=$sio,mailbox=" . ($mailbox ? 'on' : 'off');
            my $overrides = defined($conf->{superio}) ? unpack_json($conf->{superio}) : {};
            die "invalid EC inputs\n" if ref($overrides) ne 'HASH';
            my $options = { %{$d->{options} // {}}, %$overrides };
            $r->{ids}->{$id} = { %$d, options => $options };
            for my $key (sort keys %$options) {
                my $v = it5570_input($key, $options->{$key});
                $cmd .= ",$key=$v";
            }
            push @{$r->{flags}}, "fygo-sio=$sio";
            push @{$r->{devices}}, $cmd;
            $r->{it5570} = $id;
        } elsif ($type eq 'it8613e-superio') {
            my $sio = number($d->{sio} // 46,46,78,'sio');
            my $hwm = number($d->{hwm} // 656,0x100,0xbf8,'hwm');
            die "invalid Super I/O ports\n" if ($sio != 46 && $sio != 78) || !grep { $_ == $hwm } (0x290,0xa30,0xa40,0xa50);
            my $opts = { %{ $d->{options} // {} } };
            if (defined($conf->{superio})) {
                my $overrides = unpack_json($conf->{superio});
                sensors($overrides);
                $opts = { %$opts, %$overrides };
            }
            sensors($opts, $profile);
            $r->{sensors} = $opts;
            push @{$r->{flags}}, "fygo-sio=$sio","fygo-hwm=$hwm";
            push @{$r->{devices}}, join(',', "it8613e-superio,id=$id,sio-addr=$sio,hwm-addr=$hwm",
                map { "$_=$opts->{$_}" } sort keys %$opts);
            if ($d->{gpioData}) {
                die "invalid GPIO data port\n" unless $r->{fixed}->{$id} && $d->{gpioData} == 0xa04;
                $r->{devices}->[-1] .= ',gpio-addr=2564';
            }
            $r->{superio} = $id;
        } elsif ($type eq 'gpio') {
            # Extra pages are declared only by installed board definitions.
            my $base = number($addr, 0xd0000000, 281474976710655, 'GPIO address');
            die "unreserved GPIO page\n" if ($base < 0xfd000000 || $base > 0xfdffffff)
                && (!$r->{fixed}->{$id} || !grep { $_ == ($base & ~4095) } @{$profile->{mmioPages} // []});
            my $size = number($d->{size},1,4,'GPIO size');
            die "invalid GPIO register alignment\n" if $size == 3 || $base % $size;
            my $page = $base & ~4095;
            for my $byte ($base .. $base + $size - 1) {
                die "overlapping GPIO register\n" if $io{$byte}++;
            }
            $pages{$page} = 1;
            my $width = 2**($size*8)-1;
            my @values = map { number($d->{$_} // ($_ eq 'mask' ? $width : 0),0,$width,$_) } qw(mask write default);
            die "invalid GPIO masks\n" if !($values[0] | $values[1]) || ($values[0] & $values[1]);
            push @{$r->{devices}}, "gpio,id=$id,addr=$base,size=$size,gpio-mask=$values[0],write-mask=$values[1],default=$values[2]";
        } elsif ($type eq 'pm1') {
            die "PM1 requires ACPI\n" if !($conf->{acpi} // 1);
            my $base = number($addr, $r->{fixed}->{$id} ? 0x800 : 0x1000, 0xfffc, 'PM1 address');
            die "unaligned PM1 address\n" if $base % 4;
            push @{$r->{flags}}, "fygo-pm1=$base";
        } elsif ($type eq 'rtc') {
            $r->{rtc} = 1;
        } elsif ($type eq 'fnoscheck') {
            $r->{script} = $d;
        }
    }
    if ($custom && $profile->{tablet} && ($conf->{tablet} // 1)) {
        my $tablet = $profile->{tablet};
        my $bus = $tablet->{bus};
        my $port = number($tablet->{port}, 1, 4, 'tablet port');
        die "invalid tablet controller\n" unless $r->{usb}->{$bus};
        $r->{usb}->{$bus}->{$port} = 'tablet';
        $r->{tablet} = "usb-tablet,id=tablet,bus=$bus.0,port=$port";
    }
    if (my $disk = $r->{script}) {
        my $port = number($disk->{port},1,4,'USB port');
        die "unknown or occupied USB port\n" if !$r->{usb}->{$disk->{bus}} || $r->{usb}->{$disk->{bus}}->{$port};
        $r->{usb}->{$disk->{bus}}->{$port} = 'fnoscheck';
        PVE::QemuServer::ScriptDisk::content($conf->{fnoscheck});
    } elsif (defined($conf->{fnoscheck})) {
        die "fnoscheck requires a script disk\n";
    }
    $r->{usb}->{'usbdisk-xhci'} = {};
    for my $key (sort grep { /^usbdisk\d+$/ && defined($conf->{$_}) } keys %$conf) {
        my ($index) = $key =~ /(\d+)$/;
        my ($location) = $conf->{$key} =~ /(?:^|,)usb-port=([^,]+)/;
        my ($bus, $port) = usb_target({ index => $index, 'usb-port' => $location });
        die "$key: unknown USB port $bus:$port\n"
            if !$r->{usb}->{$bus} || ($bus ne 'usbdisk-xhci' && $port > 4);
        my $owner = $r->{usb}->{$bus}->{$port};
        die "$key: USB port $bus:$port occupied by $owner\n" if $owner;
        $r->{usb}->{$bus}->{$port} = $key;
    }
    die "superio requires IT8613E or IT5570\n" if $conf->{superio} && !$r->{superio} && !$r->{it5570};
    my $i = 0;
    for my $page (sort { $a <=> $b } keys %pages) {
        my $suffix = $i++ || '';
        push @{$r->{flags}}, "fygo-gpio-page$suffix=$page";
    }
    for my $k (grep { /^sata\d+$/ && defined($conf->{$_}) } keys %$conf) {
        my $n = substr($k,4);
        next if !$custom && $n < 6;
        die "$k has no SATA controller\n" if !$r->{ports}->{$n};
        $r->{ports}->{$n}->{drive} = $k;
        $r->{drives}->{$k} = $r->{ports}->{$n};
    }
    if ($custom && $q35) {
        my @free = sort { $a <=> $b } grep { !$r->{ports}->{$_}->{drive} } keys %{$r->{ports}};
        for my $i (0 .. 3) {
            my $key = "ide$i";
            next if !defined($conf->{$key});
            die "board has no free port for $key\n" if !@free;
            my $p = $r->{ports}->{shift @free};
            $p->{drive} = $key;
            $r->{drives}->{$key} = $p;
        }
    }
    my %bound;
    for my $name (keys %{ $profile->{bindings} // {} }) {
        my $b = $profile->{bindings}->{$name};
        my $type = $b->{type} // '';
        die "invalid binding $name\n" unless $name =~ /^[a-z][a-z0-9-]{0,48}$/
            && $type =~ /^(fan|temperature|voltage|button|led|power-restore|rtc|beeper)$/;
        next if $type eq 'beeper' && $b->{device} eq 'speaker';
        next if $type eq 'beeper' && ($b->{space} // '') eq 'apm' && $b->{device} eq 'apm'
            && $b->{offset} >= 64 && $b->{offset} < 127 && $b->{command} <= 255;
        my $d = $r->{ids}->{$b->{device}} or die "missing device for $name\n";
        if (($b->{space} // '') eq 'ec') {
            die "invalid EC binding $name\n" unless $d->{type} eq 'it5570'
                && $type =~ /^(?:button|led|power-restore|fan|voltage)$/;
            if ($type eq 'fan' || $type eq 'voltage') {
                my $chip = PVE::QemuServer::BoardChip::preset($d->{type});
                my $key = $b->{property} // '';
                my $input = $chip->{inputs}->{$key};
                die "invalid EC channel for $name\n" unless $input && $input->{type} eq $type;
                die "duplicate channel for $name\n" if $bound{"$type:$key"}++;
            }
            number($b->{offset}, 0, 65535, $name);
            next;
        }
        my $sensor = $type =~ /^(fan|temperature|voltage)$/;
        my $expected = $sensor || ($b->{space} // '') eq 'sio' ? 'it8613e-superio'
            : $type eq 'rtc' ? 'rtc' : 'gpio';
        die "wrong device for $name\n" if $d->{type} ne $expected;
        if ($sensor) {
            my $chip = PVE::QemuServer::BoardChip::preset($expected);
            my ($lo, $hi) = @{$chip->{sensors}->{$type}}[1,2];
            my $ch = number($b->{channel}, $lo, $hi, $name);
            die "duplicate channel for $name\n" if $bound{"$type:$ch"}++;
        }
        die "invalid button $name\n" if $type eq 'button' && !$d->{mask};
        die "invalid output $name\n" if $expected eq 'gpio' && $type ne 'button' && !$d->{write};
    }
    assign_root_addresses($conf, $r, \%used) if $custom && $q35;
    return $r;
}

sub gpio_command {
    my ($conf, $id, $value, $duration) = @_;
    my $d = resolve($conf)->{ids}->{$id};
    die "unknown GPIO device\n" if !$d || $d->{type} ne 'gpio';
    die "read-only GPIO output\n" if defined($d->{mask}) && !$d->{mask};
    my $args = { id => $id, value => number($value, 0, 2**($d->{size} * 8) - 1, 'GPIO value') };
    $args->{duration} = number($duration, 1, 0xffffffff, 'duration') if defined($duration);
    return $args;
}

# Apply only the changed sensor properties. A topology change must wait for
# cold boot, and a failed QMP write must not leave earlier edits in effect.
sub live_sensors {
    my ($conf, $value, $qmp) = @_;
    my $pending = $conf->{pending} // {};
    die "skip\n" if exists($pending->{machine}) || exists($pending->{components})
        || ($pending->{delete} // '') =~ /(?:^|,)(?:components|machine)(?:,|$)/;
    my $r = resolve($conf);
    my $id = $r->{superio} or die "skip\n";
    my $old = $conf->{superio} ? unpack_json($conf->{superio}) : {};
    my $new = $value ? unpack_json($value) : {};
    sensors($new, $r->{profile});
    my $defaults = $r->{ids}->{$id}->{options} // {};
    my %changes;
    for my $key (keys %{ { %$old, %$new } }) {
        my $before = $old->{$key} // $defaults->{$key};
        my $after = $new->{$key} // $defaults->{$key};
        next if defined($before) && defined($after) && $before == $after;
        die "skip\n" if $key eq 'pme-f4-default';
        $changes{$key} = $after;
    }
    my $path = "/machine/peripheral/$id";
    my %snapshot;
    my $props;
    my @applied;
    for my $key (sort keys %changes) {
        if (!defined($changes{$key})) {
            $props //= $qmp->('device-list-properties', typename => 'it8613e-superio');
            my ($prop) = grep { $_->{name} eq $key } @$props;
            die "skip\n" unless $prop && defined($prop->{'default-value'});
            $changes{$key} = $prop->{'default-value'};
        }
        $snapshot{$key} = $qmp->('qom-get', path => $path, property => $key);
    }
    my $set = sub {
        my ($key, $val) = @_;
        $qmp->('qom-set', path => $path, property => $key, value => int($val));
    };
    eval {
        for my $key (sort keys %changes) {
            $set->($key, $changes{$key});
            push @applied, $key;
        }
    };
    if (my $err = $@) {
        for my $key (reverse @applied) {
            eval { $set->($key, $snapshot{$key}) };
            warn "cannot restore $key: $@" if $@;
        }
        die $err;
    }
}

sub append_devices {
    my ($r, $vmid, $devices, $flags) = @_;
    push @$flags, @{$r->{flags}};
    push @$devices, '-global', 'mc146818rtc.alarm-day-at-reg-d=on' if $r->{rtc};
    push @$devices, '-global', 'ICH9-LPC.acpi-pci-hotplug-with-bridge-support=off' if $r->{custom} && $r->{profile}->{base} eq 'q35';
    for my $device (@{$r->{devices}}) {
        push @$devices, '-device', $device;
    }
    if (my $disk = $r->{script}) {
        push @$devices, PVE::QemuServer::ScriptDisk::devices($vmid, $disk->{bus}, $disk->{port});
    }
}

1;
