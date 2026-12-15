use strict;
use warnings;
use JSON;
use PVE::QemuServer::Board;
use PVE::QemuServer::Hardware;

$| = 1;
my $conf = { machine => $ARGV[0] };
my $monitor = sub {
    my ($op, %args) = @_;
    print encode_json({ execute => $op, arguments => \%args }), "\n";
    my $reply = decode_json(scalar <STDIN>);
    return $reply->{return};
};
while (my $line = <STDIN>) {
    my ($op, $params) = @{decode_json($line)};
    my $data = PVE::QemuServer::Hardware::request($conf, $op, $params, $monitor);
    print encode_json({ data => $data }), "\n";
}
