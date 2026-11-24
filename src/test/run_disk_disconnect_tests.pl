use strict;
use warnings;

use File::Temp qw(tempfile);
use PVE::QemuServer;
use PVE::QemuServer::Blockdev;
use PVE::QemuServer::Drive qw(parse_drive print_drive);
use Test::MockModule;
use Test::More;

my ($volume_fh, $volume) = tempfile(SUFFIX => '.raw', UNLINK => 1);
my ($other_fh, $other_volume) = tempfile(SUFFIX => '.raw', UNLINK => 1);
truncate($volume_fh, 1024 * 1024) or die "unable to prepare test disk: $!\n";
truncate($other_fh, 1024 * 1024) or die "unable to prepare test disk: $!\n";
my $vmid = 8006;
my $machine = 'pc-q35-11.0';
my $cluster = Test::MockModule->new('PVE::Cluster');
$cluster->mock(cfs_read_file => sub { {} });

for my $key (qw(scsi0 virtio0 usbdisk0 sata0 ide0 nvme0 emmc0 sdcard0)) {
    my $drive = parse_drive($key, "$volume,disconnected=1");
    ok($drive->{disconnected}, "$key accepts the disk connection flag");
    like(print_drive($drive), qr/disconnected=1/, "$key preserves the disk connection flag");
}
ok(!parse_drive('ide2', 'none,media=cdrom,disconnected=1'), 'CD-ROMs keep their eject semantics');

my $conf = {
    arch => 'x86_64',
    machine => $machine,
    kvm => 0,
    memory => 128,
    vga => 'none',
    scsi0 => "$volume,disconnected=1",
    virtio0 => $other_volume,
    boot => 'order=scsi0;virtio0',
};
is_deeply(
    PVE::QemuServer::get_default_bootdevices($conf),
    ['virtio0'],
    'skip disconnected disks in default boot order',
);
is_deeply(
    PVE::QemuServer::device_bootorder($conf),
    { virtio0 => 100 },
    'skip disconnected disks in explicit boot order',
);

for my $version ($machine, 'pc-q35-9.2') {
    my $cmd = PVE::QemuServer::config_to_command(
        {},
        $vmid,
        { %$conf, machine => $version },
        PVE::QemuServer::load_defaults(),
        { 'dry-run' => 1 },
    );
    my @backends;
    my @devices;
    for my $i (0 .. $#$cmd - 1) {
        push @backends, $cmd->[$i + 1] if $cmd->[$i] eq '-blockdev' || $cmd->[$i] eq '-drive';
        push @devices, $cmd->[$i + 1] if $cmd->[$i] eq '-device';
    }
    ok(grep(/drive-scsi0/, @backends), "disconnected disk keeps its block graph ($version)");
    ok(!grep(/(?:^|,)id=scsi0(?:,|$)/, @devices), "disconnected disk has no frontend ($version)");
    ok(grep(/(?:^|,)id=virtio0(?:,|$)/, @devices), "other disk still connected ($version)");
}

my $qemu = Test::MockModule->new('PVE::QemuServer');
my $blockdev = Test::MockModule->new('PVE::QemuServer::Blockdev');
my @calls;
$blockdev->mock(get_named_node => sub { return { 'node-name' => $_[1] }; });
$qemu->mock(vm_deviceplug => sub { push @calls, ['plug', $_[3], $_[7]]; });
$qemu->mock(vm_deviceunplug => sub { push @calls, ['unplug', $_[2], $_[3]]; });
$qemu->mock(qemu_drivedel => sub { die "must keep the block backend\n"; });
$qemu->mock(vmconfig_register_unused_drive => sub { die "must keep the drive configuration\n"; });

{
    my $empty = "$volume,disconnected=1";
    my @eject;
    my $cmd = PVE::QemuServer::config_to_command(
        {}, $vmid, { arch => 'x86_64', machine => $machine, kvm => 0,
            memory => 128, vga => 'none', sdcard0 => $empty },
        PVE::QemuServer::load_defaults(), { 'sd-eject' => \@eject, 'dry-run' => 1 },
    );
    is_deeply(\@eject, ['sdcard0'], 'eject SD media before starting CPUs');
    ok(grep(/^sd-card,id=sdcard0,drive=drive-sdcard0,/, @$cmd), 'realize removable SD media');
    my @media;
    $qemu->mock(mon_cmd => sub {
        my ($id, $cmd, %args) = @_;
        return '' if $cmd eq 'qom-get' && $args{property} eq 'cid';
        push @media, [$cmd, \%args];
    });
    my $update = sub {
        my ($old, $new, $boot, $hotplug) = @_;
        PVE::QemuServer::vmconfig_update_disk(
            {}, { sdcard0 => $old, boot => $boot }, $hotplug // 1, $vmid,
            'sdcard0', $new, 'x86_64', $machine,
        );
    };
    $update->($volume, $empty);
    $update->($empty, $volume);
    is_deeply(\@media, [
        ['blockdev-remove-medium', { id => 'sdcard0' }],
        ['blockdev-insert-medium', { id => 'sdcard0', 'node-name' => 'drive-sdcard0' }],
    ], 'swap only the SD medium, retaining the reader and block node');
    eval { $update->($volume, $empty, 'order=sdcard0') };
    is($@, "skip\n", 'protect the boot SD card');
    eval { $update->($volume, $empty, undef, 0) };
    is($@, "skip\n", 'respect disabled disk hotplug');
    my $edited = "$volume,cid=03534453443332478535bca2a70195df";
    eval { $update->("$edited,disconnected=1", $edited) };
    is($@, "skip\n", 'a changed CID cannot reconnect with a stale identity');
    is(scalar(@media), 2, 'pending changes do not affect media');
    $qemu->unmock('mon_cmd');
}

{
    # Capture the real startup options when loading a RAM snapshot. The
    # saved sd-card section must exist even when the medium was ejected.
    my $helpers = Test::MockModule->new('PVE::QemuServer::Helpers');
    $helpers->mock(qsd_running_locally => sub { undef });
    my $cloudinit = Test::MockModule->new('PVE::QemuServer::Cloudinit');
    $cloudinit->mock(apply_cloudinit_config => sub { 0 });
    my $guest = Test::MockModule->new('PVE::GuestHelpers');
    $guest->mock(exec_hookscript => sub { });
    my $storage = Test::MockModule->new('PVE::Storage');
    $storage->mock(activate_volumes => sub { });
    $storage->mock(deactivate_volumes => sub { });
    my $start = Test::MockModule->new('PVE::QemuServer');
    $start->mock(clear_reboot_request => sub { });
    $start->mock(cleanup_pci_devices => sub { });
    my $eject;
    $start->mock(config_to_command => sub {
        $eject = $_[4]->{'sd-eject'};
        die "captured restore options\n";
    });
    eval {
        PVE::QemuServer::vm_start_nolock(
            {}, $vmid, { sdcard0 => "$volume,disconnected=1" }, { statefile => $volume }, {},
        );
    };
    like($@, qr/captured restore options/, 'inspect snapshot restore before spawning QEMU');
    is(ref($eject), 'ARRAY', 'RAM restore retains the empty SD reader');
    $start->unmock(qw(config_to_command clear_reboot_request cleanup_pci_devices));
}

for my $key (qw(scsi0 virtio0 usbdisk0)) {
    @calls = ();
    my $connected = { $key => $volume, scsihw => 'virtio-scsi-pci' };
    my $disconnected = { $key => "$volume,disconnected=1", scsihw => 'virtio-scsi-pci' };
    PVE::QemuServer::vmconfig_update_disk(
        {}, $connected, 1, $vmid, $key, $disconnected->{$key}, 'x86_64', $machine,
    );
    PVE::QemuServer::vmconfig_update_disk(
        {}, $disconnected, 1, $vmid, $key, $connected->{$key}, 'x86_64', $machine,
    );
    is_deeply(\@calls, [['unplug', $key, 1], ['plug', $key, 1]], "$key toggles only the frontend");
}

for my $case (
    ['scsi0', 'discard=ignore,ssd=0,iothread=0,ro=0'],
    ['virtio0', 'discard=ignore,iothread=0,ro=0'],
    ['usbdisk0', 'discard=ignore,removable=1,ro=0'],
) {
    my ($key, $defaults) = @$case;
    @calls = ();
    my $connected = "$volume,$defaults";
    my $disconnected = "$volume,disconnected=1";
    PVE::QemuServer::vmconfig_update_disk(
        {}, { $key => $connected, scsihw => 'virtio-scsi-single' }, 1, $vmid, $key, $disconnected, 'x86_64', $machine,
    );
    PVE::QemuServer::vmconfig_update_disk(
        {}, { $key => $disconnected, scsihw => 'virtio-scsi-single' }, 1, $vmid, $key, $connected, 'x86_64', $machine,
    );
    is_deeply(
        \@calls,
        [['unplug', $key, 1], ['plug', $key, 1]],
        "$key toggles when one config omits defaults",
    );
}

for my $case (
    ['scsi0', 'serial=NEW,product=NewDisk'],
    ['virtio0', 'serial=NEW'],
    ['usbdisk0', 'serial=NEW,model=Edited'],
    ['nvme0', 'model=NewModel,firmware-version=FW123'],
    ['emmc0', 'cid=15010043494431323310012345672900'],
    ['sdcard0', 'cid=03534453443332478535bca2a70195df'],
) {
    my ($disk, $identity) = @$case;
    @calls = ();
    my $disconnected = "$volume,disconnected=1";
    ok(
        PVE::QemuServer::vmconfig_update_disk(
            {}, { $disk => $disconnected }, 0, $vmid, $disk, "$disconnected,$identity",
            'x86_64', $machine,
        ),
        "$disk can save identity while already detached",
    );
    is_deeply(\@calls, [], "$disk identity edit while detached does not plug a device");
}

{
    my $disk = 'usbdisk0';
    my $config = { $disk => "$volume,disconnected=1,serial=OLD" };
    @calls = ();
    $qemu->mock(vm_deviceplug => sub {
        push @calls, [$_[3], $_[4]->{serial}, $_[7]];
    });
    PVE::QemuServer::vmconfig_update_disk(
        {}, $config, 1, $vmid, $disk, "$volume,serial=NEW", 'x86_64', $machine,
    );
    is_deeply(\@calls, [[$disk, 'NEW', 1]], 'reconnect USB with the new serial and original backend');

    my $has_model;
    $qemu->mock(mon_cmd => sub {
        my (undef, $command, %args) = @_;
        die "unexpected QMP command $command\n"
            unless $command eq 'device-list-properties' && $args{typename} eq 'usb-storage';
        return $has_model ? [{ name => 'model' }] : [];
    });
    $qemu->mock(vm_deviceplug => sub {
        push @calls, [$_[3], $_[4]->{model}, $_[7]];
    });
    @calls = ();
    eval {
        PVE::QemuServer::vmconfig_update_disk(
            {}, $config, 1, $vmid, $disk, "$volume,model=Desk", 'x86_64', $machine,
        );
    };
    is($@, "skip\n", 'USB model reconnect stays pending on an older QEMU');
    is_deeply(\@calls, [], 'the older process does not try to add an unsupported device');
    $has_model = 1;
    PVE::QemuServer::vmconfig_update_disk(
        {}, $config, 1, $vmid, $disk, "$volume,model=Desk", 'x86_64', $machine,
    );
    is_deeply(\@calls, [[$disk, 'Desk', 1]], 'reconnect USB with the new model');
    $qemu->unmock('mon_cmd');


    eval {
        PVE::QemuServer::vmconfig_update_disk(
            {}, $config, 1, $vmid, $disk, "$volume,serial=NEW,cache=writeback", 'x86_64', $machine,
        );
    };
    is($@, "skip\n", 'the identity exception does not permit backend changes on reconnect');
    $qemu->mock(vm_deviceplug => sub { push @calls, ['plug', $_[3], $_[7]]; });
}

{
    my $disk = 'nvme0';
    my $config = {
        machine => $machine,
        thunderbolt0 => 'usb4-generic',
        tbdock0 => 'host=thunderbolt0,port=1',
        $disk => "$volume,nvme-dock=tbdock0,disconnected=1",
    };
    eval {
        PVE::QemuServer::vmconfig_update_disk(
            {}, $config, 1, $vmid, $disk, "$config->{$disk},model=Edited", 'x86_64', $machine,
        );
    };
    is($@, "skip\n", 'a live embedded NVMe controller keeps its identity until a cold restart');

    $config->{$disk} .= ',nvme-dock-port=1';
    ok(
        PVE::QemuServer::vmconfig_update_disk(
            {}, $config, 1, $vmid, $disk, "$config->{$disk},model=Edited", 'x86_64', $machine,
        ),
        'an unplugged downstream NVMe enclosure can save a new model',
    );
    # Reconnecting the enclosure must use the saved backend and identify fields.
    my $storage = Test::MockModule->new('PVE::Storage');
    $storage->mock(activate_volumes => sub {});
    $qemu->mock(vm_devices_list => sub { return { thunderbolt0 => 1, tbdock0 => 1 }; });
    $qemu->mock(mon_cmd => sub {
        my (undef, $cmd, %args) = @_;
        return 3 if $cmd eq 'qom-get' && $args{property} eq 'downstream-ports';
        return [{ name => 'nvme-model' }] if $cmd eq 'device-list-properties';
        die "unexpected QMP command '$cmd'\n";
    });
    my @added;
    $qemu->mock(qemu_deviceadd => sub { push @added, $_[1]; });
    $qemu->mock(qemu_devicedelverify => sub {});
    $qemu->mock(qemu_deviceaddverify => sub {});
    $qemu->mock(qemu_driveadd => sub { die "must retain the named block backend\n"; });
    my $reconnected = "$volume,nvme-dock=tbdock0,nvme-dock-port=1,model=Edited";
    PVE::QemuServer::vmconfig_update_disk(
        {}, $config, 1, $vmid, $disk, $reconnected, 'x86_64', $machine,
    );
    like($added[0], qr/drive=drive-nvme0,.*nvme-model=Edited/, 'reattach with new enclosure model');
    is(scalar(@added), 1, 'only the downstream enclosure is added');
    $qemu->unmock(
        qw(vm_devices_list mon_cmd qemu_deviceadd qemu_devicedelverify qemu_deviceaddverify qemu_driveadd),
    );

    my $plain = {
        $disk => "$volume,disconnected=1",
        nvme1 => "$other_volume,nvme-controller=0",
    };
    eval {
        PVE::QemuServer::vmconfig_update_disk(
            {}, $plain, 1, $vmid, $disk, "$plain->{$disk},model=Edited", 'x86_64', $machine,
        );
    };
    is($@, "skip\n", 'a shared NVMe controller cannot apply identity while a peer uses it');
}

{
    my @monitor_calls;
    $qemu->unmock('vm_deviceunplug');
    $qemu->mock(vm_devices_list => sub { return { virtio0 => 1 }; });
    $qemu->mock(mon_cmd => sub { push @monitor_calls, [@_[1 .. $#_]]; });
    $qemu->mock(qemu_devicedelverify => sub { push @monitor_calls, ['verify absent', @_[1, 2]]; });
    PVE::QemuServer::vm_deviceunplug($vmid, { virtio0 => $volume }, 'virtio0', 1);
    is_deeply(
        \@monitor_calls,
        [['device_del', 'id', 'virtio0'], ['verify absent', 'virtio0', 15]],
        'VirtIO disconnect waits for PCI slot power-off without deleting the block node',
    );
    $qemu->unmock(qw(vm_devices_list mon_cmd qemu_devicedelverify));
    $qemu->mock(vm_deviceunplug => sub { push @calls, ['unplug', $_[2], $_[3]]; });
}

{
    my $disk = "$volume,nvme-dock=tbdock0,serial=DOCKDISK";
    my $present = {
        arch => 'x86_64',
        machine => $machine,
        kvm => 0,
        memory => 128,
        vga => 'none',
        thunderbolt0 => 'tb3-titan-ridge',
        tbdock0 => 'host=thunderbolt0,port=1',
        nvme0 => $disk,
    };
    my $disconnected = { %$present, nvme0 => "$disk,disconnected=1" };
    my $cmd = PVE::QemuServer::config_to_command(
        {}, $vmid, $disconnected, PVE::QemuServer::load_defaults(), { 'dry-run' => 1 },
    );
    ok(
        grep(/id=tbdock0,.*drive=drive-nvme0,x-dock-nvme-hotplug=on,x-nvme-disconnected=on/, @$cmd),
        'a dock with a disconnected disk remembers its backend when starting',
    );
    my $supported = 1;
    my $backend = 'drive-nvme0';
    my @changes;
    $qemu->mock(
        mon_cmd => sub {
            my (undef, $command, %opts) = @_;
            is($opts{path}, '/machine/peripheral/tbdock0', 'operate on the selected dock');
            if ($command eq 'qom-get') {
                return $supported if $opts{property} eq 'x-dock-nvme-hotplug';
                return $backend if $opts{property} eq 'drive';
            }
            if ($command eq 'qom-set') {
                push @changes, [$opts{property}, !!$opts{value}];
                return;
            }
            die "unexpected QMP command '$command'\n";
        },
    );
    $qemu->mock(qemu_devicedelverify => sub { push @calls, ['verify absent', $_[1]]; });
    $qemu->mock(qemu_deviceaddverify => sub { push @calls, ['verify attached', $_[1]]; });
    @calls = ();
    PVE::QemuServer::vmconfig_update_disk(
        {}, $present, 1, $vmid, 'nvme0', $disconnected->{nvme0}, 'x86_64', $machine,
    );
    PVE::QemuServer::vmconfig_update_disk(
        {}, $disconnected, 1, $vmid, 'nvme0', $disk, 'x86_64', $machine,
    );
    is_deeply(
        \@changes,
        [['x-nvme-disconnected', 1], ['x-nvme-disconnected', '']],
        'built-in NVMe changes only the namespace connection on the dock',
    );
    is_deeply(
        \@calls,
        [['verify absent', 'nvme0'], ['verify attached', 'nvme0']],
        'verify namespace rather than dock removal',
    );

    @changes = ();
    for my $case ([0, $backend, 'older process'], [1, 'drive-nvme1', 'different disk']) {
        ($supported, $backend, my $reason) = @$case;
        eval {
            PVE::QemuServer::vmconfig_update_disk(
                {}, $present, 1, $vmid, 'nvme0', $disconnected->{nvme0}, 'x86_64', $machine,
            );
        };
        is($@, "skip\n", "connection change remains pending ($reason)");
    }
    is_deeply(\@changes, [], 'no monitor mutation if the live disk cannot be targeted');
    $qemu->unmock(qw(mon_cmd qemu_devicedelverify qemu_deviceaddverify));
}

@calls = ();
for my $case (
    [1, $machine, 'scsi0', { scsihw => undef }, 'default LSI'],
    [1, $machine, 'scsi0', { scsihw => 'lsi' }, 'LSI 53C895A'],
    [1, $machine, 'scsi0', { scsihw => 'lsi53c810' }, 'LSI 53C810'],
    [0, $machine, 'scsi0', {}, 'hotplug disabled'],
    [1, 'pc-q35-9.2', 'virtio0', {}, 'legacy drive backend'],
    [1, $machine, 'sata0', {}, 'cold-only bus'],
    [1, $machine, 'scsi0', { boot => 'order=scsi0' }, 'active boot drive'],
    [1, $machine, 'scsi0', {}, 'simultaneous backend change', ',cache=writeback'],
    [1, $machine, 'scsi0', {}, 'simultaneous discard change', ',discard=on'],
    [1, $machine, 'usbdisk0', {}, 'simultaneous USB media change', ',removable=0'],
) {
    my ($hotplug, $version, $key, $extra, $reason, $options) = @$case;
    eval {
        PVE::QemuServer::vmconfig_update_disk(
            {},
            { scsihw => 'virtio-scsi-pci', %$extra, $key => $volume },
            $hotplug,
            $vmid,
            $key,
            "$volume,disconnected=1" . ($options // ''),
            'x86_64',
            $version,
        );
    };
    is($@, "skip\n", "connection change stays pending ($reason)");
}
is_deeply(\@calls, [], 'pending changes do not unplug or replace any drive');

my @storage_updates;
my $storage = Test::MockModule->new('PVE::Storage');
$storage->mock(volume_resize => sub { push @storage_updates, 'resize'; });
my $helpers = Test::MockModule->new('PVE::QemuServer::Helpers');
$helpers->mock(vm_running_locally => sub { 1 });
$blockdev->mock(
    mon_cmd => sub {
        my (undef, $cmd) = @_;
        return [] if $cmd eq 'query-block';
        return if $cmd eq 'block_resize';
        die "unexpected QMP command '$cmd'\n";
    },
);
$blockdev->mock(
    get_named_node => sub {
        return {
            'node-name' => 'drive-scsi0',
            drv => 'throttle',
            children => [{ child => 'file', 'node-name' => 'format-node' }],
        };
    },
);
is(
    PVE::QemuServer::Blockdev::get_node_name_below_throttle(
        { type => 'qmp', id => $vmid },
        'drive-scsi0',
        1,
    ),
    'format-node',
    'block operations find the retained named node without a frontend',
);
PVE::QemuServer::Blockdev::resize($vmid, 'drive-scsi0', {}, $volume, 2 * 1024 * 1024, 1);
is_deeply(\@storage_updates, ['resize'], 'resize of the disconnected disk keeps its live node');

$blockdev->mock(get_named_node => sub { return; });
eval { PVE::QemuServer::Blockdev::resize($vmid, 'drive-scsi0', {}, $volume, 2 * 1024 * 1024, 1); };
like($@, qr/cannot resize disconnected disk/, 'missing node is rejected before resizing');
is_deeply(\@storage_updates, ['resize'], 'failed lookup does not change the backing volume');

for my $id (qw(ide0 sata0 scsi0)) {
    for my $field ('wwn=0x5000123456789012', ($id eq 'ide0' ? 'model=Custom' : ())) {
        my $disk = 'local:900/vm-900-disk-0.raw';
        for my $pair ([$disk, "$disk,$field"], ["$disk,$field", $disk]) {
            eval {
                PVE::QemuServer::vmconfig_update_disk(
                    {}, { $id => $pair->[0] }, 1, 900, $id, $pair->[1], 'x86_64', 'pc-q35-11.0',
                );
            };
            is($@, "skip\n", "$id keeps $field pending while connected");
        }
    }
}

done_testing();
