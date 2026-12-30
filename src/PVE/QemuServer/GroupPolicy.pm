package PVE::QemuServer::GroupPolicy;

use strict;
use warnings;

use PVE::Exception qw(raise_param_exc raise_perm_exc);
use PVE::Storage;
use PVE::QemuServer::Drive;
use PVE::QemuServer::Memory;

sub version { return 1; }

sub policies {
    my ($env, $user) = @_;
    return [] if !$user || $user eq 'root@pam' || !$env->can('vm_group_policies');
    return $env->vm_group_policies($user);
}

sub limits {
    my ($env, $user, $id) = @_;
    my $ps = policies($env, $user);
    return undef unless @$ps;
    my $limits = PVE::GroupPolicy::effective($ps, $id);
    return undef if !$limits && PVE::GroupPolicy::exception($env, $user, $id, $ps);
    raise_perm_exc("VM $id outside group policy") if !$limits;
    return $limits;
}

sub pending {
    my ($conf) = @_;
    my $patch = $conf->{pending} // {};
    my $final = { %$conf, %$patch };
    delete $final->{pending};
    my $remove = PVE::QemuConfig->parse_pending_delete($patch->{delete});
    delete @$final{ keys %$remove };
    return $final;
}

sub disk_keys {
    my ($conf) = @_;
    return grep { /^(?:unused|ide|sata|virtio|scsi|nvme|usbdisk|emmc|sdcard)\d+$/ } keys %$conf;
}

sub volume_size {
    my ($store, $vol) = @_;
    my $bytes = PVE::Storage::volume_size_info($store, $vol, 10);
    die "cannot determine virtual size of '$vol'\n" unless $bytes && $bytes > 0;
    return $bytes;
}

sub disk_total {
    my ($conf, $store, $extra) = @_;
    my %seen;
    my $total = $extra->{bytes} // 0;
    for my $source ($conf, @{ $extra->{retain} // [] }) {
        for my $key (disk_keys($source)) {
            my $drive = PVE::QemuServer::Drive::parse_drive($key, $source->{$key}, 1)
                or die "cannot parse '$key' for group policy\n";
            next
                if PVE::QemuServer::Drive::drive_is_cdrom($drive)
                || PVE::QemuServer::Drive::drive_is_cloudinit($drive);
            my $vol = $drive->{file};
            if ($vol =~ $PVE::QemuServer::Drive::NEW_DISK_RE) {
                my $bytes = PVE::Tools::convert_size($3, 'gb' => 'kb') * 1024;
                if (my $src = $drive->{'import-from'}) {
                    my $size = volume_size($store, $src);
                    $bytes = $size if $bytes < $size;
                }
                die "cannot determine allocation size of '$key'\n" if !$bytes;
                $total += $bytes;
                next;
            }
            next if $seen{$vol}++;
            $total += $extra->{sizes}->{$vol} // volume_size($store, $vol);
        }
    }
    return $total;
}

sub inspect {
    my ($env, $user, $lim, $conf, $store, $extra) = @_;
    # Legacy smp without sockets is normalized to that many single-core sockets.
    my $cpu = !$conf->{sockets} && $conf->{smp}
        ? $conf->{smp}
        : ($conf->{sockets} // 1) * ($conf->{cores} // 1);
    $cpu = $conf->{vcpus} if ($conf->{vcpus} // 0) > $cpu;
    my $memory = PVE::QemuServer::Memory::get_current_memory($conf->{memory});
    my $usage = { 'max-vcpus' => $cpu, 'max-memory' => $memory };
    $usage->{'max-disk-bytes'} = disk_total($conf, $store, $extra)
        if $lim->{'max-disk-bytes'};
    my %bad;
    for my $k (keys %$usage) {
        $bad{$k} = $usage->{$k} - $lim->{$k} if $lim->{$k} && $usage->{$k} > $lim->{$k};
    }
    for my $k (grep { /^(?:usb|hostpci)\d+$/ } keys %$conf) {
        my $type = $k =~ /^usb/ ? 'usb' : 'pci';
        my $fmt = $type eq 'usb' ? 'pve-qm-usb' : 'pve-qm-hostpci';
        my $dev = PVE::JSONSchema::parse_property_string($fmt, $conf->{$k});
        next if $type eq 'usb' && lc($dev->{host} // '') eq 'spice';
        my $id = $dev->{mapping};
        my %allowed = map { $_ => 1 } split(/,/, $lim->{"$type-mappings"} // '');
        $bad{$k} = 1
            if !$id
            || !$allowed{$id}
            || $dev->{host}
            || !$env->check($user, "/mapping/$type/$id", ['Mapping.Use'], 1);
    }
    return { usage => $usage, violations => \%bad };
}

sub reject {
    my ($lim, $report) = @_;
    my %msg;
    my %fields = ('max-memory' => 'memory', 'max-vcpus' => 'cores', 'max-disk-bytes' => 'disk');
    for my $key (keys %{ $report->{violations} }) {
        $msg{ $fields{$key} // $key } =
            defined($lim->{$key})
            ? "Group policy $key: $report->{usage}->{$key} exceeds $lim->{$key}"
            : 'Device mapping is not allowed by group policy';
    }
    raise_param_exc(\%msg) if keys %msg;
}

sub check {
    my ($env, $user, $id, $conf, $store, $extra) = @_;
    my $lim = limits($env, $user, $id) or return;
    reject($lim, inspect($env, $user, $lim, $conf, $store, $extra // {}));
}

sub update {
    my ($env, $user, $id, $conf, $store, $patch, $remove, $force) = @_;
    my $lim = limits($env, $user, $id) or return;
    my $before = pending($conf);
    my $after = { %$before, %$patch };
    delete @$after{@$remove};
    # Detached and replaced images normally remain as unused volumes.
    my %removed = map { $_ => 1 } @$remove;
    my @old = map {
        my $src = $_;
        +{
            map { $_ => $src->{$_} }
            grep { !$removed{$_} || (!$force && !/^unused/) } disk_keys($src)
        }
    } ($conf, $before);
    my $report = inspect($env, $user, $lim, $after, $store, { retain => \@old });
    my $base = inspect($env, $user, $lim, $before, $store, { retain => [$conf] });
    my $bad = $base->{violations};
    return reject($lim, $report) if !keys %$bad;
    my $next = $report->{violations};
    # Remediation must reduce an existing violation without increasing another.
    reject($lim, $report) if grep { $next->{$_} > ($bad->{$_} // 0) } keys %$next;
    reject($lim, $base) if !grep { ($next->{$_} // 0) < $bad->{$_} } keys %$bad;
    for my $key (keys %$patch, @$remove) {
        next if $key eq 'memory' && $bad->{'max-memory'};
        next if $key =~ /^(?:sockets|cores|smp|vcpus)$/ && $bad->{'max-vcpus'};
        next
            if $removed{$key}
            && ($bad->{$key}
                || ($bad->{'max-disk-bytes'} && scalar(disk_keys({ $key => 1 }))));
        raise_param_exc({ $key => 'Only changes reducing group policy violations are allowed' });
    }
}

sub start {
    my ($id, $conf) = @_;
    # Offline config tooling and snapshot tests do not have a request.
    my $env = eval { PVE::RPCEnvironment::get() } or return;
    my $user = $env->get_user();
    return unless limits($env, $user, $id);
    $conf //= PVE::QemuConfig->load_config($id);
    check($env, $user, $id, pending($conf), PVE::Storage::config(), { retain => [$conf] });
}

sub clone {
    my ($env, $user, $id, $source, $store) = @_;
    return unless limits($env, $user, $id);
    my $copy = {%$source};
    delete @$copy{ grep { /^unused\d+$/ } keys %$copy };
    check($env, $user, $id, $copy, $store);
}

sub move {
    my ($env, $user, $id, $conf, $store, $vol, $keep, $size) = @_;
    my $lim = limits($env, $user, $id) or return;
    my $extra = { retain => [$conf] };
    $extra->{sizes}->{$vol} = $size if defined($size);
    $extra->{bytes} = volume_size($store, $vol) if $keep && $lim->{'max-disk-bytes'};
    check($env, $user, $id, pending($conf), $store, $extra);
}

# Only the untouched lock written for a new VM can be discarded on preflight failure.
sub discard_restore_reservation {
    my ($id) = @_;
    return PVE::QemuConfig->lock_config(
        $id,
        sub {
            my $path = PVE::QemuConfig->config_file($id);
            return 0 if PVE::Tools::file_get_contents($path) !~ /\A\s*lock:\s*create\s*\z/;
            PVE::QemuConfig->destroy_config($id);
            return 1;
        },
    );
}

sub restore {
    my ($env, $user, $id, $store, $path, $archive, $opts, $devs, $old) = @_;
    my $lim = limits($env, $user, $id) or return;
    my $conf = PVE::QemuServer::restore_merge_config(
        $path,
        PVE::Tools::file_get_contents($archive),
        $opts->{override_conf} // {},
    );
    my $bytes = 0;
    for my $key (disk_keys($devs)) {
        my $d = $devs->{$key};
        next if $d->{is_cloudinit};
        die "unknown backup size for '$key'\n" if !$d->{size};
        $bytes += int(($d->{size} + 1023) / 1024) * 1024;
    }
    delete @$conf{ disk_keys($conf) };
    my $kept = { %{ $old // {} } };
    delete @$kept{ keys %$devs };
    check($env, $user, $id, $conf, $store, { bytes => $bytes, retain => [$kept] });
}

sub report_method {
    return {
        name => 'custom_limits',
        path => '{vmid}/custom-limits',
        method => 'GET',
        proxyto => 'node',
        protected => 1,
        permissions => { check => ['perm', '/vms/{vmid}', ['VM.Audit']] },
        description => 'Report per-VM limits and pending usage for the current user.',
        parameters => {
            additionalProperties => 0,
            properties => {
                node => PVE::JSONSchema::get_standard_option('pve-node'),
                vmid => PVE::JSONSchema::get_standard_option('pve-vmid'),
            },
        },
        returns => { type => 'object', additionalProperties => 1 },
        code => sub {
            my ($param) = @_;
            my $env = PVE::RPCEnvironment::get();
            my $id = $param->{vmid};
            my $user = $env->get_user();
            my $lim = limits($env, $user, $id) or return {};
            my $conf = PVE::QemuConfig->load_config($id);
            my $report = inspect(
                $env,
                $user,
                $lim,
                pending($conf),
                PVE::Storage::config(),
                { retain => [$conf] },
            );
            $report->{limits} = { map { $_ => $lim->{$_} } grep { /^max-/ } keys %$lim };
            return $report;
        },
    };
}

1;
