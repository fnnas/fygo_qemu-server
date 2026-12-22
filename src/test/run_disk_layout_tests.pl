#!/usr/bin/perl

use v5.36;
use utf8;
use Test::More;
use JSON qw(encode_json);
use MIME::Base64 qw(encode_base64url);
use PVE::API2::Qemu;
use PVE::QemuServer::DiskLayout;

sub layout($obj) {
    return encode_base64url(encode_json($obj));
}

my $mib = 1024**2;
my $drive = { interface => 'scsi', file => 'local:1' };
my $whole = layout({ mode => 'whole', fs => 'ext4', label => '整盘' });
for my $key (qw(ide0 sata0 scsi0 virtio0 nvme0 emmc0 sdcard0 usbdisk0)) {
    my $str = "local:1,init-layout=$whole";
    my $parsed = PVE::QemuServer::Drive::parse_drive($key, $str, 1);
    ok($parsed, "$key accepts allocation layout");
    is(PVE::QemuServer::Drive::print_drive($parsed, 1), $str, "$key layout round trip");
    ok(!PVE::QemuServer::Drive::parse_drive($key, $str), "$key persistent schema rejects layout");
    PVE::QemuServer::DiskLayout::validate_request($parsed);
}
for my $override (
    { file => 'local:100/vm-100-disk-0.raw' },
    { file => 'local:0' },
    { file => '/dev/sda' },
    { 'import-from' => 'local:source' },
    { media => 'cdrom' },
    { zoned => 1 },
    { ms => 8 },
) {
    eval {
        PVE::QemuServer::DiskLayout::validate_request(
            { %$drive, %$override, 'init-layout' => $whole },
        );
    };
    ok($@, 'reject non-empty, special or unsupported target');
}
my $emmc = PVE::QemuServer::DiskLayout::plan(
    {
        interface => 'emmc',
        'boot-partition-size' => 4 * $mib,
        'rpmb-partition-size' => 2 * $mib,
    },
    $whole,
    1034 * $mib,
);
is($emmc->{offset}, 10 * $mib, 'exclude both boot regions and RPMB');
is($emmc->{size}, 1024 * $mib, 'whole-disk filesystem spans only eMMC user area');
ok(!exists($emmc->{script}), 'no partition table for whole disk');
is($emmc->{parts}->[0]->{label}, '整盘', 'UTF-8 label');
my $gpt = layout({
    mode => 'gpt',
    parts => [
        { start => '0%', end => '50%', fs => 'none', name => 'Reserve' },
        { start => '50%', end => '100%', fs => 'ext4', label => 'Root' },
    ],
});
for my $sector (512, 4096) {
    my $disk = PVE::QemuServer::DiskLayout::plan(
        { interface => 'nvme', logical_block_size => $sector },
        $gpt,
        1024 * $mib,
    );
    is($disk->{parts}->[0]->{start}, $mib, 'first usable aligned offset');
    is($disk->{parts}->[1]->{size}, 512 * $mib - 16384 - $sector, 'backup GPT excluded');
    like($disk->{script}, qr/name="Reserve"/, 'named unformatted partition');
}
my $decimal = layout({
    mode => 'gpt',
    parts => [{ start => '0.0%', end => '100.00%', fs => 'none' }],
});
my $range = PVE::QemuServer::DiskLayout::plan($drive, $decimal, 1024 * $mib);
is($range->{parts}->[0]->{start}, $mib, 'decimal zero skips partition table');
is($range->{parts}->[0]->{size}, 1023 * $mib - 16384 - 512, 'decimal 100 reserves GPT tail');

my $mbr = layout({
    mode => 'mbr',
    parts => [
        { start => '1MiB', size => '127MiB', fs => 'none', active => 1, type => 'ef' },
        { start => '129MiB', end => '50%', fs => 'exfat', logical => 1 },
        { start => '513MiB', end => '100%', fs => 'none', logical => 1 },
    ],
});
my $disk = PVE::QemuServer::DiskLayout::plan($drive, $mbr, 1024 * $mib);
like($disk->{script}, qr/type=ef,bootable/, 'active primary with custom type');
like($disk->{script}, qr/^2: start=262144,size=1835008,type=0f$/m, 'extended partition range');
like($disk->{script}, qr/^5: .*type=07\n6: /m, 'logical numbering');

for my $size (15, 16, 101, 108, 109) {
    my $request = layout({
        mode => 'mbr',
        parts => [{ start => '1MiB', size => "${size}MiB", fs => 'btrfs' }],
    });
    my $plan = eval { PVE::QemuServer::DiskLayout::plan($drive, $request, 1024 * $mib) };
    if ($size < 16) {
        like($@, qr/Btrfs requires at least 16 MiB/, 'reject undersized mixed block groups');
    } else {
        is($plan->{parts}->[0]->{size}, $size * $mib, "keep $size MiB Btrfs partition size");
    }
}

for my $sector (512, 4096) {
    my %limits = (
        ext3 => $sector == 512 ? 2 : 8,
        fat16 => $sector == 512 ? 9 : 64,
        f2fs => 44, jfs => 16, nilfs2 => 129, reiserfs => 33, ntfs => 2, exfat => 3,
    );
    for my $fs (sort keys %limits) {
        my $req = layout({ mode => 'whole', fs => $fs });
        my $dev = { interface => 'nvme', logical_block_size => $sector };
        my $min = $limits{$fs};
        eval { PVE::QemuServer::DiskLayout::plan($dev, $req, ($min - 1) * $mib) };
        like($@, qr/requires at least/, "$fs rejects short volume on $sector");
        ok(PVE::QemuServer::DiskLayout::plan($dev, $req, $min * $mib), "$fs on $sector");
    }
}

for my $bad (
    { mode => 'whole', fs => 'none' },
    { mode => 'whole', fs => 'invalid' },
    { mode => 'whole', fs => 'ext4', label => '12345678901234567' },
    { mode => 'whole', fs => 'ext4', cmd => 'not-a-field' },
    { mode => 'gpt', parts => [] },
    (
        map { {
            mode => 'gpt',
            parts => [{ start => '1MiB', end => '50%', fs => 'none', %$_ }],
        } } { start => '60%' },
        { type => '83' },
        { name => "a\nb" },
        { end => '2GiB' },
        { size => '1MiB' },
        { label => 'bad' },
    ),
    {
        mode => 'mbr',
        parts => [{ start => '1MiB', end => '100%', logical => 1, fs => 'none' }],
    },
    {
        mode => 'mbr',
        parts => [{ start => '1MiB', end => '100%', type => '05', fs => 'none' }],
    },
) {
    eval { PVE::QemuServer::DiskLayout::plan($drive, layout($bad), 1024 * $mib) };
    ok($@, 'invalid layout rejected');
}
{
    no warnings 'redefine';
    my $entry = { start => '1MiB', size => '8MiB', fs => 'none', name => '数据📀' };
    my $plan = PVE::QemuServer::DiskLayout::plan(
        $drive, layout({ mode => 'gpt', parts => [$entry] }), 32 * $mib,
    );
    my $written = { start => 2048, size => 16384 };
    local *PVE::QemuServer::Monitor::qsd_cmd = sub ($id, $cmd, %opts) {
        truncate($opts{mountpoint}, 32 * $mib) or die $! if $cmd eq 'block-export-add';
        return [];
    };
    local *PVE::QemuServer::DiskLayout::run_command = sub ($cmd, %opts) {
        return if !$opts{outfunc};
        $opts{outfunc}->(encode_json({ partitiontable => { partitions => [$written] } }));
    };
    for my $name (undef, '数据', $entry->{name}) {
        $written->{name} = $name;
        eval { PVE::QemuServer::DiskLayout::write_layout(900, 'file', $plan) };
        if (defined($name) && $name eq $entry->{name}) {
            is($@, '', 'accept a complete Unicode partition name');
        } else {
            like($@, qr/name was not preserved/, 'reject a lost or truncated partition name');
        }
    }
}
done_testing();
