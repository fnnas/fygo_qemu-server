package PVE::QemuServer::DiskHealth;

use strict;
use warnings;

use JSON ();
use MIME::Base64 qw(decode_base64url);

my $u64 = '18446744073709551615';
my $raw = 281474976710655;

my sub number {
    my ($name, $value, $max) = @_;
    die "invalid health field '$name' (0..$max)\n"
        if !defined($value) || ref($value) || $value !~ /^(?:0|[1-9][0-9]*)\z/
        || length($value) > length($max)
        || (length($value) == length($max) && "$value" gt "$max");
    return "$value";
}

my sub ata_table {
    my ($rows) = @_;
    die "expected up to 30 ATA SMART attributes\n"
        if ref($rows) ne 'ARRAY' || @$rows > 30;
    my %seen;
    my @result = ('table:1');
    my @max = (254, 65535, 255, 255, 255, $raw);
    for my $row (@$rows) {
        die "invalid ATA SMART attribute\n" if ref($row) ne 'ARRAY' || @$row != 6;
        my @fields = map { number("attribute $_", $row->[$_], $max[$_]) } 0..5;
        die "invalid or duplicate ATA attribute ID\n" if !$fields[0] || $seen{$fields[0]}++;
        push @result, join(':', 'a', @fields);
    }
    return @result;
}

# Keep counters as decimal strings through JSON, QMP and the device property.
sub profile {
    my ($drive) = @_;
    my $data = $drive->{health} // return ('', 0);
    my $bus = $drive->{interface};
    die "health overrides require an emulated disk\n"
        if $bus !~ /^(?:ide|sata|scsi|nvme|usbdisk|emmc)$/
        || ($drive->{media} // '') eq 'cdrom' || $drive->{scsiblock}
        || ($drive->{file} // '') =~ m{^(?:none|cdrom)$|[:/] (?:vm-\d+-)?cloudinit (?:\.\w+)?$}x;
    die "invalid disk health encoding\n" if $data !~ /^[A-Za-z0-9_-]{1,8192}\z/;
    my $p = JSON->new->max_depth(4)->decode(decode_base64url($data));
    die "invalid disk health profile\n" if ref($p) ne 'HASH';
    my %limit;
    my @args = ('active:1');
    my $rpm = 0;
    if ($bus eq 'nvme') {
        %limit = (
            warning => 255, temp => 65262, spare => 100, threshold => 100, used => 255,
            map { $_ => $u64 } qw(read written reads writes busy cycles hours unsafe errors entries),
        );
    } elsif ($bus eq 'emmc') {
        %limit = (lifeA => 11, lifeB => 11, eol => 3);
    } else {
        if ($bus eq 'usbdisk') {
            my $mode = delete($p->{mode}) // '';
            die "invalid USB health mode\n" if $mode !~ /^(sat|scsi)$/;
            $bus = $mode;
            push @args, 'sat:1' if $mode eq 'sat';
        }
        $rpm = number('rpm', delete($p->{rpm}) // ($drive->{ssd} ? 1 : 0), 65534);
        die "invalid media rotation rate\n" if $rpm > 1 && $rpm < 1025;
        die "health media conflicts with SSD emulation\n"
            if $drive->{interface} ne 'usbdisk' && ($rpm == 1) != !!$drive->{ssd};
        push @args, "rpm:$rpm";
        %limit = (failed => 1);
        if ($bus eq 'scsi') {
            %limit = (%limit, temp => 254, used => 255, readErrors => $u64,
                writeErrors => $u64, starts => 4294967295, loads => 4294967295);
        } elsif (exists($p->{attrs})) {
            push @args, ata_table(delete($p->{attrs}));
        }
    }
    for my $key (sort keys %$p) {
        die "unsupported health field '$key'\n" if !exists($limit{$key});
        my $val = number($key, $p->{$key}, $limit{$key});
        if ($key eq 'temp' && $bus eq 'nvme') {
            push @args, 'kelvin:' . ($val + 273);
        } else {
            push @args, "$key:$val";
        }
    }
    return (join(';', @args), $rpm);
}

sub spec {
    my ($drive) = @_;
    return (profile($drive))[0];
}

sub options {
    my ($drive) = @_;
    my ($spec, $rpm) = profile($drive);
    return '' if !$spec;
    my $opt = ",storage-health=$spec";
    $opt .= ",rotation_rate=$rpm" if $rpm > 1 && $drive->{interface} ne 'usbdisk';
    return $opt;
}

1;
