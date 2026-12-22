package PVE::QemuServer::DriveDevice;

use strict;
use PVE::QemuServer::DiskHealth;
use warnings;

use URI::Escape;

use PVE::QemuServer::Drive qw (drive_is_cdrom);
use PVE::QemuServer::Helpers qw(kvm_user_version min_version);
use PVE::QemuServer::Machine;
use PVE::QemuServer::NVMe;
use PVE::QemuServer::PCI qw(print_pci_addr);

use base qw(Exporter);

# Double commas in a value so QEMU's argv parser keeps the value intact
# instead of treating the comma as a field separator. The 'urlencoded'
# format used for serial= and model= permits encoded commas in the input
# which the uri_unescape calls below decode to a raw comma.
sub _escape_qemu_arg_value {
    my ($value) = @_;
    $value =~ s/,/,,/g;
    return $value;
}

our @EXPORT_OK = qw(
    print_drivedevice_full
    scsihw_infos
);

sub scsihw_infos {
    my ($scsihw, $drive_index) = @_;

    my $maxdev = 0;

    if (!$scsihw || ($scsihw =~ m/^lsi/)) {
        $maxdev = 7;
    } elsif ($scsihw && ($scsihw eq 'virtio-scsi-single')) {
        $maxdev = 1;
    } else {
        $maxdev = 256;
    }

    my $controller = int($drive_index / $maxdev);
    my $controller_prefix =
        ($scsihw && $scsihw eq 'virtio-scsi-single')
        ? "virtioscsi"
        : "scsihw";

    return ($maxdev, $controller, $controller_prefix);
}

# Gets the maximum scsihw index that will be used
sub get_max_scsihw_index {
    my ($conf) = @_;

    my $max_index = 0;

    for (my $i = 0; $i < $PVE::QemuServer::Drive::MAX_SCSI_DISKS; $i++) {
        next if !defined($conf->{"scsi$i"});
        my (undef, $index, $prefix) = scsihw_infos($conf->{scsihw}, $i);
        last if $prefix ne 'scsihw'; # must be the same for all

        if ($index > $max_index) {
            $max_index = $index;
        }
    }

    return $max_index;
}

sub print_drivedevice_full {
    my ($storecfg, $conf, $vmid, $drive, $arch, $machine_type) = @_;

    my $device = '';
    my $maxdev = 0;

    my $machine_version =
        PVE::QemuServer::Machine::extract_version($machine_type, kvm_user_version());
    my $has_write_cache = 1; # whether the device has a 'write-cache' option

    my $drive_id = PVE::QemuServer::Drive::get_drive_id($drive);
    if ($drive->{interface} eq 'emmc' || $drive->{interface} eq 'sdcard') {
        if ($conf->{template}) {
            # Templates run paused for backups only. SD/eMMC need a writable backend,
            # so use an unused virtio frontend for accessing the read-only base image.
            my $pciaddr = print_pci_addr("sdhci-$drive_id", $arch);
            return "virtio-blk-pci,id=$drive_id,drive=drive-$drive_id$pciaddr";
        }
        my $sdcard = $drive->{interface} eq 'sdcard';
        my $type = $sdcard ? 'sd-card' : 'emmc';
        my $device = "$type,id=$drive_id,drive=drive-$drive_id,bus=pci.4/sdhci-$drive_id/sd-bus";
        my @options =
            $sdcard
            ? qw(cid)
            : qw(boot-partition-size rpmb-partition-size boot-config auth-key cid);
        for my $option (@options) {
            $device .= ",$option=$drive->{$option}" if defined($drive->{$option});
        }
        $device .= ",spec_version=$drive->{'sd-spec-version'}"
            if $sdcard && defined($drive->{'sd-spec-version'});
        $device .= PVE::QemuServer::DiskHealth::options($drive);
        # SD/eMMC frontends have no serial, write-cache or block error properties.
        # SD boot priority belongs to the dedicated SDHCI controller.
        return $device;
    }

    if ($drive->{interface} eq 'virtio') {
        my $pciaddr = print_pci_addr("$drive_id", $arch);
        $device = 'virtio-blk-pci';
        # for the switch to -blockdev, there is no blockdev for 'none'
        if (!min_version($machine_version, 10, 0) || $drive->{file} ne 'none') {
            $device .= ",drive=drive-$drive_id";
        }
        $device .= ",id=${drive_id}${pciaddr}";
        $device .= ",iothread=iothread-$drive_id" if $drive->{iothread};
    } elsif ($drive->{interface} eq 'scsi') {

        my ($maxdev, $controller, $controller_prefix) =
            scsihw_infos($conf->{scsihw}, $drive->{index});
        my $unit = $drive->{index} % $maxdev;

        my $device_type =
            PVE::QemuServer::Drive::get_scsi_device_type($drive, $storecfg, $machine_version);

        die "health overrides require scsi-hd\n" if $drive->{health} && $device_type ne 'hd';
        if (!$conf->{scsihw} || $conf->{scsihw} =~ m/^lsi/ || $conf->{scsihw} eq 'pvscsi') {
            $device = "scsi-$device_type,bus=$controller_prefix$controller.0,scsi-id=$unit";
        } else {
            $device = "scsi-$device_type,bus=$controller_prefix$controller.0,channel=0,scsi-id=0"
                . ",lun=$drive->{index}";
        }
        # for the switch to -blockdev, there is no blockdev for 'none'
        if (!min_version($machine_version, 10, 0) || $drive->{file} ne 'none') {
            $device .= ",drive=drive-$drive_id";
        }
        $device .= ",id=$drive_id";

        # For the switch to -blockdev, the SCSI device ID needs to be explicitly specified. Note
        # that only ide-cd and ide-hd have a 'device_id' option.
        if (
            min_version($machine_version, 10, 0) && ($device_type eq 'cd' || $device_type eq 'hd')
        ) {
            $device .= ",device_id=drive-${drive_id}";
        }

        if ($drive->{ssd} && ($device_type eq 'block' || $device_type eq 'hd')) {
            $device .= ",rotation_rate=1";
        }
        $device .= ",wwn=$drive->{wwn}" if $drive->{wwn};

        # only scsi-hd and scsi-cd support passing vendor and product information and have a
        # 'write-cache' option
        if ($device_type eq 'hd' || $device_type eq 'cd') {
            if (my $vendor = $drive->{vendor}) {
                $device .= ",vendor=$vendor";
            }
            if (my $product = $drive->{product}) {
                $device .= ",product=$product";
            }

            $has_write_cache = 1;
        } else {
            $has_write_cache = 0;
        }

    } elsif ($drive->{interface} eq 'ide' || $drive->{interface} eq 'sata') {
        my $maxdev = ($drive->{interface} eq 'sata') ? $PVE::QemuServer::Drive::AHCI_PORTS : 2;
        my $controller = int($drive->{index} / $maxdev);
        my $unit = $drive->{index} % $maxdev;

        # machine type q35 only supports unit=0 for IDE rather than 2 units. This wasn't handled
        # correctly before, so e.g. index=2 was mapped to controller=1,unit=0 rather than
        # controller=2,unit=0. Note that odd indices never worked, as they would be mapped to
        # unit=1, so to keep backwards compat for migration, it suffices to keep even ones as they
        # were before. Move odd ones up by 2 where they don't clash.
        if (PVE::QemuServer::Machine::machine_type_is_q35($conf) && $drive->{interface} eq 'ide') {
            $controller += 2 * ($unit % 2);
            $unit = 0;
        }

        my $device_type = ($drive->{media} && $drive->{media} eq 'cdrom') ? "cd" : "hd";

        # With ide-hd, the inserted block node needs to be marked as writable too, but -blockdev
        # will complain if it's marked as writable but the actual backing device is read-only (e.g.
        # read-only base LV). IDE/SATA do not support being configured as read-only, the most
        # similar is using ide-cd instead of ide-hd, with most of the code and configuration shared
        # in QEMU. Since a template is never actually started, the front-end device is never
        # accessed. The backup only accesses the inserted block node, so it does not matter for the
        # backup if the type is 'ide-cd' instead.
        $device_type = 'cd' if $conf->{template};

        $device = "ide-$device_type";
        if (my $address = PVE::QemuServer::Machine::custom_sata_address($conf, $drive_id)) {
            $device .= $address;
        } elsif ($drive->{interface} eq 'ide') {
            $device .= ",bus=ide.$controller,unit=$unit";
        } else {
            $device .= ",bus=ahci$controller.$unit";
        }
        if (!min_version($machine_version, 10, 0) || $drive->{file} ne 'none') {
            $device .= ",drive=drive-$drive_id";
        }
        $device .= ",id=$drive_id";

        if ($device_type eq 'hd') {
            if (my $model = $drive->{model}) {
                $model = _escape_qemu_arg_value(URI::Escape::uri_unescape($model));
                $device .= ",model=$model";
            }
            if ($drive->{ssd}) {
                $device .= ",rotation_rate=1";
            }
        }
        $device .= ",wwn=$drive->{wwn}" if $drive->{wwn};
    } elsif ($drive->{interface} eq 'nvme') {
        if (PVE::QemuServer::NVMe::has_explicit_namespace($conf, $drive)) {
            return PVE::QemuServer::NVMe::namespace_device($conf, $vmid, $drive, $arch);
        }
        my $pciaddr = print_pci_addr($drive_id, $arch);
        $pciaddr = PVE::QemuServer::Machine::custom_nvme_pci_address(
            $conf,
            $drive->{'nvme-slot'} // $drive->{index},
        ) // $pciaddr;
        $device = "nvme,id=$drive_id,drive=drive-$drive_id$pciaddr";
        $device .= PVE::QemuServer::NVMe::controller_options($drive);
    } elsif ($drive->{interface} eq 'usbdisk') {
        my ($bus, $port) = PVE::QemuServer::Board::usb_target($drive);
        $device = "usb-storage,id=$drive_id,drive=drive-$drive_id,bus=$bus.0,port=$port";
        $device .= ',removable=' . (($drive->{removable} // 1) ? 'on' : 'off');
        if (defined(my $model = $drive->{model})) {
            $model = _escape_qemu_arg_value(URI::Escape::uri_unescape($model));
            $device .= ",model=$model";
        }
    } else {
        die "unsupported interface type";
    }

    $device .= ",bootindex=$drive->{bootindex}" if $drive->{bootindex};

    my $board_serial;
    if (($drive->{interface} eq 'sata' || $drive->{interface} eq 'ide')
        && PVE::QemuServer::Machine::machine_type_is_custom($conf)) {
        my $board = PVE::QemuServer::Board::resolve({ %$conf, $drive_id => $conf->{$drive_id} // 'none' });
        my $port = $board->{drives}->{$drive_id};
        if ($port && (my $slot = $board->{slots}->{$port->{controller}})) {
            $board_serial = $slot->[1] . '-P' . $port->{port};
        }
    }
    if (defined(my $serial = $drive->{serial})) {
        $serial = _escape_qemu_arg_value(URI::Escape::uri_unescape($serial));
        $device .= ",serial=$serial";
    } elsif ($board_serial) {
        $device .= ",serial=$board_serial";
    } elsif ($drive->{interface} eq 'nvme' || $drive->{interface} eq 'usbdisk') {
        my $serial = $drive->{interface} eq 'nvme'
            ? PVE::QemuServer::Machine::custom_nvme_serial($conf, $drive->{'nvme-slot'} // $drive->{index})
            : undef;
        $device .= ',serial=' . ($serial // $drive_id);
    }

    if (min_version($machine_version, 10, 0)) { # for the switch to -blockdev
        if (!drive_is_cdrom($drive) && $has_write_cache) {
            my $write_cache = 'on';
            if (my $cache = $drive->{cache}) {
                $write_cache = 'off' if $cache eq 'writethrough' || $cache eq 'directsync';
            }
            $device .= ",write-cache=$write_cache";
        }
        for my $o (qw(rerror werror)) {
            $device .= ",$o=$drive->{$o}" if defined($drive->{$o});
        }
    }

    $device .= PVE::QemuServer::DiskHealth::options($drive)
        if $drive->{interface} ne 'nvme';
    return $device;
}

1;
