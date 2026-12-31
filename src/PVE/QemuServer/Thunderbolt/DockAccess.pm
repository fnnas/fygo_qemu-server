package PVE::QemuServer::Thunderbolt::DockAccess;

use v5.36;

use PVE::GuestHelpers;
use PVE::QemuServer::Thunderbolt;
use PVE::Tools;

sub unique_mac($value, $prefix) {
    # Preserve the other options. An omitted MAC is derived from the new VMID.
    $value =~ s/(^|,)nic-mac=[^,]+/$1 . 'nic-mac=' . PVE::Tools::random_ether_addr($prefix)/e;
    return $value;
}

sub check($rpcenv, $user, $vmid, $pool, $conf, $previous = undef, $delete = []) {
    return if $user eq 'root@pam';

    # Reverting a pending change can reconnect the old network, and deleting
    # a dock can remove a pending network that is not yet in the live config.
    my %keys = map { $_ => 1 } grep { /^tbdock[0-3]$/ } (keys %$conf, @$delete);
    my %seen;
    my $checked;
    for my $key (sort keys %keys) {
        my @values = ($conf->{$key});
        push @values, $previous->{$key}, ($previous->{pending} // {})->{$key} if $previous;
        for my $value (@values) {
            next if !defined($value);
            my $dock = PVE::QemuServer::Thunderbolt::parse_dock($value);
            next if !grep { /^nic-/ } keys %$dock;
            if (!$checked) {
                $rpcenv->check_vm_perm($user, $vmid, $pool, ['VM.Config.HWType', 'VM.Config.Network']);
                $checked = 1;
            }
            my $bridge = $dock->{'nic-bridge'} // next;
            my $tag = $dock->{'nic-tag'};
            next if $seen{$bridge}{ $tag // '' }++;
            PVE::GuestHelpers::check_vnet_access($rpcenv, $user, $bridge, $tag, undef);
        }
    }
}

1;
