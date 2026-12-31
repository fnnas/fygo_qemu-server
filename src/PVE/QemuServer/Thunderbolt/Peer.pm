package PVE::QemuServer::Thunderbolt::Peer;

use v5.36;
use JSON ();
use Storable qw(dclone);
use Time::HiRes qw(usleep);
use File::Path qw(make_path);
use PVE::Tools;
use PVE::JSONSchema;
use PVE::GuestHelpers;
use PVE::Network;
use PVE::Storage;
use PVE::QemuServer::Thunderbolt;
use PVE::QemuServer::GroupPolicy;
use PVE::QemuServer::Monitor qw(mon_cmd);

our $dir = '/var/lib/qemu-server/tbpeer';

sub parse($v) { return defined($v) ? PVE::QemuServer::Thunderbolt::parse_peer($v) : {}; }
sub effective($c) { return PVE::QemuServer::GroupPolicy::pending($c); }

sub keys_of($c) {
    return sort grep { /^tbpeer[0-3]$/ && defined $c->{$_} } keys %$c;
}
sub paired($v) { return defined($v) && !parse($v)->{bridge}; }
sub managed($c, $k) { return paired($c->{$k}) || paired($c->{pending}->{$k}); }

sub endpoint($h, $p, $vm, $rh, $rp, $id, $off) {
    my $s = "host=$h,port=$p";
    return "$s,unpaired=1,disconnected=1" if !$vm;
    return "$s,vmid=$vm,remote-host=$rh,remote-port=$rp,link-id=$id"
        . ($off ? ',disconnected=1' : '');
}

sub detach_copy($value) {
    my $p = parse($value);
    return $value if !$p->{vmid};
    return endpoint($p->{host}, $p->{port}, undef, undef, undef, undef, 1);
}

sub mirrors($vm, $p, $r) {
    return
        $r->{vmid}
        && $r->{vmid} == $vm
        && $r->{host} eq $p->{'remote-host'}
        && $r->{port} == $p->{'remote-port'}
        && $r->{'remote-host'} eq $p->{host}
        && $r->{'remote-port'} == $p->{port};
}

sub matches($vm, $p, $remote) {
    my @match;
    for my $k (keys_of($remote)) {
        my $r = parse($remote->{$k});
        next if !$r->{vmid} || $r->{vmid} != $vm;
        if ($p->{'link-id'}) {
            push @match, $k if ($r->{'link-id'} // '') eq $p->{'link-id'};
        } elsif (!$r->{'link-id'} && mirrors($vm, $p, $r)) {
            push @match, $k;
        }
    }
    return @match;
}

# An unmatched endpoint may only be repaired with another orphan. A second
# healthy cable between the same two VMs must never be silently repurposed.
sub candidates($vm, $local, $peer, $remote) {
    return grep {
        my $r = parse($remote->{$_});
        ($r->{vmid} // 0) == $vm && !matches($peer, $r, $local)
    } keys_of($remote);
}

sub restored($vm, $cfg) {
    for my $k (keys_of($cfg)) {
        my $p = parse($cfg->{$k});
        next if !$p->{vmid};
        my $valid = eval {
            my $other = effective(PVE::QemuConfig->load_config($p->{vmid}));
            my @ids = matches($vm, $p, $other);
            my $r = @ids == 1 ? parse($other->{ $ids[0] }) : {};
            mirrors($vm, $p, $r) && ($p->{disconnected} // 0) == ($r->{disconnected} // 0);
        };
        next if $valid;
        warn "$k: restored as an unpaired Thunderbolt endpoint\n";
        $cfg->{$k} = detach_copy($cfg->{$k});
    }
}

sub check_migration($conf) {
    check_replacement($conf, 'migration');
}

sub check_replacement($conf, $action, $target = {}) {
    for my $c ($conf, effective($conf)) {
        for my $key (keys_of($c)) {
            next if ($target->{$key} // '') eq $c->{$key};
            die "$key: remove the Thunderbolt VM link before $action\n"
                if parse($c->{$key})->{vmid};
        }
    }
}

sub guard($conf, $changes, $remove) {
    # The current physical port stays occupied until both peers can move.
    my $target = effective($conf);
    for my $id (keys_of($conf)) {
        next if ($target->{$id} // '') eq $conf->{$id};
        my $p = parse($conf->{$id});
        for my $k (grep { /^(?:tbdock|tbpeer)[0-3]$/ && $_ ne $id } keys %$changes) {
            my %options = PVE::QemuServer::Thunderbolt::config_descriptions();
            my $next =
                PVE::JSONSchema::parse_property_string($options{$k}->{format}, $changes->{$k});
            die "Thunderbolt port is occupied or unavailable\n"
                if ($next->{host} // '') eq $p->{host} && $next->{port} == $p->{port};
        }
    }
    for my $k (keys %$changes, @$remove) {
        next unless $k =~ /^tbpeer[0-3]$/;
        die "$k: use the dedicated tbpeer API or qm tbpeer for VM links\n"
            if managed($conf, $k) || paired($changes->{$k});
    }
}

sub access($env, $user, $vm, $write) {
    PVE::QemuServer::GroupPolicy::limits($env, $user, $vm);
    $env->check_vm_perm($user, $vm, undef, ['VM.Audit']);
    $env->check_vm_perm($user, $vm, undef, ['VM.Config.HWType']) if $write;
}

sub locked($ids, $code) {
    my ($first, @rest) = @$ids;
    return $code->() if !defined $first;
    return PVE::QemuConfig->lock_config_full($first, 10, sub { locked(\@rest, $code) });
}

sub load_vm($vm, $write, $digest = undef) {
    my $c = PVE::QemuConfig->load_config($vm);
    die "VM $vm is a template\n" if $write && $c->{template};
    PVE::QemuConfig->check_lock($c) if $write;
    die "VM $vm configuration changed, please reload\n"
        if defined($digest) && $digest ne $c->{digest};
    return $c;
}

sub free_key($c) {
    my ($key) =
        grep { !defined($c->{$_}) && !defined($c->{pending}->{$_}) } map { "tbpeer$_" } 0 .. 3;
    die "No free Thunderbolt bridge slot\n" if !$key;
    return $key;
}

sub port_list($c, $exclude = undef) {
    my $target = effective($c);
    my $used = {};
    my %options = PVE::QemuServer::Thunderbolt::config_descriptions();
    for my $data ($c, $target) {
        for my $k (keys %$data) {
            next if $k !~ /^(?:tbpeer|tbdock)\d+$/ || $k eq ($exclude // '');
            my $p = PVE::JSONSchema::parse_property_string($options{$k}->{format}, $data->{$k});
            $used->{"$p->{host}:$p->{port}"} = 1 if $p->{host};
        }
    }
    my ($hosts) = PVE::QemuServer::Thunderbolt::topology($target, {});
    my @ports;
    for my $id (sort keys %$hosts) {
        my $model = $hosts->{$id}->{model};
        for my $port (1 .. ($model eq 'tb3-alpine-ridge' ? 1 : 2)) {
            next if $used->{"$id:$port"};
            push @ports, { host => $id, port => $port, model => $model };
        }
    }
    return \@ports;
}

sub check_target($c, $k, $value) {
    my $data = effective($c);
    if (defined $value) {
        my $p = parse($value);
        die "Thunderbolt port is occupied or unavailable\n" unless grep {
            $_->{host} eq $p->{host} && $_->{port} == $p->{port}
        } port_list($c, $k)->@*;
        $data->{$k} = $value;
    } else {
        delete $data->{$k};
    }
    PVE::QemuServer::Thunderbolt::topology($data, {});
}

sub active($vm, $key, $endpoint) {
    return eval {
        # A connected transport can outlive a simulated cable fault.
        my $connected = mon_cmd($vm, 'qom-get', path => "/machine/peripheral/$key", property => 'connected');
        my $link = JSON::decode_json(mon_cmd(
            $vm, 'qom-get', path => "/machine/peripheral/$endpoint->{host}", property => 'link-state',
        ));
        $connected && grep { $_->{port} == $endpoint->{port} && !$_->{fault} } $link->{ports}->@*;
    } ? 1 : 0;
}

sub record_path($vm, $k) {
    # Journal values are tainted under pvedaemon. Only use the validated captures.
    my ($file) = "$vm-$k" =~ /\A([0-9]+-tbpeer[0-3])\z/;
    die "invalid endpoint\n" if !defined($file);
    return "$dir/$file.json";
}

sub journal($vm, $k) {
    my $path = record_path($vm, $k);
    return if !-f $path;
    return JSON::decode_json(PVE::Tools::file_get_contents($path));
}

sub save_log($changes, $state) {
    make_path($dir, { mode => 0700 });
    my $data = JSON::encode_json({
        state => $state,
        changes => $changes,
        transaction => PVE::QemuServer::generate_uuid(),
    });
    for my $x (@$changes) {
        PVE::Tools::file_set_contents(record_path($x->{vm}, $x->{key}), $data, 0600);
    }
}

sub clear_log($changes) {
    for my $x (@$changes) {
        my $p = record_path($x->{vm}, $x->{key});
        unlink($p) or die "remove $p: $!\n" if -f $p;
    }
}

sub describe($env, $user, $vm, $c, $key) {
    my $target = effective($c);
    my $value = $target->{$key} // $c->{$key};
    my $p = parse($value);
    my $info = {
        id => $key,
        vmid => $vm,
        name => $c->{name},
        digest => $c->{digest},
        value => $value,
        current => $c->{$key},
        ports => port_list($c, $key),
        state => 'available',
        restart => [],
    };
    return $info if !$value;
    my $log = journal($vm, $key);
    my $remote = $p->{vmid};
    my $running = PVE::QemuServer::check_running($vm);
    my $state =
        $p->{unpaired} ? 'unpaired'
        : $p->{disconnected} ? 'disconnected'
        : !$running ? 'stopped'
        : active($vm, $key, $p) ? 'connected'
        : 'error';
    my @restart;
    push @restart, $vm if ($target->{$key} // '') ne ($c->{$key} // '');

    if ($remote) {
        if (!eval { access($env, $user, $remote, 0); 1 }) {
            return { id => $key, vmid => $vm, state => 'restricted', restricted => 1 };
        }
        $info->{canRemove} =
            eval { access($env, $user, $vm, 1); access($env, $user, $remote, 1); 1 } ? 1 : 0;
        my $rc = eval { load_vm($remote, 0) };
        if (!$rc) {
            # A destroyed VM may leave a pending unplug on a live peer.
            if (!defined($target->{$key})) {
                $info->{state} = 'pending';
                $info->{deleting} = 1;
                $info->{canRevert} = 0;
                $info->{restart} = [$vm];
                return $info;
            }
            $info->{state} = 'missing';
            return $info;
        }
        my $rt = effective($rc);
        my @keys = matches($vm, $p, $rt);
        my @possible = candidates($vm, $target, $remote, $rt);
        my $rk = @keys == 1 ? $keys[0] : undef;
        if (!$rk && $log && !defined($target->{$key})) {
            my ($item) = grep { $_->{vm} == $remote } $log->{changes}->@*;
            $rk = $item->{key}
                if $item
                && !defined($rt->{ $item->{key} })
                && ($rc->{ $item->{key} } // '') eq ($item->{from} // '');
        }
        my $rv = $rk ? $rt->{$rk} // $rc->{$rk} : undef;
        my $r = parse($rv);
        $info->{remote} = {
            vmid => $remote,
            name => $rc->{name},
            digest => $rc->{digest},
            id => $rk,
            value => $rv,
            current => $rk ? $rc->{$rk} : undef,
            ports => port_list($rc, $rk),
            choices => [map { +{ id => $_, value => $rt->{$_} } } @possible],
        };
        push @restart, $remote if $rk && ($rt->{$rk} // '') ne ($rc->{$rk} // '');
        if (!mirrors($vm, $p, $r) || ($r->{disconnected} // 0) != ($p->{disconnected} // 0)) {
            $state = 'mismatch';
        } elsif ($running && !$p->{disconnected}) {
            $state =
                !PVE::QemuServer::check_running($remote) ? 'waiting'
                : $state eq 'connected' && active($remote, $rk, $r) ? 'connected'
                : 'error';
        }
    }
    $info->{canRevert} = @restart && ($p->{bridge} || ($log && $log->{state} eq 'pending')) ? 1 : 0;
    if ($info->{canRevert} && $remote) {
        my ($item) = grep { $_->{vm} == $remote } $log->{changes}->@*;
        my $other = $item && journal($remote, $item->{key});
        $info->{canRevert} = 0
            if !$other
            || !$log->{transaction}
            || ($other->{transaction} // '') ne $log->{transaction};
    }
    $info->{restart} = \@restart;
    $info->{state} =
        $log && $log->{state} eq 'writing' ? 'mismatch' : @restart ? 'pending' : $state;
    $info->{deleting} = 1 if !defined $target->{$key};
    return $info;
}

sub stage($cfg, $k, $value, $pending) {
    my $p = $cfg->{pending} //= {};
    delete $p->{$k};
    PVE::QemuConfig->remove_from_pending_delete($cfg, $k);
    return if ($cfg->{$k} // '') eq ($value // '');
    if ($pending) {
        if (defined $value) { $p->{$k} = $value; }
        else { PVE::QemuConfig->add_to_pending_delete($cfg, $k); }
    } elsif (defined $value) {
        $cfg->{$k} = $value;
    } else {
        delete $cfg->{$k};
    }
}

# device_del can hide the device from QOM before the last reference to
# its chardev is dropped. Retry only this transient QMP reply.
sub release_socket($vm, $key, $restore) {
    my $id = "char-$key";
    my $chars = mon_cmd($vm, 'query-chardev');
    return if !grep { $_->{label} eq $id } @$chars;
    for my $attempt (0 .. 20) {
        return if eval { mon_cmd($vm, 'chardev-remove', id => $id); 1 };
        my $err = $@;
        if ($attempt < 20 && $err =~ /Chardev '\Q$id\E' is busy/) {
            usleep(100_000);
            next;
        }
        # The caller has not yet recorded this endpoint as removed. If
        # removal failed, reattach its frontend to the retained backend.
        if ($restore) {
            eval {
                PVE::QemuServer::qemu_deviceadd($vm, $restore->{device});
                PVE::QemuServer::qemu_deviceaddverify($vm, $key);
            };
            die "$err\nCould not restore $key on VM $vm: $@" if $@;
        }
        die $err;
    }
}

# PCI enumeration briefly loses downstream buses while firmware reassigns
# bus numbers. QOM still lists the realized controller and its root ports.
sub port_ready($vm, $host, $port) {
    my $items = mon_cmd($vm, 'qom-list', path => '/machine/peripheral');
    my %attached = map { $_->{name} => 1 } @$items;
    return $attached{$host} && $attached{"$host-port$port"};
}

sub transact($configs, $changes, $destroy = undef) {
    my (%live, %old, %new, @restart);
    my $after = dclone($configs);
    for my $x (@$changes) {
        my ($vm, $key, $to) = $x->@{qw(vm key to)};
        my $c = $configs->{$vm};
        $x->{from} = $c->{$key} if !exists $x->{from};
        check_target($c, $key, $to);
        next if !PVE::QemuServer::check_running($vm) || ($to // '') eq ($c->{$key} // '');
        my $id = "$vm:$key";
        $live{$id} = 1;
        $old{$id} = PVE::QemuServer::Thunderbolt::peer_spec($vm, $key, $c->{$key}) if $c->{$key};
        $new{$id} = PVE::QemuServer::Thunderbolt::peer_spec($vm, $key, $to) if $to;
        next if !$old{$id} && !$new{$id};
        # Adding a cable ID to a legacy link does not alter its QEMU devices.
        if (
            $old{$id}
            && $new{$id}
            && $old{$id}->{path}
            && $old{$id}->{path} eq $new{$id}->{path}
        ) {
            delete $old{$id};
            delete $new{$id};
            next;
        }
        my $p = parse($to);
        my $can = PVE::QemuServer::parse_hotplug_features($c->{hotplug} // '1')->{usb};
        if ($can && $new{$id}) {
            $can = !exists($c->{pending}->{ $p->{host} })
                && port_ready($vm, $p->{host}, $p->{port});
        }
        push @restart, $vm unless $can;
    }
    # A paired operation must not be applied on just one running endpoint.
    @restart = sort { $a <=> $b } grep {
        my $id = $_;
        grep { $_->{vm} == $id && $live{"$_->{vm}:$_->{key}"} } @$changes
    } keys %$configs if @restart && !$destroy;
    # Destruction removes separate cables on surviving VMs. Defer only
    # those endpoints whose own controller cannot unplug the device.
    my %defer = map { $_ => 1 } @restart;
    my @live = grep { !$defer{ $_->{vm} } && $live{"$_->{vm}:$_->{key}"} } @$changes;
    my (@added, @removed, @written);
    my $apply = sub($x, $spec, $add) {
        my ($vm, $k) = $x->@{qw(vm key)};
        my $s = $spec->{"$vm:$k"} or return;
        if ($add) { PVE::QemuServer::thunderbolt_peer_add($vm, $k, $s); }
        else { PVE::QemuServer::thunderbolt_peer_remove($vm, $k, $s, $spec == \%old); }
    };
    # Keep the previous undo records until both configuration writes and
    # hotplug operations succeed. A failed second write must not lose them.
    my @prior = map { scalar journal($_->{vm}, $_->{key}) } @$changes;
    # An endpoint may already have applied the previous pending edit at
    # shutdown. Keep the original pair for undo until the last end catches up.
    if (@restart && !$destroy && $prior[0] && $prior[0]->{state} eq 'pending') {
        my %prev = map { ("$_->{vm}:$_->{key}" => $_) } $prior[0]->{changes}->@*;
        my $same = keys(%prev) == @$changes;
        my $pending;
        for my $x (@$changes) {
            my $last = $prev{"$x->{vm}:$x->{key}"};
            my $c = $configs->{ $x->{vm} };
            my $value = effective($c)->{ $x->{key} };
            $same = 0 if !$last || ($last->{to} // '') ne ($value // '');
            $pending = 1 if ($x->{from} // '') ne ($value // '');
        }
        if ($same && $pending) {
            for my $x (@$changes) {
                my $last = $prev{"$x->{vm}:$x->{key}"};
                $x->{undo} = exists($last->{undo}) ? $last->{undo} : $last->{from};
            }
        }
    }
    eval {
        save_log($changes, 'writing');
        if (@live) {
            for my $x (sort { $b->{vm} <=> $a->{vm} } @live) {
                $apply->($x, \%old, 0);
                push @removed, $x;
            }
        }
        for my $x (@$changes) {
            my ($vm, $k) = $x->@{qw(vm key)};
            stage($after->{$vm}, $k, $x->{to}, $defer{$vm} && $live{"$vm:$k"});
        }
        for my $vm (sort { $a <=> $b } keys %$after) {
            PVE::QemuConfig->write_config($vm, $after->{$vm});
            push @written, $vm;
        }
        if (@live) {
            for my $x (sort { $a->{vm} <=> $b->{vm} } @live) {
                $apply->($x, \%new, 1);
                push @added, $x;
            }
        }
        for my $x (@$changes) {
            my $actual = effective(PVE::QemuConfig->load_config($x->{vm}));
            die "Thunderbolt configuration verification failed\n"
                if ($actual->{ $x->{key} } // '') ne ($x->{to} // '');
        }
        $destroy->() if $destroy;
        1;
    } or do {
        my $error = $@;
        my @errors;
        for my $x (reverse @added) {
            eval { $apply->($x, \%new, 0) };
            push @errors, $@ if $@;
        }
        for my $vm (reverse @written) {
            eval { PVE::QemuConfig->write_config($vm, $configs->{$vm}) };
            push @errors, $@ if $@;
        }
        for my $x (reverse @removed) {
            eval { $apply->($x, \%old, 1) };
            push @errors, $@ if $@;
        }
        die "$error\nRollback incomplete. Check the peer configuration: @errors\n" if @errors;
        for my $i (0 .. $#$changes) {
            my $x = $changes->[$i];
            if (my $before = $prior[$i]) {
                PVE::Tools::file_set_contents(
                    record_path($x->{vm}, $x->{key}),
                    JSON::encode_json($before),
                    0600,
                );
            } else {
                clear_log([$x]);
            }
        }
        die $error;
    };
    if (@restart && !$destroy) { save_log($changes, 'pending'); }
    else { clear_log($changes); }
    return {
        restart => \@restart,
        id => $changes->[0]->{key},
        state => @restart ? 'pending' : 'saved',
    };
}

sub operate($op, $args) {
    if ($op eq 'show' && ($args->{id} // '') eq 'ports') {
        $op = 'ports';
        $args = { %$args, id => $args->{exclude} };
    }
    my $env = PVE::RPCEnvironment::get();
    my $user = $env->get_user();
    my ($vm, $k) = @$args{qw(vmid id)};
    my $write = $op !~ /^(list|ports|show)$/;
    access($env, $user, $vm, $write);
    my $initial = load_vm($vm, $write, $args->{digest});
    if ($op eq 'list') {
        my %all = (%$initial, %{ $initial->{pending} // {} });
        return { links => [map { describe($env, $user, $vm, $initial, $_) } keys_of(\%all)] };
    }
    if ($op eq 'ports') {
        return {
            ports => port_list($initial, $k),
            digest => $initial->{digest},
            name => $initial->{name},
        };
    }
    my $old = effective($initial);
    $k //= free_key($initial);
    my $before = $old->{$k} // $initial->{$k};
    die "Unknown Thunderbolt bridge\n" if !$before && $op ne 'add';
    return describe($env, $user, $vm, $initial, $k) if !$write;
    my $p = parse($before);
    die "Cannot connect a VM to itself\n" if $p->{vmid} && $p->{vmid} == $vm;
    die "Thunderbolt bridge slot in use\n" if $op eq 'add' && $before && !$p->{unpaired};
    die "Select a peer VM for the unpaired port\n" if $p->{unpaired} && $op eq 'set';
    die "Use add to pair an unpaired port\n" if $p->{unpaired} && $op !~ /^(add|delete|revert)$/;
    die "Choose a peer VM before repairing\n" if $op eq 'repair' && !$p->{vmid};
    my $remote = $args->{'peer-vmid'} // $p->{vmid};
    my $bridge = $args->{bridge} // $p->{bridge};
    die "Cannot change the remote VM or connection type\n"
        if ($p->{vmid} && $remote != $p->{vmid})
        || ($remote && $bridge)
        || ($bridge && $p->{unpaired});
    die "Cannot connect a VM to itself\n" if $remote && $remote == $vm;
    die "Choose a bridge or a peer VM\n" if !$remote && !$bridge && $op ne 'delete';
    die "Unexpected remote port for a host bridge\n"
        if $bridge && ($args->{'remote-port'} || $args->{'remote-host'});
    my %src = ($vm => $initial);

    if ($remote) {
        access($env, $user, $remote, 1);
        $src{$remote} = load_vm($remote, 1, $args->{'peer-digest'});
    }
    my @ids = sort { $a <=> $b } keys %src;
    return locked(
        \@ids,
        sub {
            my %cfg = map { $_ => load_vm($_, 1, $src{$_}->{digest}) } @ids;
            my $rk;
            my $log = journal($vm, $k);
            if ($op eq 'revert') {
                if (
                    $bridge
                    && (!$log
                        || $log->{state} ne 'pending'
                        || ($log->{changes}->[0]->{to} // '') ne ($old->{$k} // ''))
                ) {
                    $log = {
                        state => 'pending',
                        changes =>
                            [{ vm => $vm, key => $k, from => $initial->{$k}, to => $old->{$k} }],
                    };
                }
                die "No pending Thunderbolt change\n" if !$log || $log->{state} ne 'pending';
                my @revert;
                for my $x ($log->{changes}->@*) {
                    my ($id, $key) = "$x->{vm}:$x->{key}" =~ /\A([0-9]+):(tbpeer[0-3])\z/;
                    die "Check the peer configuration\n" if !defined($id);
                    my $c = $cfg{$id} or die "Check the peer configuration\n";
                    if ($remote) {
                        # VMIDs and slots can be reused while the other end still
                        # has a pending removal. Never reconnect a replacement.
                        my $other = journal($id, $key);
                        die "Check the peer configuration\n"
                            unless $log->{transaction}
                            && $other
                            && ($other->{transaction} // '') eq $log->{transaction};
                    }
                    my $target = effective($c)->{$key};
                    die "Check the peer configuration\n"
                        if ($target // '') ne ($x->{to} // '')
                        || (($c->{$key} // '') ne ($x->{from} // '')
                            && ($c->{$key} // '') ne ($x->{to} // ''));
                    my $undo = exists($x->{undo}) ? $x->{undo} : $x->{from};
                    for my $v ($undo, $x->{to}) {
                        my $net = parse($v)->{bridge};
                        PVE::GuestHelpers::check_vnet_access($env, $user, $net, undef, undef)
                            if $net;
                    }
                    PVE::QemuServer::GroupPolicy::update(
                        $env,
                        $user,
                        $id,
                        $c,
                        PVE::Storage::config(),
                        $undo ? { $key => $undo } : {},
                        $undo ? [] : [$key],
                        0,
                    );
                    push @revert, { vm => $id, key => $key, to => $undo };
                }
                die "No pending Thunderbolt change\n" if !grep {
                    ($cfg{ $_->{vm} }->{ $_->{key} } // '') ne ($_->{to} // '')
                } $log->{changes}->@*;
                my $result = transact(\%cfg, \@revert);
                # The initiating endpoint in the journal may be the other VM.
                $result->{id} = $k;
                return $result;
            }
            die "Check the peer configuration\n"
                if $log && $log->{state} eq 'writing' && $op ne 'repair';
            if ($remote) {
                my $rt = effective($cfg{$remote});
                if ($p->{vmid}) {
                    my @found = matches($vm, $p, $rt);
                    if ($op eq 'repair') {
                        my @choices = @found ? @found : candidates($vm, $old, $remote, $rt);
                        $rk = $args->{'peer-id'} // (@found == 1 ? $found[0] : undef);
                        die "Choose the matching remote bridge\n" if !$rk && @choices;
                        die "Check the peer configuration\n"
                            if $rk && !grep { $_ eq $rk } @choices;
                    } else {
                        die "Check the peer configuration\n" if @found != 1;
                        $rk = $found[0];
                        my $r = parse($rt->{$rk});
                        die "Check the peer configuration\n"
                            if !mirrors($vm, $p, $r)
                            || ($r->{disconnected} // 0) != ($p->{disconnected} // 0);
                    }
                }
                $rk //= free_key($cfg{$remote});
            }
            my ($left, $right);
            if ($bridge) {
                PVE::GuestHelpers::check_vnet_access($env, $user, $_, undef, undef)
                    for grep { defined } ($bridge, $p->{bridge});
            }
            if ($op ne 'delete') {
                my $h = $args->{host} // $p->{host};
                my $n = $args->{port} // $p->{port};
                my $off = $args->{disconnected} // $p->{disconnected} // 0;
                die "Select the local Thunderbolt port\n" unless $h && $n;
                if ($bridge) {
                    die "Host bridge is unavailable\n"
                        if !$off
                        && !(eval {
                            PVE::Network::is_linux_bridge($bridge)
                            || PVE::Network::is_ovs_bridge($bridge);
                        });
                    $left = "host=$h,port=$n,bridge=$bridge" . ($off ? ',disconnected=1' : '');
                } else {
                    my $rh = $args->{'remote-host'} // $p->{'remote-host'};
                    my $rn = $args->{'remote-port'} // $p->{'remote-port'};
                    die "Select the remote Thunderbolt port\n" unless $rh && $rn;
                    my $uuid = $p->{'link-id'} // PVE::QemuServer::generate_uuid();
                    $left = endpoint($h, $n, $remote, $rh, $rn, $uuid, $off);
                    $right = endpoint($rh, $rn, $vm, $h, $n, $uuid, $off);
                }
            }
            my @changes = ({ vm => $vm, key => $k, to => $left });
            push @changes, { vm => $remote, key => $rk, to => $right } if $remote;
            for my $x (@changes) {
                my ($id, $key, $to) = @$x{qw(vm key to)};
                PVE::QemuServer::GroupPolicy::update(
                    $env,
                    $user,
                    $id,
                    $cfg{$id},
                    PVE::Storage::config(),
                    $to ? { $key => $to } : {},
                    $to ? [] : [$key],
                    0,
                );
            }
            return { restart => [], id => $k, state => 'saved' } if $op eq 'set' && !grep {
                ($cfg{ $_->{vm} }->{ $_->{key} } // '') ne ($_->{to} // '')
                    || (effective($cfg{ $_->{vm} })->{ $_->{key} } // '') ne ($_->{to} // '')
            } @changes;
            return transact(\%cfg, \@changes);
        },
    );
}

sub destroy($env, $user, $vm, $callback, $cleanup = undef) {
    my $initial = PVE::QemuConfig->load_config($vm);
    my @links;
    my %ids = ($vm => 1);
    my %all = (%$initial, %{ $initial->{pending} // {} });
    my @local = map { +{ vm => $vm, key => "tbpeer$_" } } 0 .. 3;
    for my $k (keys_of(\%all)) {
        my $p = parse($all{$k});
        my $id = $p->{vmid} or next;
        eval { access($env, $user, $vm, 1); access($env, $user, $id, 1); 1 }
            or die "Remove the Thunderbolt VM links first or obtain permission on both VMs\n";
        push @links, [$id, $p];
        $ids{$id} = 1;
    }
    return locked(
        [sort { $a <=> $b } keys %ids],
        sub {
            die "VM configuration changed, please reload\n"
                if PVE::QemuConfig->load_config($vm)->{digest} ne $initial->{digest};
            my (%cfg, @changes);
            for my $link (@links) {
                my ($id, $p) = @$link;
                my $rc = $cfg{$id} //= load_vm($id, 1);
                my @found = matches($vm, $p, effective($rc));
                @found = matches($vm, $p, $rc) if !@found;
                die "Check the peer configuration\n" unless @found == 1;
                print "Removing Thunderbolt link to VM $id $found[0]\n";
                push @changes, { vm => $id, key => $found[0], to => undef };
            }
            if (@changes) {
                transact(\%cfg, \@changes, $callback);
            } else {
                $callback->();
            }
            clear_log(\@local);
            # The VM is gone. Failure of later ACL/HA cleanup must not restore its cables.
            $cleanup->() if $cleanup;
            return;
        },
    );
}

sub methods {
    my @methods;
    for my $row (
        ['list', 'GET', ''],
        ['show', 'GET', '/{id}'],
        ['add', 'POST', ''],
        ['set', 'PUT', '/{id}'],
        ['delete', 'DELETE', '/{id}'],
        ['repair', 'POST', '/{id}/repair'],
        ['revert', 'POST', '/{id}/revert'],
    ) {
        my ($op, $verb, $suffix) = @$row;
        my $write = $verb ne 'GET';
        my $prop = {
            node => PVE::JSONSchema::get_standard_option('pve-node'),
            vmid => PVE::JSONSchema::get_standard_option('pve-vmid'),
        };
        $prop->{id} = {
            type => 'string',
            format_description => 'endpoint',
            pattern => '^tbpeer[0-3]$',
            optional => $suffix =~ /id/ ? 0 : 1,
            }
            if $op ne 'list';
        if ($op eq 'show') {
            $prop->{id}->{pattern} = '^(?:tbpeer[0-3]|ports)$';
            $prop->{exclude} = {
                type => 'string',
                format_description => 'endpoint',
                pattern => '^tbpeer[0-3]$',
                optional => 1,
            };
        }
        if ($write) {
            $prop->{$_} = {
                type => 'string',
                optional => 1,
                format_description => 'digest',
                pattern => '^[a-f0-9]{40}$',
                }
                for qw(digest peer-digest);
        }
        if ($op =~ /^(add|set|repair)$/) {
            $prop->{$_} = { type => 'integer', minimum => 1, maximum => 2, optional => 1 }
                for qw(port remote-port);
            $prop->{$_} = {
                type => 'string',
                format_description => 'controller',
                pattern => '^thunderbolt[01]$',
                optional => 1,
                }
                for qw(host remote-host);
            $prop->{'peer-vmid'} =
                PVE::JSONSchema::get_standard_option('pve-vmid', { optional => 1 });
            $prop->{'peer-id'} = {
                type => 'string',
                format_description => 'endpoint',
                pattern => '^tbpeer[0-3]$',
                optional => 1,
                }
                if $op eq 'repair';
            $prop->{bridge} =
                PVE::JSONSchema::get_standard_option('pve-bridge-id', { optional => 1 });
            $prop->{disconnected} = { type => 'boolean', optional => 1 };
        }
        push @methods,
            {
                name => "tbpeer_$op",
                path => "{vmid}/tbpeer$suffix",
                method => $verb,
                description => "Thunderbolt bridge: $op.",
                protected => 1,
                proxyto => 'node',
                permissions =>
                { check => ['perm', '/vms/{vmid}', [$write ? 'VM.Config.HWType' : 'VM.Audit']] },
                parameters => { additionalProperties => 0, properties => $prop },
                returns => { type => 'object', additionalProperties => 1 },
                code => sub { operate($op, $_[0]) },
            };
    }
    return @methods;
}

1;
