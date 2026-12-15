use strict;
use warnings;

use Scalar::Util qw(tainted);
use Test::More;
use PVE::QemuServer::Machine;

# pveproxy uses perl -T, unlike pvesh. Model names and machine options
# derived from installed JSON must be safe to pass to IPC::Open3.
ok(${^TAINT}, 'run in proxy taint mode');
my $profiles = PVE::QemuServer::Board::profiles();
ok(scalar(keys %$profiles), 'loaded board definitions');
for my $id (sort keys %$profiles) {
    my $conf = { machine => $id };
    my $board = PVE::QemuServer::Board::resolve($conf);
    my (@devices, @flags);
    PVE::QemuServer::Board::append_devices($board, 100, \@devices, \@flags);
    my $smbios = PVE::QemuServer::Board::smbios_defaults($conf);
    my @argv = (@devices, @flags, values %$smbios, $profiles->{$id}->{cpuBrand} // '');
    ok(!(grep { tainted($_) } @argv), "$id launch arguments are untainted");
}
my %models = map { $_ => 1 }
    map { PVE::QemuServer::Board::required_devices($_) } values %$profiles;
my %seen;
{
    no warnings 'redefine';
    local *PVE::Tools::run_command = sub {
        my ($cmd, %opts) = @_;
        die "tainted probe argument\n" if grep { tainted($_) } @$cmd;
        my $emit = $opts{outfunc};
        if ($cmd->[1] eq '-machine') {
            $seen{machine}++;
        } elsif ($cmd->[2] eq 'help') {
            $emit->(qq{name "$_"}) for keys %models;
        } else {
            $seen{properties}++;
            $emit->("$_=<uint16>") for qw(board-device board-vendor gpio-addr);
            $emit->('board-revision=<uint8>');
            $emit->('addr=<uint64>');
        }
    };
    my $entries = PVE::QemuServer::Machine::installed_custom_machines('x86_64');
    is_deeply([map { $_->{id} } @$entries], [sort keys %$profiles], 'proxy lists all boards');
}
ok($seen{machine} && $seen{properties}, 'tested machine and device probes');
done_testing();
