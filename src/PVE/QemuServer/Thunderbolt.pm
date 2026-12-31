package PVE::QemuServer::Thunderbolt;

use strict;
use PVE::QemuServer::DiskHealth;
use warnings;

use JSON ();
use File::Temp ();
use MIME::Base64 ();
use URI::Escape qw(uri_unescape);

use PVE::AbstractConfig;
use PVE::JSONSchema qw(parse_property_string);
use PVE::QemuServer::Helpers;
use PVE::QemuServer::Machine;
use PVE::SysFSTools ();
use PVE::Tools;

our $MAX_HOSTS = 2;
our $MAX_DOCKS = 4;
our $DOWNSTREAM_PORTS = 3;

my %pcie_switch_model = (
    'tb3-alpine-ridge' => 'usb4-tb3',
    'tb3-titan-ridge' => 'usb4-tr',
);

# PCI identities of the two tunnel root ports, independent of the NHI.
# Generic USB4 inherits the native QEMU PCIe root port identity.
# Discrete Alpine/Titan Ridge switches already supply their own identities.
my %tunnel_ids = (
    'intel-adl' => [qw(0x8086 0x466e 0x463f)],
    'asm4242' => [qw(0x1b21 0x2423 0x2423)],
    'amd' => [qw(0x1022 0x14cd 0x14cd)],
    'tb3-ice-lake' => [qw(0x8086 0x8a1d 0x8a1f)],
);

my %link_modes = (gen3x2 => 0, gen2x2 => 1, gen3x1 => 2, gen2x1 => 3);

sub display_port {
    my ($conf) = @_;
    my $selected;
    for my $id (qw(thunderbolt0 thunderbolt1)) {
        next if !defined($conf->{$id});
        next if $conf->{$id} !~ /(?:^|,)display-port=0*[12](?:,|$)/;
        die "Only one Thunderbolt secondary display is available\n" if $selected;
        $selected = $id;
    }
    return $selected;
}

sub display_frame {
    my ($conf, $qmp) = @_;
    my $host = display_port($conf) or die "No Thunderbolt display configured\n";
    my $state = JSON::decode_json($qmp->('qom-get', path => "/machine/peripheral/$host",
        property => 'link-state'));
    die "Thunderbolt display is disconnected\n" if !$state->{display};
    my $file = File::Temp->new(DIR => '/run/qemu-server', SUFFIX => '.png');
    $qmp->('screendump', device => 'vga', head => 1, format => 'png', filename => $file->filename);
    local $/;
    my $data = <$file>;
    die "Missing Thunderbolt display image\n" if !$data;
    return { png => MIME::Base64::encode_base64($data, '') };
}

sub fault {
    my ($conf, $param, $qmp, $write) = @_;
    my $host = $param->{host};
    die "Thunderbolt controller not configured\n"
        if !$host || $host !~ /^thunderbolt[01]$/ || !$conf->{$host};
    my $path = "/machine/peripheral/$host";
    if (!$write) {
        my $rule = $qmp->('qom-get', path => $path, property => 'x-reply-faults');
        my $state = $qmp->('qom-get', path => $path, property => 'x-reply-fault-state');
        my %counts = $state =~ /\b(dropped|delayed|pending|router|interface)[=:](\d+)/g;
        my ($matched, $fired) = $state =~ /\brule0=(\d+)\/(\d+)/;
        return { rule => $rule, matched => int($matched // 0), fired => int($fired // 0),
            map { $_ => int($counts{$_}) } keys %counts };
    }
    my ($action, $delay) = $param->@{qw(action delay)};
    die "Delay is only valid for a delayed reply\n" if defined($delay) && $action ne 'delay';
    my %rules = (drop => 'act=drop', clear => '');
    if ($action eq 'delay') {
        die "Expected a delay of 1 to 60000 ms\n"
            if !defined($delay) || $delay !~ /\A[0-9]+\z/ || $delay < 1 || $delay > 60000;
        $rules{delay} = "act=delay delay=$delay";
    }
    if ($action eq 'router' || $action eq 'interface') {
        $qmp->('qom-set', path => $path, property => 'x-host-reset', value => $action);
    } elsif (exists($rules{$action})) {
        $qmp->('qom-set', path => $path, property => 'x-reply-faults', value => $rules{$action});
    } else {
        die "Unknown Thunderbolt fault action\n";
    }
    return undef;
}

sub runtime {
    my ($conf, $param, $qmp, $write) = @_;
    my $result = {};
    for my $host (sort grep { /^thunderbolt[01]$/ } keys %$conf) {
        next if $write && $param->{host} ne $host;
        my $path = "/machine/peripheral/$host";
        if ($write) {
            my $mode = $param->{mode};
            my $value = $link_modes{$mode} // $mode;
            $qmp->('qom-set', path => $path, property => 'link-control',
                value => "$param->{port}:$value");
            return undef;
        }
        my $state = JSON::decode_json($qmp->('qom-get', path => $path, property => 'link-state'));
        my $events = $state->{events} // [];
        $state->{oldest} = @$events ? $events->[0]->{seq} : 0;
        $state->{latest} = @$events ? $events->[-1]->{seq} : 0;
        $state->{events} = [grep { $_->{seq} > ($param->{after} // 0) } @$events];
        splice($state->{events}->@*, $param->{limit}) if $param->{limit}
            && $state->{events}->@* > $param->{limit};
        $result->{$host} = $state;
    }
    die "Thunderbolt controller not configured\n" if $write;
    return $result;
}

my $uuid = '[a-fA-F0-9]{8}(?:-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12}';
my $host_format = {
    authorization => {
        type => 'string', optional => 1, enum => [qw(default user acl)],
        description => 'Default firmware behavior, manual approval, or preboot ACL.',
    },
    'boot-acl' => {
        type => 'string', optional => 1, pattern => "^$uuid(?:;$uuid){0,15}\$",
        format_description => 'uuid-list',
        description => 'Up to 16 device UUIDs separated by semicolons.',
    },
    'display-mode' => {
        type => 'string', optional => 1,
        enum => [qw(1920x1080 1280x720 1024x768 1280x1024 1600x900 1080x1920)],
        description => 'Preferred resolution of the secondary VirtIO-GPU monitor.',
    },
    'display-port' => {
        type => 'integer', minimum => 1, maximum => 2, optional => 1,
        description => 'Port for a secondary VirtIO-GPU monitor.',
    },
    (map { ("port$_" => {
        type => 'string', optional => 1, enum => [qw(gen3x2 gen2x2 gen3x1 gen2x1)],
        description => "Initial link capabilities of Thunderbolt port $_.",
    }) } 1 .. 2),
    model => {
        type => 'string',
        enum =>
            [qw(usb4-generic intel-adl asm4242 amd tb3-alpine-ridge tb3-titan-ridge tb3-ice-lake)],
        default_key => 1,
        description => 'Emulated Thunderbolt or USB4 host controller model.',
    },
};
my $dock_format = {
    'nic-bridge' => PVE::JSONSchema::get_standard_option('pve-bridge-id', { optional => 1 }),
    'nic-mac' => PVE::JSONSchema::get_standard_option('mac-addr', { optional => 1 }),
    'nic-tag' => { type => 'integer', optional => 1, minimum => 1, maximum => 4094,
        description => 'VLAN tag on the dock network interface.' },
    'nic-rate' => { type => 'number', optional => 1, minimum => 0,
        description => 'Dock network rate limit in MiB/s.' },
    'nic-link-down' => { type => 'boolean', optional => 1, default => 0,
        description => 'Disconnect only the built-in Ethernet cable.' },
    host => {
        type => 'string',
        pattern => '^thunderbolt[01]$',
        format_description => 'controller',
        description => 'Thunderbolt host controller to connect the dock to.',
        optional => 1,
    },
    parent => {
        type => 'string',
        pattern => '^tbdock[0-3]$',
        format_description => 'dock',
        description => 'Parent dock to connect the dock to.',
        optional => 1,
    },
    port => {
        type => 'integer',
        minimum => 1,
        maximum => $DOWNSTREAM_PORTS,
        description => 'Port on the parent dock or controller.',
        optional => 1,
    },
    disconnected => {
        type => 'boolean',
        description => 'Disconnect the dock while keeping its configured upstream port.',
        optional => 1,
        default => 0,
    },
};

my $peer_format = {
    'link-id' => {
        type => 'string',
        optional => 1,
        pattern => '^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$',
        format_description => 'uuid',
        description => 'Shared cable ID.',
    },
    unpaired => { type => 'boolean', optional => 1, description => 'Reserve this port without a peer.' },
    host => { $dock_format->{host}->%*, optional => 0, description => 'Local controller.' },
    port => { $dock_format->{port}->%*, optional => 0, maximum => 2, description => 'Local port.' },
    bridge => PVE::JSONSchema::get_standard_option('pve-bridge-id', { optional => 1 }),
    vmid => { optional => 1, type => 'integer', minimum => 100, maximum => 999999999, description => 'Peer VM ID.' },
    'remote-host' => { $dock_format->{host}->%*, optional => 1, description => 'Peer controller.' },
    'remote-port' => { $dock_format->{port}->%*, optional => 1, maximum => 2, description => 'Peer port.' },
    disconnected => { type => 'boolean', optional => 1, default => 0,
        description => 'Disconnect this cable while reserving the local port.' },
};

our $UNBOUND_DOCK = 'disconnected=1';

sub parse_dock {
    my ($value) = @_;
    return parse_property_string($dock_format, $value);
}

sub unbind_deleted_controllers {
    my ($conf, $changes, $deletions) = @_;
    my $pending = $conf->{pending} // {};
    my $pending_delete = PVE::AbstractConfig->parse_pending_delete($pending->{delete});
    my %deleted = map { $_ => 1 } @$deletions;
    return {} if !grep { /^thunderbolt[01]$/ } @$deletions;

    my %unbound;
    for my $id (map { "tbdock$_" } 0 .. $MAX_DOCKS - 1) {
        next if $deleted{$id} || $pending_delete->{$id} || exists($changes->{$id});
        my $value = $pending->{$id} // $conf->{$id} // next;
        my $dock = parse_property_string($dock_format, $value);
        if ($dock->{host} && $deleted{ $dock->{host} }) {
            $unbound{$id} = join(',', $UNBOUND_DOCK, grep { /^nic-/ } split(/,/, $value));
        }
    }
    return \%unbound;
}

sub config_descriptions {
    return (
        (
            map { (
                "tbpeer$_" => {
                    type => 'string',
                    format => $peer_format,
                    optional => 1,
                    description => 'Thunderbolt network cable endpoint on this node.',
                },
            ) } 0 .. 3
        ),
        (
            map { (
                "thunderbolt$_" => {
                    type => 'string',
                    format => $host_format,
                    optional => 1,
                    description => 'Virtual Thunderbolt or USB4 controller.',
                },
            ) } 0 .. $MAX_HOSTS - 1
        ),
        (
            map { (
                "tbdock$_" => {
                    type => 'string',
                    format => $dock_format,
                    optional => 1,
                    description => 'Virtual Thunderbolt dock.',
                },
            ) } 0 .. $MAX_DOCKS - 1
        ),
    );
}

# Look ahead without reserving devices or creating MDev instances. A locally
# usable choice can consume the only DMA group available to a later mapping.
sub pci_mapping_fits {
    my ($pending, $used, $groups, $dry_run, $budget) = @_;
    return 1 if !@$pending;
    my ($device, @rest) = @$pending;
    my $bus = $device->{'tb-dock'} // 'mainboard';
    for my $alternative ($device->{ids}->@*) {
        # Bound speculative search. The ordinary reservation and final group
        # checks still apply if the remaining choices are too large to explore.
        return 1 if --$$budget < 0;
        next if $device->{'tb-dock'} && @$alternative > 8;
        my %next_used = %$used;
        next if grep { $next_used{ $_->{id} }++ } @$alternative;
        my @ids = map { $_->{iommugroup} // -1 } @$alternative;
        next if $device->{'tb-dock'} && !$dry_run && grep { $_ < 0 } @ids;
        next if grep { defined($groups->{$_}) && $groups->{$_} ne $bus } @ids;
        my %next_groups = %$groups;
        $next_groups{$_} = $bus for grep { $_ >= 0 } @ids;
        return 1 if pci_mapping_fits(\@rest, \%next_used, \%next_groups, $dry_run, $budget);
    }
    return 0;
}

# Check raw assignments on the node handling the write. Mappings are alternatives
# resolved at start. Do not reserve an MDev parent as an exclusive PCI function.
sub validate_pci_changes {
    my ($conf, $changes) = @_;
    return if !grep { /^hostpci\d+$/ } keys %$changes;

    my @ids = sort grep { /^hostpci\d+$/ && defined($conf->{$_}) } keys %$conf;
    return if !grep { $conf->{$_} =~ /(?:^|,)tb-dock=/ } @ids;

    my $used = {};
    my %groups;
    for my $id (@ids) {
        my $pci = parse_property_string('pve-qm-hostpci', $conf->{$id});
        my $dock = $pci->{'tb-dock'};
        my $host = $pci->{host};
        my $changed = exists($changes->{$id});
        if ($dock && $changed) {
            die "$id: specify either host or mapping\n"
                if defined($host) == defined($pci->{mapping});
        }
        next if !defined($host);

        my @addresses = split(/;/, $host);
        my $count = scalar(@addresses);
        for my $addr (@addresses) {
            $addr =~ s/^(?=[a-f0-9]{2}:)/0000:/;
            my ($slot, $function) = split(/\./, $addr);
            my $expand = $dock && $changed && !defined($function) && ($count > 1 || $pci->{mdev});
            my $devices =
                $expand || (@ids > 1 && !$pci->{mdev}) ? PVE::SysFSTools::lspci($addr) : [];
            $count += scalar(@$devices) - 1 if $expand && @$devices;
            next if $pci->{mdev};

            for my $other (@{ $used->{$slot} // [] }) {
                next if !$dock && !$other->{dock};
                next if !$changed && !$other->{changed};
                next if defined($function) && defined($other->{fn}) && $function ne $other->{fn};
                die "$id: PCI address '$addr' overlaps with $other->{id}\n";
            }
            push $used->{$slot}->@*,
                { id => $id, fn => $function, dock => $dock, changed => $changed };

            # Each dock has a separate DMA address space. Missing host devices
            # and mapped alternatives are checked again on the startup node.
            my $bus = $dock // 'mainboard';
            for my $device (@$devices) {
                my $group = $device->{iommugroup} // -1;
                next if $group < 0;
                for my $other (keys %{ $groups{$group} // {} }) {
                    next if $bus eq $other || (!$changed && !$groups{$group}->{$other});
                    die "$id: IOMMU group $group cannot span $other and $bus\n";
                }
                $groups{$group}->{$bus} ||= $changed;
            }
        }
        next if !$dock || !$changed;
        die "$id: MDev requires a single PCI function\n" if $pci->{mdev} && $count > 1;
        die "$id: Thunderbolt passthrough supports up to eight functions\n" if $count > 8;
    }
}

sub topology {
    my ($conf, $drives) = @_;
    if (display_port($conf)) {
        my $vga = PVE::QemuServer::parse_vga($conf->{vga});
        die "Thunderbolt display requires VirtIO-GPU\n"
            if ($vga->{type} // '') !~ /^virtio(?:-gl|-gpu(?:-gl)?-pci)?$/;
    }
    my ($hosts, $docks, $ports, $peers) = ({}, {}, {}, {});
    for my $id (sort keys %$conf) {
        next if !defined($conf->{$id});
        if ($id =~ /^thunderbolt[01]$/) {
            $hosts->{$id} = parse_property_string($host_format, $conf->{$id});
            my $ctrl = $hosts->{$id};
            die "$id: display-mode requires display-port\n"
                if $ctrl->{'display-mode'} && !$ctrl->{'display-port'};
            my $auth = $ctrl->{authorization} // 'default';
            die "$id: Ice Lake requires firmware-managed approval\n"
                if $auth ne 'default' && $ctrl->{model} eq 'tb3-ice-lake';
            die "$id: boot ACL requires Alpine Ridge or Titan Ridge and a UUID list\n"
                if $auth eq 'acl' && (!$ctrl->{'boot-acl'} || $ctrl->{model} !~ /^tb3-/);
            die "$id: boot ACL requires ACL authorization\n"
                if $auth ne 'acl' && defined($ctrl->{'boot-acl'});
            die "$id: Alpine Ridge has only port 1\n"
                if $hosts->{$id}->{model} eq 'tb3-alpine-ridge'
                && (defined($hosts->{$id}->{port2}) || ($hosts->{$id}->{'display-port'} // 0) == 2);
        } elsif ($id =~ /^tbdock[0-3]$/) {
            $docks->{$id} = parse_property_string($dock_format, $conf->{$id});
        } elsif ($id =~ /^tbpeer[0-3]$/) {
            $peers->{$id} = parse_peer($conf->{$id});
        }
    }
    if (keys %$hosts || keys %$docks) {
        die "Thunderbolt requires an x86_64 Q35 or compatible custom machine\n"
            if PVE::QemuServer::Helpers::get_vm_arch($conf) ne 'x86_64'
            || !PVE::QemuServer::Machine::machine_type_is_q35($conf);
    }
    my @ordered;
    my %visiting;
    my %child_docks;
    my $resolve;
    $resolve = sub {
        my ($id) = @_;
        my $dock = $docks->{$id};
        return $dock->{root} if exists($dock->{root});
        die "$id: dock Ethernet options require a bridge\n"
            if !$dock->{'nic-bridge'} && ($dock->{'nic-tag'} || $dock->{'nic-rate'} || $dock->{'nic-link-down'});
        die "$id: Thunderbolt docks cannot form a cycle\n" if $visiting{$id};
        local $visiting{$id} = 1;
        my ($host, $parent, $port) = $dock->@{qw(host parent port)};
        die "$id: specify only one Thunderbolt controller or parent dock\n" if $host && $parent;
        if (!$host && !$parent) {
            die "$id: a dock without an upstream device must be disconnected and have no port\n"
                if !$dock->{disconnected} || defined($port);
            $dock->{root} = undef;
            push @ordered, $id;
            return;
        }
        die "$id: an upstream port is required\n" if !defined($port);
        if ($parent) {
            die "$id: Thunderbolt dock '$parent' does not exist\n" if !$docks->{$parent};
            $dock->{root} = $resolve->($parent);
            # The current QEMU switch model shares its PCI slot numbering
            # across branches of a tunnel. Keep the supported cascade linear
            # and use one downstream switch per root dock.
            die "$id: only one level of Thunderbolt dock cascading is supported\n"
                if $docks->{$parent}->{parent};
            die "$id: Thunderbolt dock '$parent' already has a chained dock\n"
                if $child_docks{$parent}++;
        } else {
            die "$id: Thunderbolt controller '$host' does not exist\n" if !$hosts->{$host};
            die "$id: Alpine Ridge has only port 1\n"
                if $port > 1 && $hosts->{$host}->{model} eq 'tb3-alpine-ridge';
            die "$id: Thunderbolt controller '$host' has only two ports\n" if $port > 2;
            $dock->{root} = $host;
        }
        my $upstream = $parent // $host;
        die "$id: Thunderbolt device '$upstream' port $port already has a dock\n"
            if $ports->{$upstream}->{$port}++;
        my $model = $dock->{root} ? $hosts->{ $dock->{root} }->{model} : undef;
        $dock->{active} = $model && (!$parent || $model !~ /^tb3-/);
        $dock->{downstream_ports} = $model && $model !~ /^tb3-/ ? $DOWNSTREAM_PORTS : 0;
        push @ordered, $id;
        return $dock->{root};
    };
    eval { $resolve->($_) for sort keys %$docks };
    my $err = $@;
    undef $resolve;
    die $err if $err;

    for my $id (sort keys %$peers) {
        my ($host, $port) = $peers->{$id}->@{qw(host port)};
        die "$id: missing Thunderbolt controller '$host'\n" if !$hosts->{$host};
        die "$id: Alpine Ridge has only port 1\n"
            if $port > 1 && $hosts->{$host}->{model} eq 'tb3-alpine-ridge';
        die "$id: Thunderbolt port $host/$port is already occupied\n"
            if $ports->{$host}->{$port}++;
    }

    # Parse only the config here. Resource mappings are resolved once,
    # by PCI::choose_hostpci_devices on the node starting the VM.
    for my $id (sort grep { /^hostpci\d+$/ && defined($conf->{$_}) } keys %$conf) {
        my $pci = parse_property_string('pve-qm-hostpci', $conf->{$id});
        my ($dock_id, $slot) = $pci->@{qw(tb-dock tb-slot)};
        next if !$dock_id && !defined($slot);
        die "$id: specify both tb-dock and tb-slot\n" if !$dock_id || !defined($slot);
        my $dock = $docks->{$dock_id} or die "$id: missing Thunderbolt dock '$dock_id'\n";
        die "$id: Thunderbolt passthrough requires pcie=1\n" if !$pci->{pcie};
        die "$id: Thunderbolt does not support guest vIOMMU\n"
            if ($conf->{machine} // '') =~ /(?:^|,)viommu=/;
        for my $key (qw(legacy-igd x-vga display ramfb)) {
            die "$id: Thunderbolt passthrough does not support $key\n" if $pci->{$key};
        }
        die "$id: $dock_id PCIe slot $slot already in use\n" if $dock->{cards}->{$slot};
        $dock->{cards}->{$slot} = $id;
        my $outer = $dock->{parent} ? $docks->{$dock->{parent}} : $dock;
        $outer->{card_branch} = 1;
        $outer->{chained_card} = 1 if $dock->{parent};
        $outer->{needs_window} = 1 if $dock->{parent} || $outer->{disconnected};
    }

    for my $id (sort keys %$drives) {
        my $drive = $drives->{$id};
        my $dock_id = $drive->{'nvme-dock'} // next;
        my $dock = $docks->{$dock_id}
            or die "$id: Thunderbolt dock '$dock_id' does not exist\n";
        if (my $port = $drive->{'nvme-dock-port'}) {
            die "$id: Thunderbolt dock '$dock_id' port $port is already in use\n"
                if $ports->{$dock_id}->{$port}++;
            $dock->{disks}->{$port} = {
                id => $id,
                serial => $drive->{serial},
                nvme_properties => nvme_properties($drive),
                disconnected => $drive->{disconnected},
            };
            next;
        }
        die "$id: Thunderbolt dock '$dock_id' already has an NVMe disk\n" if $dock->{drive_id};
        $dock->{drive_id} = $id;
        $dock->{drive_disconnected} = $drive->{disconnected};
        $dock->{serial} = uri_unescape($drive->{serial} // $id);
        $dock->{nvme_properties} = nvme_properties($drive);
    }
    for my $dock (values %$docks) {
        next if !$dock->{active} || $dock->{downstream_ports} || $dock->{drive_id};
        # The TB3 firmware CM exposes one NVMe per dock. Preserve configured port numbers
        # for a later USB4 switch, using the first configured port as the built-in disk.
        my ($port) = sort { $a <=> $b } keys %{ $dock->{disks} // {} };
        if (defined($port)) {
            my $drive = $dock->{disks}->{$port};
            $dock->{drive_id} = $drive->{id};
            $dock->{drive_disconnected} = $drive->{disconnected};
            $dock->{serial} = uri_unescape($drive->{serial} // $drive->{id});
            $dock->{nvme_properties} = $drive->{nvme_properties};
        }
    }
    return ($hosts, $docks, \@ordered, $peers);
}

sub parse_peer {
    my ($value) = @_;
    my $peer = parse_property_string($peer_format, $value);
    my $fields = grep { defined($peer->{$_}) } qw(vmid remote-host remote-port);
    if ($peer->{unpaired}) {
        die "Unpaired Thunderbolt ports must be disconnected and have no target\n"
            if !$peer->{disconnected} || $fields || $peer->{bridge} || $peer->{'link-id'};
        return $peer;
    }
    die "Cannot set a cable ID for a host bridge\n" if $peer->{bridge} && $peer->{'link-id'};
    die "select a bridge or a complete remote Thunderbolt endpoint\n"
        if defined($peer->{bridge}) ? $fields : $fields != 3;
    return $peer;
}

sub peer_spec {
    my ($vmid, $id, $value) = @_;
    my $peer = parse_peer($value);
    return if $peer->{unpaired};
    my ($host, $port, $remote, $other, $target) =
        $peer->@{qw(host port vmid remote-host remote-port)};
    if (defined($peer->{bridge})) {
        return if $peer->{disconnected};
        die "invalid Thunderbolt network endpoint\n" if $id !~ /^tbpeer([0-3])$/;
        # Ordinary NICs occupy tap<vmid>i0 through i31.
        my $iface = "tap${vmid}i9$1";
        my $dir = '/usr/libexec/qemu-server';
        return {
            netdev => "type=tap,id=tbnet-$id,ifname=$iface,script=$dir/pve-bridge,downscript=$dir/pve-bridgedown",
            device => "usb4-peer,id=$id,bus=$host.0,port=$port,netdev=tbnet-$id",
        };
    }
    die "$id: cannot connect a Thunderbolt cable to the same VM\n" if $vmid == $remote;
    return if $peer->{disconnected};
    my $server = $vmid < $remote;
    my ($a, $b) = ("$vmid-$host-$port", "$remote-$other-$target");
    ($a, $b) = ($b, $a) if !$server;
    return {
        server => $server,
        path => "/run/qemu-server/tb-$a-$b.sock",
        device => "usb4-peer,id=$id,bus=$host.0,port=$port,chardev=char-$id",
    };
}

sub peer_devices {
    my ($vmid, $conf, $peers) = @_;
    my @args;
    for my $id (sort keys %$peers) {
        my $spec = peer_spec($vmid, $id, $conf->{$id}) or next;
        if ($spec->{netdev}) {
            push @args, '-netdev', $spec->{netdev}, '-device', $spec->{device};
            next;
        }
        my $mode = $spec->{server} ? 'server=on,wait=off' : 'reconnect-ms=1000';
        push @args, '-chardev', "socket,id=char-$id,path=$spec->{path},$mode",
            '-device', $spec->{device};
    }
    return @args;
}

# These settings belong to the NVMe endpoint, not the USB4 router.
my @nvme_options = qw(model firmware-version use-intel-id);

sub nvme_options {
    return ('health', @nvme_options);
}

sub nvme_properties {
    my ($drive) = @_;
    my %properties;
    $properties{'storage-health'} = PVE::QemuServer::DiskHealth::spec($drive)
        if $drive->{health};
    for my $opt (@nvme_options) {
        next if !defined($drive->{$opt});
        $properties{"nvme-$opt"} = $opt eq 'use-intel-id'
            ? ($drive->{$opt} ? 'on' : 'off')
            : (uri_unescape($drive->{$opt}) =~ s/,/,,/gr);
    }
    return \%properties;
}

my sub print_nvme_properties {
    my ($properties) = @_;
    return join('', map { ",$_=$properties->{$_}" } sort keys %$properties);
}

sub dock_device {
    my ($id, $dock, $nvme_hotplug, $pci_devices, $vmid) = @_;
    my $spec = "usb4-device,id=$id,bus=$dock->{root}.0,port=$dock->{port},dock=on"
        . ",downstream-ports=$dock->{downstream_ports}";
    $spec .= ",parent=$dock->{parent}" if $dock->{parent};
    $spec .= ',x-cable=off' if $dock->{disconnected};
    if ($dock->{'nic-bridge'}) {
        $spec .= ",nic-netdev=net-$id";
        $spec .= ',nic-link-down=on' if $dock->{'nic-link-down'};
    }
    my $mac = $dock->{'nic-mac'};
    if (!$mac && $vmid && $dock->{'nic-bridge'} && $id =~ /^tbdock([0-3])$/) {
        $mac = sprintf('02:%02X:%02X:%02X:%02X:%02X', $1, unpack('C4', pack('N', $vmid)));
    }
    $spec .= ",nic-mac=$mac" if $mac;
    my $serial = ($dock->{serial} // $id) =~ s/,/,,/gr;
    $spec .= ",serial=$serial";
    for my $slot (sort keys %{ $dock->{cards} // {} }) {
        my $card = $dock->{cards}->{$slot};
        my $functions = $pci_devices->{$card}->{dock_functions}
            or die "$card: missing resolved PCIe functions for $id\n";
        my $json = JSON->new->ascii->canonical->encode($functions);
        $json =~ s/,/,,/g;
        $spec .= ",x-pcie-slot$slot=$json";
    }
    if (my $disk = $dock->{drive_id}) {
        $spec .= print_nvme_properties($dock->{nvme_properties} // {});
        if ($nvme_hotplug) {
            $spec .= ",drive=drive-$disk,x-dock-nvme-hotplug=on";
            $spec .= ',x-nvme-disconnected=on' if $dock->{drive_disconnected};
        } elsif (!$dock->{drive_disconnected}) {
            $spec .= ",drive=drive-$disk";
        }
    }
    return $spec;
}

sub disk_device {
    my ($id, $dock_id, $host, $port, $serial, $properties) = @_;
    $serial = uri_unescape($serial // $id) =~ s/,/,,/gr;
    return "usb4-device,id=tb-$id,bus=$host.0,parent=$dock_id,port=$port,drive=drive-$id"
        . ",serial=$serial"
        . print_nvme_properties($properties);
}

my sub discrete_controller_switch {
    my ($host, $index, $type, $ports, $reserve, $card_ports, $addr) = @_;
    my $root = "$host-root";
    my $switch = "$host-switch";
    # Keep these chassis IDs outside the range used by the standalone tunnel root ports.
    my $chassis = 235 + 5 * $index;
    my @devices = (
        "usb4-tunnel-port,id=$root,bus=pcie.0,addr=$addr,chassis=$chassis"
            . ",$reserve,usb4-dvsec=off",
        "$type-usp,id=$switch,bus=$root,addr=0",
        # Both functions are soldered onto the switch. Native hotplug here
        # makes Linux remove the NHI while resuming the external tunnels.
        "$type-dsp,id=$host-nhi,bus=$switch,addr=0,chassis=" . ($chassis + 1) . ',slot=0,hotplug=off',
        "$type-dsp,id=$host-xhci-port,bus=$switch,addr=2,chassis="
            . ($chassis + 2) . ',slot=2,hotplug=off',
        "$type-xhci,id=$host-xhci,bus=$host-xhci-port,addr=0",
    );
    for my $port (1 .. $ports) {
        my $slot = $port == 1 ? 1 : 4;
        push @devices,
            "$type-tunnel-dsp,id=$host-port$port,bus=$switch,addr=$slot,chassis="
            . ($chassis + 2 + $port)
            . ",slot=$slot,usb4-port=$port"
            . ($card_ports->{$port} ? ',x-reserve-for-card=on' : '');
    }
    return map { ('-device', $_) } @devices;
}

sub devices {
    my ($hosts, $docks, $order, $binary, $dry_run, $vmid, $pci_devices, $root_address) = @_;
    return () if !keys %$hosts;
    my @active_docks = grep { $_->{active} } values %$docks;
    my $can_reserve_dock = $dry_run;
    my $nvme_hotplug = $dry_run;
    if (!$dry_run) {
        my %devices;
        eval {
            PVE::Tools::run_command(
                [$binary, '-device', 'help'],
                timeout => 10,
                outfunc => sub {
                    $devices{$1} = 1 if $_[0] =~ /^name "([^"]+)"/;
                },
            );
        };
        die "Could not query the QEMU device list ($binary): $@" if $@;
        my %required = map { $_ => 1 } qw(usb4-host usb4-device usb4-tunnel-port);
        $required{'vfio-pci'} = 1 if grep { $_->{cards} } @active_docks;
        for my $host (values %$hosts) {
            my $type = $pcie_switch_model{ $host->{model} } or next;
            $required{"$type-$_"} = 1 for qw(usp dsp tunnel-dsp xhci);
        }
        my @missing = grep { !$devices{$_} } sort keys %required;
        die "Thunderbolt requires a QEMU build with USB4 emulation ($binary is missing: "
            . join(', ', @missing) . ")\n"
            if @missing;

        eval {
            PVE::Tools::run_command(
                [$binary, '-device', 'usb4-tunnel-dsp,help'],
                timeout => 10,
                outfunc => sub { $can_reserve_dock = 1 if $_[0] =~ /^\s*x-reserve-for-dock=</ },
                errfunc => sub { },
            );
        };
        die "Chained Thunderbolt docks require a QEMU build with downstream resource reservation\n"
            if !$can_reserve_dock && grep { $_->{parent} } @active_docks;
        my %nvme_properties;
        for my $dock (@active_docks) {
            for my $slot (keys %{ $dock->{cards} // {} }) {
                $nvme_properties{"x-pcie-slot$slot"} = 1;
            }
            $nvme_properties{$_} = 1 for keys %{ $dock->{nvme_properties} // {} };
            next if !$dock->{downstream_ports};
            for my $disk (values %{ $dock->{disks} // {} }) {
                next if $disk->{disconnected};
                $nvme_properties{$_} = 1 for keys %{ $disk->{nvme_properties} };
            }
        }
        if (keys(%nvme_properties) || grep { $_->{drive_id} || $_->{disconnected} } @active_docks) {
            my %properties;
            eval {
                PVE::Tools::run_command(
                    [$binary, '-device', 'usb4-device,help'],
                    timeout => 10,
                    outfunc => sub { $properties{$1} = 1 if $_[0] =~ /^\s*((?:x|nvme|storage)-[\w-]+)=</ },
                    errfunc => sub { },
                );
            };
            %properties = () if $@;
            my @missing = grep { !$properties{$_} } sort keys %nvme_properties;
            die "Thunderbolt device settings require QEMU support for usb4-device: "
                . join(', ', @missing) . "\n" if @missing;
            $nvme_hotplug = $properties{'x-dock-nvme-hotplug'};
            die "Disconnected Thunderbolt docks require QEMU support for usb4-device.x-cable\n"
                if !$properties{'x-cable'} && grep { $_->{disconnected} } @active_docks;
        }
    }

    my @devices;
    push @devices, '-global', 'usb4-tunnel-dsp.x-reserve-for-dock=on' if $can_reserve_dock;
    for my $host (sort keys %$hosts) {
        my ($index) = $host =~ /(\d+)$/;
        my $model = $hosts->{$host}->{model};
        my $ports = $model eq 'tb3-alpine-ridge' ? 1 : 2;
        my %card_ports = map { $_->{port} => 1 }
            grep { $_->{root} eq $host && $_->{card_branch} } @active_docks;
        my $has_cards = keys %card_ports;
        my $reserve = $has_cards
            ? 'bus-reserve=40,mem-reserve=128M,pref64-reserve=2G,io-reserve=4K'
            : 'bus-reserve=32,mem-reserve=32M';
        my $addr = $root_address->{$host} // sprintf('0x1c.%d', 4 + $index);
        my $switch_type = $pcie_switch_model{$model};
        my $placement = $switch_type ? "bus=$host-nhi,addr=0" : "bus=pcie.0,addr=$addr";
        my $spec = "usb4-host,id=$host,$placement,ports=$ports";
        my $display = $hosts->{$host}->{'display-port'};
        $spec .= ",display-port=$display" if $display;
        my $mode = $hosts->{$host}->{'display-mode'};
        $spec .= ",display-mode=$mode" if $display && $mode && $mode ne '1920x1080';
        for my $i (1 .. $ports) {
            my $mode = $hosts->{$host}->{"port$i"} // next;
            $spec .= ",port$i-mode=$link_modes{$mode}";
        }
        if (defined($vmid)) {
            # Linux derives Ice Lake's XDomain UUID from the 64-bit router UID
            # padded with ones. Advertise that same identity to the other end.
            my $suffix = $model eq 'tb3-ice-lake' ? 'ffff-ffffffffffff' : '8000-564d54420000';
            $spec .= sprintf(',uuid=%08x-5442-400%d-%s', $vmid, $index, $suffix);
        }
        my $auth = $hosts->{$host}->{authorization} // 'default';
        my $security = $auth eq 'default' ? 'none' : 'user';
        my $preos = $auth eq 'default' ? 'on' : 'off';
        $spec .=
            $model =~ /^tb3-/
            ? ",profile=$model,security=$security"
            : ",profile=usb4-generic,preos-cm=$preos,host-model="
            . ($model eq 'usb4-generic' ? 'minimal' : $model);
        $spec .= ',preboot=on,preboot-acl-only=on,boot-acl=' . $hosts->{$host}->{'boot-acl'}
            if $auth eq 'acl';
        # Keep the dock visible while waiting for manual approval. PVE
        # has no USB fallback target for this tunnel.
        $spec .= ',usb-fallback-ms=0' if $switch_type && $auth ne 'default';

        if ($switch_type) {
            $spec .= ',power=always';
            push @devices, discrete_controller_switch($host, $index, $switch_type, $ports, $reserve, \%card_ports, $addr);
        }
        for my $port (1 .. $ports) {
            my $target = "$host-port$port";
            $spec .= ($port == 1 ? ',tunnel-port=' : ',tunnel-port2=') . $target;
            next if $switch_type;

            my $function = 4 + 2 * $index + $port - 1;
            my $chassis = 230 + 2 * $index + $port;
            my ($dock) =
                grep { ($_->{host} // '') eq $host && $_->{port} == $port } @active_docks;
            my $identity = $tunnel_ids{$model};
            # Linux divides both MMIO windows between hotplug ports
            # on re-enumeration, before detecting a chained GPU.
            my $window = $card_ports{$port} ? $reserve : 'bus-reserve=32,mem-reserve=32M';
            $window = 'bus-reserve=40,mem-reserve=256M,pref64-reserve=8G,io-reserve=16K'
                if $dock && $dock->{chained_card};
            my $tunnel =
                "usb4-tunnel-port,id=$target,bus=pcie.0,addr=0x1f.$function,chassis=$chassis"
                . ",$window,usb4-port=$port";
            # SeaBIOS reads the reservation capability only on the QEMU
            # root port. An empty or chained card path needs it at POST.
            $tunnel .= ",board-vendor=$identity->[0],board-device=$identity->[$port]"
                if $identity && $auth eq 'default' && (!$dock || !$dock->{needs_window});
            # Preserve the cold-plug behavior of existing integrated disks.
            $tunnel .= ',x-force-tunnel=on'
                if $auth eq 'default' && $dock && !$dock->{disconnected}
                && ($dock->{drive_id} || $model =~ /^tb3-/);
            push @devices, '-device', $tunnel;
        }
        push @devices, '-device', $spec;
    }

    for my $id (@$order) {
        my $dock = $docks->{$id};
        next if !$dock->{active};
        if ($dock->{'nic-bridge'}) {
            my ($index) = $id =~ /^tbdock([0-3])$/;
            my $dir = '/usr/libexec/qemu-server';
            push @devices, '-netdev', "type=tap,id=net-$id,ifname=tap${vmid}i7$index,"
                . "script=$dir/pve-bridge,downscript=$dir/pve-bridgedown";
        }
        push @devices, '-device', dock_device($id, $dock, $nvme_hotplug, $pci_devices, $vmid);
        next if !$dock->{downstream_ports};
        for my $port (sort keys %{ $dock->{disks} // {} }) {
            my $disk = $dock->{disks}->{$port};
            next if $disk->{disconnected};
            push @devices, '-device',
                disk_device(
                    $disk->{id}, $id, $dock->{root}, $port, $disk->{serial}, $disk->{nvme_properties},
                );
        }
    }
    return @devices;
}

1;
