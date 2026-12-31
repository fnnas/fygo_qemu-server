use v5.36;

use File::Temp qw(tempdir);
use Storable qw(dclone);
use Test::More;
use PVE::QemuServer;
use PVE::QemuServer::Thunderbolt::Peer;

package TestEnv {
    sub get_user { return 'root@pam'; }
    our $deny;

    sub check_vm_perm($self, $user, $vm, $pool, $priv) {
        die "permission denied\n" if $deny && $vm == 102 && $priv->[0] eq $deny;
        return 1;
    }
}

no warnings qw(redefine once);
my $env = bless {}, 'TestEnv';
my %db = map {
    $_ => {
        machine => 'q35',
        thunderbolt0 => 'tb3-titan-ridge',
        thunderbolt1 => 'tb3-alpine-ridge',
        digest => "$_",
        pending => {},
    }
} 101 .. 103;
my (@locks, @calls, %live, $fail);

local $PVE::QemuServer::Thunderbolt::Peer::dir = tempdir(CLEANUP => 1);
local *PVE::RPCEnvironment::get = sub { $env };
local *PVE::Storage::config = sub { +{} };
local *PVE::QemuConfig::load_config = sub { dclone($db{ $_[1] }) };
local *PVE::QemuConfig::write_config = sub {
    die "write failed\n" if ($fail // '') eq "write $_[1]";
    $db{ $_[1] } = dclone($_[2]);
};
local *PVE::QemuConfig::lock_config_full = sub { push @locks, $_[1]; $_[3]->() };
local *PVE::QemuServer::check_running = sub { $live{ $_[0] } };
{
    local *PVE::QemuServer::Thunderbolt::Peer::mon_cmd = sub {
        die "unexpected command\n" if $_[1] ne 'qom-list';
        return [{ name => 'thunderbolt0' }, { name => 'thunderbolt0-port1' }];
    };
    ok(
        PVE::QemuServer::Thunderbolt::Peer::port_ready(101, 'thunderbolt0', 1),
        'QOM port remains visible during PCI enumeration',
    );
    ok(
        !PVE::QemuServer::Thunderbolt::Peer::port_ready(101, 'thunderbolt0', 2),
        'missing port defers hotplug',
    );
}
local *PVE::QemuServer::Thunderbolt::Peer::port_ready = sub { 1 };
{
    local *PVE::QemuServer::Thunderbolt::Peer::mon_cmd = sub {
        my ($vm, $cmd, %args) = @_;
        return 1 if $args{property} eq 'connected';
        return '{"ports":[{"port":1,"fault":true},{"port":2,"fault":false}]}';
    };
    for my $port (1, 2) {
        my $p = { host => 'thunderbolt0', port => $port };
        is(PVE::QemuServer::Thunderbolt::Peer::active(101, 'tbpeer0', $p),
            $port == 1 ? 0 : 1, "simulated cable fault isolated on port $port");
    }
}
local *PVE::QemuServer::Thunderbolt::Peer::active = sub { 1 };
local *PVE::QemuServer::thunderbolt_peer_add = sub {
    push @calls, "add $_[0]";
    if (($fail // '') eq "add $_[0]") { undef $fail; die "hotplug failed\n"; }
};
local *PVE::QemuServer::thunderbolt_peer_remove = sub { push @calls, "del $_[0]" };

sub run($cmd, $vm, %opts) {
    return PVE::QemuServer::Thunderbolt::Peer::operate($cmd,
        { vmid => $vm, id => 'tbpeer0', %opts });
}

sub rejected($cb, $re, $message) {
    eval { $cb->() };
    like($@, $re, $message);
}

my %params = (
    'peer-vmid' => 102,
    host => 'thunderbolt0',
    port => 1,
    'remote-host' => 'thunderbolt1',
    'remote-port' => 1,
);
rejected(sub { run('add', 101, %params, 'peer-vmid' => 101) }, qr/itself/, 'no self-loop');
rejected(
    sub { run('add', 101, %params, 'remote-port' => 2) },
    qr/unavailable/,
    'single port enforced',
);
rejected(
    sub { run('add', 101, %params, 'peer-digest' => 'changed') },
    qr/reload/,
    'stale remote digest',
);
@locks = ();
run('add', 101, %params);
is_deeply(\@locks, [101, 102], 'numeric lock order');
my $a = run('show', 101);
is($a->{state}, 'stopped', 'offline pair');
like(
    $a->{remote}->{value},
    qr/host=thunderbolt1,port=1,vmid=101,remote-host=thunderbolt0,remote-port=1/,
    'mirrored',
);
is(scalar PVE::QemuServer::Thunderbolt::Peer::port_list($db{102})->@*, 2, 'reserved port excluded');
rejected(sub { run('set', 101, 'peer-vmid' => 103) }, qr/Cannot change/, 'fixed target');
rejected(sub { run('set', 102, bridge => 'vmbr0') }, qr/Cannot change/, 'fixed type');
rejected(
    sub { PVE::QemuServer::Thunderbolt::Peer::guard($db{102}, {}, ['tbpeer0']) },
    qr/dedicated/,
    'no unilateral deletion',
);
rejected(
    sub { PVE::QemuServer::Thunderbolt::Peer::check_migration($db{101}) },
    qr/migration/,
    'node local',
);
{
    local $TestEnv::deny = 'VM.Audit';
    is_deeply(
        run('show', 101),
        { id => 'tbpeer0', vmid => 101, state => 'restricted', restricted => 1 },
        'no remote data',
    );
    rejected(sub { run('set', 101, disconnected => 1) }, qr/permission/, 'peer access required');
}
{
    local $TestEnv::deny = 'VM.Config.HWType';
    rejected(
        sub {
            PVE::QemuServer::Thunderbolt::Peer::destroy(
                $env,
                'root@pam',
                101,
                sub { fail('destroy') },
            );
        },
        qr/permission/,
        'destroy requires both',
    );
}
my $orphan = PVE::QemuServer::Thunderbolt::Peer::detach_copy($db{101}->{tbpeer0});
is($orphan, 'host=thunderbolt0,port=1,unpaired=1,disconnected=1', 'copy reserves local port only');
ok(!PVE::QemuServer::Thunderbolt::peer_spec(103, 'tbpeer0', $orphan), 'nothing plugged for copy');
my $copy = dclone($db{101});
PVE::QemuServer::Thunderbolt::Peer::restored(103, $copy);
is($copy->{tbpeer0}, $orphan, 'new VMID does not claim peer');
%live = (101 => 1, 102 => 1);
@locks = ();
run('set', 102, 'remote-port' => 2);
is_deeply(\@locks, [101, 102], 'reverse side takes same locks');
is_deeply(
    \@calls,
    ['del 102', 'del 101', 'add 101', 'add 102'],
    'client removed first and server added first',
);
@calls = ();
run('set', 102, 'remote-port' => 2);
is_deeply(\@calls, [], 'no flap on unchanged save');
$db{101}->{hotplug} = '0';
my $res = run('set', 102, disconnected => 1);
is_deeply($res->{restart}, [101, 102], 'both pending');
is_deeply(\@calls, [], 'do not touch live cable');
like($db{101}->{pending}->{tbpeer0}, qr/disconnected=1/, 'remote staged');
is(run('show', 101)->{state}, 'pending', 'visible from peer');
run('revert', 101);
ok(!$db{101}->{pending}->{tbpeer0} && !$db{102}->{pending}->{tbpeer0}, 'joint revert');
run('delete', 101);
ok(run('show', 102)->{deleting}, 'pending delete visible');
run('revert', 102);
is(run('show', 101)->{state}, 'connected', 'revert delete');
my $original = [map { $db{$_}->{tbpeer0} } 101, 102];
run('set', 101, port => 1);
$live{102} = 0;
$db{102}->{tbpeer0} = delete $db{102}->{pending}->{tbpeer0};
run('set', 102, host => 'thunderbolt0');
run('revert', 102);
is_deeply(
    [map { $db{$_}->{tbpeer0} } 101, 102],
    $original,
    'second edit preserves original pairing across partial shutdown',
);
rejected(
    sub { PVE::QemuServer::Thunderbolt::Peer::check_replacement($db{101}, 'rollback') },
    qr/before rollback/,
    'snapshot cannot drop a paired link',
);
{
    local $db{101}->{snapshots} = { before => {}, same => { tbpeer0 => $db{101}->{tbpeer0} } };
    local *PVE::QemuConfig::lock_config = sub { $_[2]->() };
    local *PVE::Storage::activate_storage_list = sub { die "storage activation\n" };
    local *PVE::QemuServer::vm_stop = sub { die "unexpected VM stop\n" };
    rejected(
        sub { PVE::QemuConfig->snapshot_rollback(101, 'before') },
        qr/before snapshot rollback/,
        'conflicting rollback rejected before storage activation and VM stop',
    );
    rejected(
        sub { PVE::QemuConfig->snapshot_rollback(101, 'same') },
        qr/storage activation/,
        'unchanged cable can enter normal snapshot rollback',
    );
    rejected(
        sub { PVE::QemuConfig->__snapshot_activate_storages({}, 1) },
        qr/storage activation/,
        'rollback check does not leak into other snapshot operations',
    );
}
run('delete', 101);
PVE::QemuServer::Thunderbolt::Peer::destroy($env, 'root@pam', 102, sub { });
ok(!run('show', 101)->{canRevert}, 'no undo after destroying offline peer');
rejected(sub { run('revert', 101) }, qr/Check the peer/, 'no binding to reused VMID');
$db{101}->{pending} = {};
$db{102}->{tbpeer0} = $original->[1];
$live{102} = 1;
delete $db{101}->{hotplug};

for my $failure ('write 102', 'add 102') {
    my $before = dclone(\%db);
    $fail = $failure;
    rejected(sub { run('set', 101, port => 1) }, qr/failed/, $failure);
    is_deeply(\%db, $before, 'restore both configurations');
    undef $fail;
}
$db{102}->{tbpeer0} =~ s/,link-id=.*//;
$db{101}->{tbpeer0} =~ s/,link-id=.*//;
$db{102}->{tbpeer0} =~ s/remote-port=2/remote-port=1/;
is(run('show', 101)->{state}, 'mismatch', 'legacy mismatch');
rejected(sub { run('set', 101, port => 1) }, qr/Check the peer/, 'manual repair required');
run('repair', 101, 'peer-id' => 'tbpeer0', disconnected => 1);
is(run('show', 102)->{state}, 'disconnected', 'repair mirrored');
run('add', 101, %params, id => 'tbpeer1', 'remote-host' => 'thunderbolt0');
rejected(
    sub { run('repair', 101, 'peer-id' => 'tbpeer1') },
    qr/Check the peer/,
    'cannot steal second link',
);
my $destroyed;
rejected(
    sub {
        PVE::QemuServer::Thunderbolt::Peer::destroy(
            $env,
            'root@pam',
            101,
            sub { $destroyed = 1 },
            sub { die "late cleanup failed\n" },
        );
    },
    qr/late cleanup failed/,
    'report post-destroy errors without restoring orphan links',
);
ok($destroyed && !$db{102}->{tbpeer0} && !$db{102}->{tbpeer1},
    'destroy removes both links on peer');
$db{101}->{hotplug} = '0';
$live{103} = 1;
$db{101}->{tbpeer0} =~ s/,disconnected=1//;
$db{103}->{tbpeer0} = $db{101}->{tbpeer0};
my %configs = map { $_ => $db{$_} } 101, 103;
PVE::QemuServer::Thunderbolt::Peer::transact(
    \%configs,
    [map { +{ vm => $_, key => 'tbpeer0', to => undef } } 101, 103],
    sub { },
);
ok($db{101}->{tbpeer0} && !$db{103}->{tbpeer0}, 'defer only the surviving VM without hotplug');
{
    local *PVE::GuestHelpers::check_vnet_access = sub { };
    local *PVE::Network::is_linux_bridge = sub { 0 };
    local *PVE::Network::is_ovs_bridge = sub { 0 };
    rejected(
        sub { run('add', 103, host => 'thunderbolt0', port => 1, bridge => 'missing') },
        qr/Host bridge is unavailable/,
        'check bridge before saving',
    );
}
{
    my ($attempts, $restored) = (0, 0);
    local *PVE::QemuServer::Thunderbolt::Peer::usleep = sub { };
    local *PVE::QemuServer::Thunderbolt::Peer::mon_cmd = sub {
        return [{ label => 'char-tbpeer0' }] if $_[1] eq 'query-chardev';
        die "Chardev 'char-tbpeer0' is busy\n" if ++$attempts < 4;
        return {};
    };
    local *PVE::QemuServer::qemu_deviceadd = sub { $restored++ };
    local *PVE::QemuServer::qemu_deviceaddverify = sub { 1 };
    my $release = sub {
        PVE::QemuServer::Thunderbolt::Peer::release_socket(
            101,
            'tbpeer0',
            { device => 'usb4-peer' },
        );
    };
    $release->();
    is($attempts, 4, 'wait for delayed socket release');
    is($restored, 0, 'no duplicate frontend after release');
    $attempts = -100;
    rejected($release, qr/is busy/, 'persistent busy is reported');
    is($restored, 1, 'reattach original frontend on failed removal');
}
done_testing();
