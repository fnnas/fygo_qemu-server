use v5.36;

use Test::More;
use PVE::QemuServer;
use PVE::QemuServer::Thunderbolt::DockAccess;

my $user = 'tester@pve';
my $env = bless {}, 'DockAccessEnv';
my (@vm, @net, $deny);
sub DockAccessEnv::check_vm_perm($self, $u, $vmid, $pool, $privs) {
    push @vm, [$u, $vmid, $pool, @$privs];
    die "missing privilege\n" if $deny && grep { $_ eq $deny } @$privs;
}
no warnings qw(redefine once);
local *PVE::GuestHelpers::check_vnet_access = sub {
    my (undef, undef, $bridge, $tag, $trunks) = @_;
    push @net, [$bridge, $tag, $trunks];
    die "forbidden network\n" if $deny && $deny eq $bridge;
};

my $plain = 'host=thunderbolt0,port=1';
my $source = "$plain,nic-bridge=vmbr1,nic-tag=7";
my $pending = "$plain,nic-bridge=vmbr2,nic-tag=8";
my $target = "$plain,nic-bridge=vmbr1,nic-tag=9,nic-link-down=1";
my $before = { tbdock0 => $source, pending => { tbdock0 => $pending } };

sub check($conf, $old = undef, $delete = []) {
    @net = @vm = ();
    PVE::QemuServer::Thunderbolt::DockAccess::check(
        $env, $user, 812, 'testpool', $conf, $old, $delete,
    );
}
check({ tbdock0 => $plain });
is_deeply(\@vm, [], 'ordinary dock needs no additional network privileges');
check({ memory => 2048 }, $before);
is_deeply(\@net, [], 'unrelated updates do not require access to other networks');
check({ tbdock0 => $target }, $before);
is_deeply(
    \@vm, [[$user, 812, 'testpool', 'VM.Config.HWType', 'VM.Config.Network']],
    'both VM privileges on the target VM or pool',
);
is_deeply(
    \@net, [['vmbr1', 9, undef], ['vmbr1', 7, undef], ['vmbr2', 8, undef]],
    'link-down checks the new, live and pending bridge and VLAN',
);
for my $priv (qw(VM.Config.Network VM.Config.HWType)) {
    $deny = $priv;
    eval { check({ tbdock0 => $source }) };
    like($@, qr/missing privilege/, "missing $priv blocks network configuration");
}
$deny = 'vmbr2';
eval { check({}, $before, ['tbdock0']) };
like($@, qr/forbidden network/, 'deletion checks pending network');
eval { check({ tbdock0 => $source }, $before) };
like($@, qr/forbidden network/, 'revert checks pending network');
$deny = 'vmbr1';
eval { check({ tbdock0 => $plain }, $before) };
like($@, qr/forbidden network/, 'removing network settings checks old bridge');
eval { PVE::QemuServer::check_restore_permissions($env, $user, { tbdock0 => $source }, 812, 'testpool') };
like($@, qr/forbidden network/, 'restore checks the incoming network');

local *PVE::Cluster::cfs_read_file = sub { return { mac_prefix => '02:00:00' } };
local *PVE::Tools::random_ether_addr = sub { return "$_[0]:AB:CD:EF" };
my $mac = '52:54:00:12:34:56';
my $line = "tbdock0: $target,nic-mac=$mac\n";
is(PVE::QemuServer::restore_update_config_line({}, {}, $line, 0), $line, 'ordinary restore retains MAC');
is(
    PVE::QemuServer::restore_update_config_line({}, {}, $line, 1),
    "tbdock0: $target,nic-mac=02:00:00:AB:CD:EF\n",
    'unique restore replaces explicit MAC and preserves other options',
);
is(
    PVE::QemuServer::Thunderbolt::DockAccess::unique_mac($target, undef),
    $target, 'clone retains implicit MAC generation by VMID',
);

done_testing();
