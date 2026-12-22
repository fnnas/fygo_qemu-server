package PVE::QemuServer::DiskLayout;

use v5.36;
use utf8;

use Encode qw(encode_utf8 encode);
use File::Temp ();
use JSON qw(decode_json);
use MIME::Base64 qw(decode_base64url encode_base64url);

use PVE::Storage;
use PVE::Tools qw(run_command);
use PVE::QemuServer::Blockdev;
use PVE::QemuServer::Drive;
use PVE::QemuServer::EMMC;
use PVE::QemuServer::Monitor;
use PVE::QemuServer::QSD;

use constant MIB => 1024**2;

# Formatter, label option and maximum bytes (UTF-16 code units for Windows formats).
my %formats = (
    ext2 => ['mkfs.ext2', '-L', 16],
    ext3 => ['mkfs.ext3', '-L', 16],
    ext4 => ['mkfs.ext4', '-L', 16],
    xfs => ['mkfs.xfs', '-L', 12],
    btrfs => ['mkfs.btrfs', '-L', 255],
    f2fs => ['mkfs.f2fs', '-l', 255],
    fat12 => ['mkfs.fat', '-n', 11],
    fat16 => ['mkfs.fat', '-n', 11],
    fat32 => ['mkfs.fat', '-n', 11],
    ntfs => ['mkfs.ntfs', '-L', 128],
    exfat => ['mkfs.exfat', '-L', 11],
    swap => ['mkswap', '-L', 15],
    jfs => ['mkfs.jfs', '-L', 16],
    nilfs2 => ['mkfs.nilfs2', '-L', 80],
    reiserfs => ['mkfs.reiserfs', '-l', 16],
    minix => ['mkfs.minix', undef, 0],
    bfs => ['mkfs.bfs', '-V', 6],
    udf => ['mkfs.udf', '--label', 15],
    apfs => ['mkapfs', '-L', 255],
    squashfs => ['/usr/bin/mksquashfs', undef, 0],
    erofs => ['/usr/bin/mkfs.erofs', '-L', 15],
    cramfs => ['mkfs.cramfs', '-n', 16],
);

my %readonly = (
    squashfs => ['SquashFS', '压缩只读文件系统，适合 LiveCD、安装介质和嵌入式系统。文件按块压缩，读取时按需解压，节省存储空间。'],
    erofs => ['EROFS', '增强型只读文件系统，支持透明压缩和随机读取，常用于 Android 系统分区和只读系统镜像。'],
    cramfs => ['CramFS', '适用于资源受限设备的压缩只读文件系统。单个文件须小于 16 MiB，传统镜像容量约为 256 MiB。'],
);

my sub tool($fs) {
    my $cmd = $formats{$fs}->[0];
    return $cmd =~ m{^/} ? $cmd : "/usr/sbin/$cmd";
}

sub capabilities() {
    return {
        fuse => (-c '/dev/fuse' && -w '/dev/fuse' && -x '/usr/bin/qemu-storage-daemon') ? 1 : 0,
        partition => -x '/usr/sbin/sfdisk' ? 1 : 0,
        formats => { map { $_ => (-x tool($_) ? $formats{$_}->[2] : -1) } keys %formats },
    };
}

my sub check_fields($obj, @keys) {
    die "expected an object\n" if ref($obj) ne 'HASH';
    my %allowed = map { $_ => 1 } @keys;
    for my $key (keys %$obj) {
        die "unexpected disk layout property '$key'\n" if !$allowed{$key};
        die "invalid value for '$key'\n"
            if !defined($obj->{$key})
            || ($key ne 'parts' && (ref($obj->{$key}) || $obj->{$key} =~ /[\p{Cc}]/));
    }
}

my sub check_fs($p, $size, $sector, $caps) {
    my $fs = $p->{fs} // '';
    my $label = $p->{label} // '';
    return if $fs eq 'none' && $label eq '';
    die "invalid file system or label\n" if !$formats{$fs};
    die "missing formatter for $fs (" . tool($fs) . ")\n" if $caps && $caps->{formats}->{$fs} < 0;
    my $len =
        $fs =~ /^(ntfs|exfat|udf)$/
        ? length(encode('UTF-16LE', $label)) / 2
        : length(encode_utf8($label));
    die "invalid or too long $fs label\n"
        if $len > $formats{$fs}->[2]
        || ($fs =~ /^fat/ && $label =~ /[^a-zA-Z0-9 _.-]/)
        || ($fs eq 'xfs' && $label =~ /\s/);
    die "$fs requires 512 byte logical sectors\n"
        if $sector != 512 && $fs =~ /^(bfs|minix|cramfs)$/;
    die "Btrfs requires at least 16 MiB\n" if $fs eq 'btrfs' && $size < 16 * MIB;
    # Keep in sync with DiskLayout.js. ext3 silently loses its journal below
    # 2048 blocks. GPT's backup table can leave a fractional MiB at the end.
    my %minimum = (
        ext3 => ($sector == 4096 ? 8 : 2) * MIB,
        f2fs => 44 * MIB,
        jfs => 16 * MIB,
        nilfs2 => 128 * MIB + 4096,
        reiserfs => 32 * MIB + 81920,
        exfat => 2 * MIB + 16384,
        ntfs => MIB + $sector,
        fat16 => $sector == 4096 ? 64 * MIB : 8 * MIB + 16384,
    );
    die "$fs requires at least $minimum{$fs} bytes\n"
        if defined($minimum{$fs}) && $size < $minimum{$fs};
    die "XFS requires at least 300 MiB\n" if $fs eq 'xfs' && $size < 300 * MIB;
    die "BFS exceeds 32-bit file offsets\n" if $fs eq 'bfs' && $size > 4096 * MIB;
    die "FAT12 volume too large\n" if $fs eq 'fat12' && $size >= 524288 * $sector;
    die "FAT16 volume too large\n" if $fs eq 'fat16' && $size >= 8388608 * $sector;
    die "FAT32 volume too small\n" if $fs eq 'fat32' && $size < 66560 * $sector;
}

my sub position($value, $bytes, $last = undef) {
    die "expected MiB, GiB or percentage\n"
        if !defined($value) || $value !~ /\A(\d{1,12}(?:\.\d{1,6})?)(MiB|GiB|%)\z/;
    my ($n, $unit) = ($1, $2);
    die "percentage exceeds 100\n" if $unit eq '%' && $n > 100;
    if (defined($last) && $unit eq '%') {
        return MIB if $n == 0;
        return $last if $n == 100;
    }
    return int($n * ($unit eq '%' ? $bytes / MIB / 100 : $unit eq 'GiB' ? 1024 : 1)) * MIB;
}

my sub partition_type($p, $gpt) {
    my $fs = $p->{fs};
    my $type = $p->{type};
    if ($gpt) {
        if (defined($type)) {
            die "invalid GPT partition type GUID\n"
                if $type !~ /\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/i
                || $type !~ /[1-9a-f]/i;
            return $type;
        }
        return '0657fd6d-a4ab-43c4-84e5-0933c84b4f4f' if $fs eq 'swap';
        return '7c3457ef-0000-11aa-aa11-00306543ecac' if $fs eq 'apfs';
        return 'ebd0a0a2-b9e5-4433-87c0-68b6b72699c7' if $fs =~ /^(fat|ntfs|exfat|udf)/;
        return '0fc63daf-8483-4772-8e79-3d69d8477de4';
    }
    if (defined($type)) {
        die "invalid or reserved MBR type\n"
            if $type !~ /\A[0-9a-f]{2}\z/i || $type =~ /^(00|05|0f|85|ee)$/i;
        return $type;
    }
    my %dos = (
        swap => '82',
        fat12 => '01',
        fat16 => '0e',
        fat32 => '0c',
        exfat => '07',
        ntfs => '07',
        udf => '07',
        minix => '81',
        apfs => 'af',
    );
    return $dos{$fs} // '83';
}

# Byte intervals are half open. Adjacent percentage boundaries round identically.
sub plan($drive, $encoded, $bytes, $caps = undef) {
    my $json = decode_base64url($encoded);
    die "invalid init-layout encoding\n" if encode_base64url($json) ne $encoded;
    my $layout = decode_json($json);
    die "expected disk layout object\n" if ref($layout) ne 'HASH';
    my $mode = $layout->{mode} // '';
    my $offset = 0;
    my $sector = $drive->{logical_block_size} // 512;
    die "unsupported logical sector size\n" if $sector != 512 && $sector != 4096;
    die "cannot preformat NVMe ZNS or metadata namespaces\n"
        if $drive->{zoned} || $drive->{ms} || $drive->{pi};

    if ($drive->{interface} eq 'emmc') {
        my $user = PVE::QemuServer::EMMC::validate_size($drive, $bytes);
        $offset = $bytes - $user;
        $bytes = $user;
    }
    die "invalid disk size\n" if $bytes <= 0 || $bytes % $sector;
    die "QEMU FUSE export unavailable\n" if $caps && !$caps->{fuse};
    my $result = { offset => $offset, size => $bytes, sector => $sector, parts => [] };
    if ($mode eq 'whole') {
        check_fields($layout, qw(mode fs label));
        die "choose a filesystem for whole disk\n" if ($layout->{fs} // '') eq 'none';
        check_fs($layout, $bytes, $sector, $caps);
        push $result->{parts}->@*, { %$layout, start => 0, size => $bytes };
        return $result;
    }
    check_fields($layout, qw(mode parts));
    die "expected whole, gpt or mbr\n" if $mode ne 'gpt' && $mode ne 'mbr';
    die "missing sfdisk\n" if $caps && !$caps->{partition};
    my $gpt = $mode eq 'gpt';
    die "MBR disk exceeds 32-bit LBA range\n" if !$gpt && $bytes / $sector > 2**32;
    my $last = $bytes - ($gpt ? 16384 + $sector : 0);
    my $parts = $layout->{parts};
    die "expected 1 to 128 partitions\n" if ref($parts) ne 'ARRAY' || !@$parts || @$parts > 128;
    my ($next, $primary, $logical, $active) = (MIB, 0, 0, 0);
    my (@entries, $extended);

    for my $p (@$parts) {
        check_fields($p, qw(start end size fs label type), $gpt ? ('name') : ('logical', 'active'));
        die "specify exactly one of end or size\n" if exists($p->{end}) == exists($p->{size});
        die "invalid MBR flags\n" if grep { ($_ // 0) !~ /\A[01]\z/ } $p->@{qw(logical active)};
        my $is_logical = $p->{logical};
        my $start = position($p->{start}, $bytes, $last);
        my $end =
            defined($p->{size}) ? $start + position($p->{size}, $bytes)
            : position($p->{end}, $bytes, $last);
        die "overlapping, empty or out-of-range partition\n"
            if $start < $next || $end <= $start || $end > $last;
        my $size = $end - $start;
        check_fs($p, $size, $sector, $caps);
        my $type = partition_type($p, $gpt);
        my $id;

        if ($is_logical) {
            die "logical partitions must be contiguous in the list\n"
                if $extended && !$entries[-1]->{logical};
            die "leave 1 MiB before each logical partition for its EBR\n" if $start < $next + MIB;
            if (!$extended) {
                $extended = { id => ++$primary, start => $start - MIB, type => '0f' };
                push @entries, $extended;
            }
            $extended->{size} = $end - $extended->{start};
            $id = 4 + ++$logical;
        } else {
            $id = ++$primary;
        }
        die "MBR allows at most four primary entries including the extended partition\n"
            if !$gpt && $primary > 4;
        die "only one primary partition can be active\n"
            if $p->{active} && ($is_logical || ++$active > 1);
        my $name = $p->{name} // '';
        die "invalid GPT partition name\n"
            if length(encode('UTF-16LE', $name)) > 72 || $name =~ /["\\]/;
        my $entry = { %$p, id => $id, start => $start, size => $size, type => $type };
        push @entries, $entry;
        push $result->{parts}->@*, $entry;
        $next = $end;
    }
    my $script = $gpt ? "label: gpt\n" : "label: dos\n";
    for my $p (sort { $a->{id} <=> $b->{id} } @entries) {
        $script .= sprintf(
            "%d: start=%d,size=%d,type=%s",
            $p->{id},
            $p->{start} / $sector,
            $p->{size} / $sector,
            $p->{type},
        );
        $script .= qq(,name="$p->{name}") if length($p->{name} // '');
        $script .= ',bootable' if $p->{active};
        $script .= "\n";
    }
    $result->{script} = encode_utf8($script);
    return $result;
}

sub validate_request($drive) {
    die "init-layout requires a new empty data disk\n"
        if $drive->{'import-from'}
        || PVE::QemuServer::Drive::drive_is_cdrom($drive)
        || $drive->{file} !~ $PVE::QemuServer::Drive::NEW_DISK_RE
        || $3 <= 0;
    my $size = PVE::Tools::convert_size($3, 'gb' => 'kb') * 1024;
    plan($drive, $drive->{'init-layout'}, $size);
}

my sub format_fs($path, $p, $sector) {
    my $fs = $p->{fs};
    my $label = encode_utf8($p->{label} // '');
    my $flag = $formats{$fs}->[1];
    my @label = length($label) ? ($flag, $label) : ();
    my @cmd = (tool($fs));
    if ($readonly{$fs}) {
        my ($name, $description) = $readonly{$fs}->@*;
        my $dir = File::Temp->newdir();
        mkdir "$dir/root" or die "mkdir: $!\n";
        mkdir "$dir/root/$name" or die "mkdir: $!\n";
        PVE::Tools::file_set_contents(
            "$dir/root/readme.txt",
            encode_utf8("$name\n\n$description\n\n本文件系统为只读镜像。可以浏览目录和读取文件，不能直接新增、修改或删除文件。\n"),
        );
        if ($fs eq 'squashfs') {
            push @cmd, "$dir/root", "$dir/image", qw(-noappend -processors 1 -no-progress);
        } elsif ($fs eq 'erofs') {
            push @cmd, @label, "$dir/image", "$dir/root";
        } else {
            push @cmd, @label, "$dir/root", "$dir/image";
        }
        run_command(\@cmd, quiet => 1);
        die "$fs image exceeds selected range\n" if -s "$dir/image" > $p->{size};
        run_command(['dd', "if=$dir/image", "of=$path", 'conv=notrunc,fsync', 'status=none']);
        return;
    }
    my %options = (
        xfs => ['-f', '-K', '-s', "size=$sector"],
        # btrfs-progs 6.14 needs 109 MiB for separate data and metadata groups.
        btrfs => [qw(-f -K), $p->{size} < 109 * MIB ? ('--mixed') : ()],
        f2fs => ['-f', '-t', '0', '-w', $sector],
        ntfs =>
            ['-F', '-Q', '-H', '255', '-S', '63', '-s', $sector, '-p', int($p->{start} / $sector)],
        exfat => ['-s', $sector],
        swap => ['-f'],
        jfs => ['-q'],
        nilfs2 => [qw(-f -K)],
        reiserfs => [qw(-f -f -q)],
        minix => ['-3'],
        udf => ["--blocksize=$sector", '--media-type=hd'],
    );
    push @cmd, $options{$fs}->@* if $options{$fs};
    push @cmd, '-F', '-E', 'nodiscard' if $fs =~ /^ext/;
    push @cmd, '-b', $sector if $fs =~ /^ext/ && $sector == 4096;
    push @cmd, '-F', $1, '-S', $sector, '-h', int($p->{start} / $sector) if $fs =~ /^fat(\d+)$/;
    push @cmd, @label, $path;
    # PVE resets the subprocess locale. mkfs.exfat decodes labels via LC_CTYPE.
    unshift @cmd, '/usr/bin/env', 'LC_ALL=C.UTF-8';
    run_command(\@cmd, quiet => 1, input => '', errmsg => "creating $fs failed");
}

# Each writer sees only its own byte range. Drop the writable view before opening
# the next one. The daemon is dedicated to this allocation, never a running TPM.
my sub with_view($id, $node, $offset, $size, $callback) {
    my $dir = File::Temp->newdir();
    my $path = "$dir/disk";
    PVE::Tools::file_set_contents($path, '', 0600);
    PVE::QemuServer::Monitor::qsd_cmd(
        $id, 'blockdev-add',
        driver => 'raw',
        'node-name' => 'range',
        file => $node,
        offset => 0 + $offset,
        size => 0 + $size,
    );
    PVE::QemuServer::Monitor::qsd_cmd(
        $id, 'block-export-add',
        type => 'fuse',
        id => 'layout',
        'node-name' => 'range',
        mountpoint => $path,
        writable => JSON::true,
        growable => JSON::false,
        'allow-other' => 'off',
    );
    my $ok = eval {
        die "incorrect FUSE export size\n" if (-s $path // -1) != $size;
        $callback->($path);
        1;
    };
    my $err = $@;
    PVE::QemuServer::Monitor::qsd_cmd($id, 'block-export-del', id => 'layout', mode => 'hard');
    for (1 .. 100) {
        last if !scalar(PVE::QemuServer::Monitor::qsd_cmd($id, 'query-block-exports')->@*);
        select(undef, undef, undef, 0.02);
    }
    PVE::QemuServer::Monitor::qsd_cmd($id, 'blockdev-del', 'node-name' => 'range');
    die $err if !$ok;
}

sub write_layout($id, $node, $layout) {
    my ($offset, $size, $sector) = $layout->@{qw(offset size sector)};
    if ($layout->{script}) {
        with_view(
            $id,
            $node,
            $offset,
            $size,
            sub($path) {
                my @cmd = (
                    '/usr/sbin/sfdisk',
                    '--sector-size',
                    $sector,
                    '--no-reread',
                    '--no-tell-kernel',
                    '--quiet',
                    '--wipe',
                    'always',
                    '--wipe-partitions',
                    'never',
                );
                run_command(
                    [@cmd, $path],
                    input => $layout->{script},
                    errmsg => 'partitioning failed',
                );
                my $data = '';
                run_command([@cmd, '--json', $path], outfunc => sub { $data .= $_[0] });
                my $actual = decode_json($data)->{partitiontable}->{partitions};
                for my $p ($layout->{parts}->@*) {
                    my ($match) = grep {
                        $_->{start} * $sector == $p->{start}
                            && $_->{size} * $sector == $p->{size}
                    } @$actual;
                    die "partition $p->{id} does not match requested range\n" if !$match;
                    # Some sfdisk versions silently drop names containing non-BMP
                    # characters. Check the written table before formatting any data.
                    die "partition $p->{id} name was not preserved by sfdisk\n"
                        if defined($p->{name}) && ($match->{name} // '') ne $p->{name};
                }
            },
        );
    }
    for my $p ($layout->{parts}->@*) {
        next if $p->{fs} eq 'none';
        with_view(
            $id,
            $node,
            $offset + $p->{start},
            $p->{size},
            sub($path) {
                format_fs($path, $p, $sector);
            },
        );
    }
}

sub initialize($storecfg, $vmid, $drive, $encoded) {
    my $volid = $drive->{file};
    PVE::Storage::activate_volumes($storecfg, [$volid]);
    my $size = PVE::Storage::volume_size_info($storecfg, $volid);
    my $layout = plan($drive, $encoded, $size, capabilities());
    my $id = "vm-$vmid-layout-$$";
    PVE::QemuServer::QSD::start($id);
    eval {
        my $target = { $drive->%{qw(file interface index)} };
        $target->{format} = $drive->{format} if $drive->{format};
        my ($node) = PVE::QemuServer::Blockdev::attach($storecfg, $id, $target, { qsd => 1 });
        write_layout($id, $node, $layout);
    };
    my $err = $@;
    PVE::QemuServer::QSD::quit($id);
    die "initializing disk '$volid' failed: $err" if $err;
}

1;
