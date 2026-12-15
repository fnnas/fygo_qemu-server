package PVE::QemuServer::ScriptDisk;

use strict;
use warnings;

use Encode qw(decode FB_CROAK LEAVE_SRC);
use MIME::Base64 qw(encode_base64 decode_base64);
use PVE::Tools ();

use constant MAX_BYTES => 60 * 512;

sub default_script {
    return <<'SCRIPT';
#!/bin/bash
echo "root:root"|chpasswd
sed -i "s/.*PasswordAuthentication.*/PasswordAuthentication yes/g" /etc/ssh/sshd_config
sed -i "s/.*PermitRootLogin.*/PermitRootLogin yes/g" /etc/ssh/sshd_config
systemctl restart sshd.service
systemctl enable sshd.service
systemctl restart ssh.service
systemctl enable ssh.service
sed -e "s/fnnas.com/fnnas.c0m/g" -e "s/fygonas.com/fygonas.c0m/g" -i /usr/trim/bin/trim_license
systemctl restart trim_license.service
SCRIPT
}

sub content {
    my ($encoded) = @_;
    return default_script() if !defined($encoded);
    my $bytes = decode_base64($encoded);
    die "invalid fnoscheck script encoding\n" if encode_base64($bytes, '') ne $encoded;
    die "fnoscheck script exceeds 30 KiB\n" if length($bytes) > MAX_BYTES;
    die "fnoscheck script requires LF text\n" if $bytes =~ /[\x00\r]/;
    decode('UTF-8', $bytes, FB_CROAK | LEAVE_SRC);
    return $bytes;
}

# One reserved sector, two FAT12 tables, one directory and 60 data sectors.
# All offsets and timestamps are deterministic, including across migrations.
sub image {
    my ($encoded) = @_;
    my $script = content($encoded);
    my $boot = pack('H6 a8 v C v C v v C v v v V V C C C V a11 a8',
        'eb3c90', 'QEMU    ', 512, 1, 1, 2, 16, 64, 0xf8, 1, 1, 1, 0, 0,
        0x80, 0, 0x29, 0x464e4f53, 'FNOSCHECK  ', 'FAT12   ');
    $boot = pack('a510', $boot . "\xcd\x18") . "\x55\xaa";
    my $clusters = int((length($script) + 511) / 512);
    my @entries = (0xff8, 0xfff, map { $_ == $clusters + 1 ? 0xfff : $_ + 1 } 2 .. $clusters + 1);
    my $fat = '';
    while (@entries) {
        my ($a, $b) = splice(@entries, 0, 2);
        $fat .= substr(pack('V', $a | (($b // 0) << 12)), 0, 3);
    }
    my $lfn = pack('C v5 C3 v6 v v2', 0x41, unpack('C*', 'fnosc'), 15, 0, 0xd3,
        unpack('C*', 'heck.s'), 0, ord('h'), 0);
    my $short = pack('a11 C C2 v7 V', 'FNOSCH~1SH ', 0x21, 0, 0, 0, 33, 33, 0, 0, 33,
        $clusters ? 2 : 0, length($script));
    my $label = pack('a11 C x20', 'FNOSCHECK  ', 8);
    return $boot . (pack('a512', $fat) x 2) . pack('a512 a30720', $lfn . $short . $label, $script);
}

sub path {
    my ($vmid) = @_;
    die "invalid VM ID\n" if $vmid !~ /^\d+$/;
    return "/run/qemu-server/$vmid.fnoscheck.img";
}

sub prepare {
    my ($vmid, $conf) = @_;
    PVE::Tools::file_set_contents(path($vmid), image($conf->{fnoscheck}), 0600);
}

sub devices {
    my ($vmid, $bus, $port) = @_;
    my $file = path($vmid);
    return (
        '-blockdev', "driver=raw,node-name=fygo-script,read-only=on,file.driver=file,file.filename=$file,file.read-only=on",
        '-device', "usb-storage,id=fnoscheck,drive=fygo-script,bus=$bus.0,port=$port,removable=off",
    );
}

1;
