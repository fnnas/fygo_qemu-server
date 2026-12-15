package PVE::QemuServer::Hardware;

use strict;
use warnings;
use utf8;

use MIME::Base64 qw(decode_base64);
use Time::Local qw(timegm_modern);
use PVE::QemuServer::Board;
use PVE::QemuServer::Helpers ();

use PVE::QemuServer::BoardChip;

my $sio = PVE::QemuServer::BoardChip::preset('it8613e-superio');
my $ec_chip = PVE::QemuServer::BoardChip::preset('it5570');
my @tach = @{$sio->{tach}};
my @pwm = @{$sio->{pwm}};
my @voltage = @{$sio->{voltage}};

sub capabilities {
    my ($r) = @_;
    my $caps = { map { $_ => { %{ $r->{profile}->{bindings}->{$_} } } }
        keys %{ $r->{profile}->{bindings} // {} } };
    my %used = map { $_->{device} => 1 } values %$caps;
    if ($r->{coretemp}) {
        $caps->{'cpu-temperature'} = {
            device => 'cpu', type => 'temperature', space => 'cpu', writable => 1,
            min => 0, max => 100, start => 40, unit => '°C',
        };
    }
    for my $d (values %{ $r->{ids} }) {
        my $id = $d->{id};
        next if $used{$id};
        if ($d->{type} =~ /^(?:gpio|rtc|pm1)$/) {
            $caps->{$id} = { device => $id, type => $d->{type} };
        }
    }
    for my $id (grep { defined } @$r{qw(it5570 superio)}) {
        my $d = $r->{ids}->{$id};
        my $chip = PVE::QemuServer::BoardChip::preset($d->{type});
        my $ec = $chip->{space} eq 'ec';
        my $settings = $ec ? $d->{options} : $r->{sensors};
        for my $key (sort keys %{$chip->{inputs}}) {
            next if grep { $_ eq $key } @{$r->{profile}->{reservedInputs} // []};
            my $input = $chip->{inputs}->{$key};
            my ($role) = grep {
                my $b = $caps->{$_};
                $b->{device} eq $id && ($ec ? ($b->{property} // '') eq $key
                    : $b->{type} eq $input->{type} && $b->{channel} == $input->{channel});
            } keys %$caps;
            next if !$ec && $key eq 'fan1-rpm' && !defined($role);
            my $name = $role // $key;
            my $b = $caps->{$name} = { %$input, device => $id, %{$caps->{$name} // {}} };
            $b->{start} = $settings->{$key} if defined($settings->{$key});
        }
        if ($ec) {
            for my $n (1 .. scalar(@{$chip->{pwm}})) {
                $caps->{"pwm$n"} = {
                    device => $id, type => 'pwm', space => 'ec', offset => $chip->{pwm}->[$n - 1],
                };
            }
        }
    }
    for my $b (values %$caps) {
        next unless $b->{type} eq 'button' || $b->{type} eq 'gpio';
        my $d = $r->{ids}->{$b->{device}};
        if (($b->{space} // '') eq 'ec') {
            @$b{qw(start writable min max)} = (0, 1, 0, $b->{mask});
            next;
        }
        my $mask = $d->{mask} // (2**($d->{size} * 8) - 1);
        $b->{start} = ($d->{default} // 0) & $mask;
        $b->{writable} = $mask ? 1 : 0;
        $b->{max} = $mask;
        $b->{min} = 0;
    }
    return $caps;
}

sub sensor_state {
    my ($b, $state) = @_;
    my $n = $b->{channel};
    my $bank = $state->{banks}->[0];
    my $v = { input => $state->{inputs}->{$b->{property}} };
    if ($b->{type} eq 'fan') {
        my ($lo, $hi) = @{$tach[$n - 1]};
        my $count = $bank->[$lo] + ($bank->[$hi] << 8);
        $v->{value} = !$count || $count == 65535 ? 0 : int($sio->{clock} / $count);
        $v->{raw} = $count;
        my $base = 0x68 + ($n - 2) * 8;
        my $control = $bank->[$pwm[$n - 1]];
        $v->{mode} = $control & 128 ? 'auto' : 'manual';
        $v->{pwm} = $control & 0x7f;
        $v->{control} = $control;
        $v->{curve} = [@$bank[$base .. $base + 4]];
        if (defined($b->{curveBank})) {
            my $offset = 0x20 + ($n - 2) * 16;
            my $ext = $state->{banks}->[$b->{curveBank}];
            push @{$v->{curve}}, @$ext[$offset, $offset + 1];
        }
    } elsif ($b->{type} eq 'temperature') {
        my $raw = $bank->[0x28 + $n];
        $v->{value} = ($raw >= 128 ? $raw - 256 : $raw) * 1000;
        $v->{raw} = $raw;
        $v->{limits} = [@$bank[0x3e + 2*$n, 0x3f + 2*$n]];
    } else {
        $v->{raw} = $bank->[$voltage[$n]];
        $v->{value} = $v->{raw} * 11;
    }
    return $v;
}

sub next_alarm_match {
    my ($alarm, $now) = @_;
    my @fields;
    for my $key (qw(day hour minute second)) {
        my $field = $alarm->{$key};
        return undef if !$field || !$field->{valid};
        return undef if !$field->{wildcard} && !defined($field->{value});
        push @fields, $field->{wildcard} ? undef : $field->{value};
    }
    my ($day, $hour, $minute, $second) = @fields;
    # Work in the RTC calendar, before converting to the viewer's time zone.
    # The longest gap between two occurrences of a day of month is 61 days.
    my $first = $now + 1;
    my ($s, $m, $h) = gmtime($first);
    my $midnight = $first - ($h * 3600 + $m * 60 + $s);
    for my $n (0 .. 62) {
        my $date = $midnight + $n * 86400;
        next if defined($day) && (gmtime($date))[3] != $day;
        for my $hh ($hour // 0 .. $hour // 23) {
            my $base = $date + $hh * 3600;
            next if $base + 3599 < $first;
            for my $mm ($minute // 0 .. $minute // 59) {
                my $start = $base + $mm * 60;
                next if $start + 59 < $first;
                my $candidate = $start + ($second // 0);
                return $candidate if $candidate >= $first;
                return $first if !defined($second);
            }
        }
    }
    return undef;
}

sub rtc_timing {
    my ($alarm, $time, $conf) = @_;
    return if ref($time) ne 'HASH';
    my @tm = @$time{qw(tm_sec tm_min tm_hour tm_mday tm_mon tm_year)};
    # struct tm counts years from 1900, including negative offsets for earlier start dates.
    return if grep { !defined($_) || $_ !~ /^\d+\z/ } @tm[0..4];
    return if !defined($tm[5]) || $tm[5] !~ /^-?\d+\z/ || $tm[5] < -1900 || $tm[5] > 8099;
    $tm[5] += 1900;
    my $now = eval { timegm_modern(@tm) };
    return if !defined($now);
    # QEMU's RTC ticks in calendar seconds. Local time affects its base only.
    my $offset = 0;
    if (($conf->{startdate} // 'now') eq 'now'
        && ($conf->{localtime} // (PVE::QemuServer::Helpers::windows_version($conf->{ostype}) >= 5))) {
        my $sample = time();
        my @local = localtime($sample);
        $local[5] += 1900;
        $offset = timegm_modern(@local[0..5]) - $sample;
    }
    $alarm->{'rtc-time'} = $now - $offset;
    $alarm->{'rtc-offset'} = $offset;
    my $next = next_alarm_match($alarm, $now);
    $alarm->{'next-match'} = $next - $offset if defined($next);
}

sub snapshot {
    my ($r, $caps, $qmp, $only, $conf) = @_;
    my (%result, %gpio, $state, $ec);
    my ($rtc, $clock);
    for my $id (sort keys %$caps) {
        next if defined($only) && $id ne $only;
        my $b = $caps->{$id};
        my ($type, $dev) = @$b{qw(type device)};
        my $path = "/machine/peripheral/$dev";
        if ($id eq 'cpu-temperature') {
            my $value = $qmp->('qom-get', path => '/machine', property => $id);
            $result{$id} = { value => $value, input => $value };
            next;
        }
        if (($b->{space} // '') eq 'ec') {
            $ec //= decode_base64($qmp->('qom-get', path => $path, property => 'registers'));
            die "invalid EC snapshot\n" if length($ec) != 65536;
            my $n = $b->{channel};
            my $v = $result{$id} = {};
            if ($b->{property}) {
                $v->{input} = $qmp->('qom-get', path => $path, property => $b->{property});
            }
            if ($type eq 'fan') {
                my $offset = $ec_chip->{tach}->[$n - 1];
                my $raw = $v->{raw} = unpack('v', substr($ec, $offset, 2));
                $v->{value} = $raw ? int($ec_chip->{clock} / $raw + 0.5) : 0;
                $v->{pwm} = ord(substr($ec, $ec_chip->{pwm}->[$n - 1], 1));
            } elsif ($type eq 'voltage') {
                my $offset = $ec_chip->{voltage}->[$n];
                $v->{raw} = unpack($n < 4 ? 'v' : 'n', substr($ec, $offset, 2));
                $v->{value} = int($v->{raw} * 3000 / 1023 + 0.5);
            } else {
                my $raw = $v->{raw} = ord(substr($ec, $b->{offset}, 1));
                $v->{value} = $type eq 'button' ? (($raw & $b->{mask}) ? 1 : 0)
                    : $type eq 'pwm' ? $raw : $raw == $b->{enabled} ? 1
                    : $raw == $b->{disabled} ? 0 : undef;
            }
            next;
        }
        if ($sio->{sensors}->{$type} || ($b->{space} // '') eq 'sio') {
            if (!$state) {
                $state = $qmp->('qom-get', path => $path, property => 'hardware-state');
                $state->{banks} = [map { [unpack('C*', decode_base64($_))] } @{$state->{banks}}];
            }
            if ($sio->{sensors}->{$type}) {
                $result{$id} = sensor_state($b, $state);
                next;
            }
        }
        if ($type eq 'beeper' && ($b->{space} // '') eq 'sio') {
            $result{$id} = { raw => $state->{'gpio-data'}, value => ($state->{'gpio-data'} & $b->{mask}) ? 1 : 0 };
        } elsif ($type eq 'rtc') {
            $rtc //= $qmp->('qom-get', path => '/machine', property => 'rtc-alarm');
            my $alarm = { %$rtc };
            my $extended = delete $alarm->{'extended-cmos'};
            if (defined(my $offset = $b->{cmosOffset})) {
                my $raw = decode_base64($extended // '');
                die "missing CMOS alarm registers\n" if length($raw) != 64 || $offset < 64 || $offset > 123;
                my ($enabled, @values) = unpack('C5', substr($raw, $offset - 64, 5));
                $alarm = { enabled => $enabled == 1 ? 1 : 0, binary => 0, 'hour-24' => 1 };
                for my $key (qw(hour minute second day)) {
                    my $v = shift @values;
                    my $number = ($v >> 4) * 10 + ($v & 15);
                    my $max = $key eq 'day' ? 31 : $key eq 'hour' ? 23 : 59;
                    my $valid = ($v & 15) < 10 && $number <= $max;
                    $alarm->{$key} = { raw => $v, valid => $valid ? 1 : 0, value => $number,
                        wildcard => $key eq 'day' && !$v ? 1 : 0 };
                }
            }
            delete $alarm->{'pm1-enabled'} if $b->{rtcOnly};
            $clock //= eval { $qmp->('qom-get', path => '/machine', property => 'rtc-time') };
            rtc_timing($alarm, $clock, $conf);
            $result{$id} = $alarm;
        } elsif ($type eq 'pm1') {
            $rtc //= $qmp->('qom-get', path => '/machine', property => 'rtc-alarm');
            $result{$id} = { value => $rtc->{'pm1-enabled'} ? 1 : 0 };
        } elsif ($type eq 'beeper' && ($b->{space} // '') eq 'mmio') {
            my $raw = $qmp->('qom-get', path => $path, property => 'current-value');
            $result{$id} = { raw => $raw, value => ($raw & $b->{mask}) ? 1 : 0 };
        } elsif ($type eq 'beeper' && ($b->{space} // '') eq 'apm') {
            # This firmware interface only reports a command, with no live level.
            $result{$id} = { value => undef };
        } elsif ($type eq 'beeper') {
            my $props = $qmp->('qom-list', path => '/machine');
            $result{$id} = (grep { $_->{name} eq 'speaker-status' } @$props)
                ? $qmp->('qom-get', path => '/machine', property => 'speaker-status')
                : { value => $qmp->('qom-get', path => '/machine', property => 'speaker-hz') };
        } else {
            my $d = $r->{ids}->{$dev};
            my $raw = ($b->{space} // '') eq 'sio' ? $state->{'pme-f4'}
                : ($gpio{$dev} //= $qmp->('qom-get', path => $path, property => 'current-value'));
            my $value = $raw;
            if ($type eq 'power-restore') {
                my $bits = $raw & ($d->{write} // 255);
                $value = $bits == $b->{enabled} ? 1 : $bits == $b->{disabled} ? 0 : undef;
            } elsif ($type eq 'button' || $type eq 'led') {
                my $mask = $type eq 'led' ? $d->{write} : $d->{mask};
                $value = (($raw & $mask) ? 1 : 0) ^ ($b->{activeLow} ? 1 : 0);
            }
            $result{$id} = { raw => $raw, value => $value };
            if ($type eq 'button' && $value) {
                $result{$id}->{duration} = $qmp->('qom-get', path => $path, property => 'level-ms');
            }
        }
    }
    return \%result;
}

sub apply_input {
    my ($r, $b, $param, $qmp) = @_;
    die "read-only hardware\n" unless $b->{writable};
    my $action = $param->{action} // 'set';
    my $v = $action eq 'restore' ? $b->{start} : $param->{value};
    if (($b->{space} // '') eq 'cpu') {
        die "invalid sensor action\n" unless $action eq 'restore' || $action eq 'set';
        $v = PVE::QemuServer::Board::number($v, $b->{min}, $b->{max}, 'CPU temperature');
        return $qmp->('qom-set', path => '/machine', property => 'cpu-temperature', value => int($v));
    }
    if ($b->{property}) {
        die "invalid sensor action\n" unless $action eq 'restore' || $action eq 'set';
        $v = PVE::QemuServer::Board::number($v, $b->{min}, $b->{max}, 'sensor');
        if (($b->{space} // '') eq 'ec') {
            PVE::QemuServer::Board::it5570_input($b->{property}, $v);
        } else {
            PVE::QemuServer::Board::sensors({ $b->{property} => $v }, $r->{profile});
        }
        $qmp->('qom-set', path => "/machine/peripheral/$b->{device}",
            property => $b->{property}, value => $v);
    } else {
        if ($action ne 'restore' && $b->{type} eq 'button') {
            die "invalid button action\n" if $action !~ /^(press|release|pulse)$/;
            my $high = ($action ne 'release' ? 1 : 0) ^ ($b->{activeLow} ? 1 : 0);
            $v = $high ? $b->{max} : 0;
        } elsif ($action ne 'restore' && $action ne 'set') {
            die "invalid GPIO action\n";
        }
        $v = PVE::QemuServer::Board::number($v, 0, $b->{max}, 'GPIO');
        die "invalid input mask\n" if $v & ~$b->{max};
        if (($b->{space} // '') eq 'ec') {
            die "latched EC button does not support pulse\n" if $action eq 'pulse';
            return $qmp->('qom-set', path => "/machine/peripheral/$b->{device}",
                property => 'input', value => int($v));
        }
        my $args = { id => $b->{device}, value => $v };
        $args->{duration} = PVE::QemuServer::Board::number($param->{duration},1,0xffffffff,'duration')
            if $action eq 'pulse';
        $qmp->('gpio', %$args);
    }
}

# Keep raw device IDs for filtering. Several LEDs may share a register.
sub event_components {
    my ($caps, $event) = @_;
    my ($dev, $kind, $index) = @$event{qw(device kind index)};
    my @ids;
    for my $id (sort keys %$caps) {
        my $b = $caps->{$id};
        my $type = $b->{type};
        if ($type eq 'rtc' || $type eq 'pm1') {
            next if $dev ne $type;
            # A board using an extended CMOS alarm reads a separate register bank.
            next if $type eq 'rtc' && $kind eq 'alarm' && defined($b->{cmosOffset});
            if ($type eq 'rtc' && $kind eq 'cmos') {
                my $base = $b->{cmosOffset};
                next unless defined($base) && $index >= $base && $index < $base + 5;
            }
            push @ids, $id;
            next;
        }
        if (($b->{space} // '') eq 'apm') {
            push @ids, $id if ($dev eq 'apm' && $kind eq 'command' && $event->{value} == $b->{command})
                || ($dev eq 'rtc' && $kind eq 'cmos' && ($index == $b->{offset} || $index == $b->{offset} + 1));
            next;
        }
        next if $dev ne $b->{device};
        if (($b->{space} // '') eq 'cpu') {
            push @ids, $id if $kind eq 'temperature';
            next;
        }
        if ($kind eq 'gpio-data' && $type eq 'beeper') {
            push @ids, $id;
            next;
        }
        if (($b->{space} // '') eq 'ec') {
            push @ids, $id if ($b->{property} // '') eq $kind
                || ($kind eq 'register' && ($b->{offset} // -1) == $index)
                || ($kind eq 'input' && $type eq 'button');
            next;
        }
        if ($sio->{sensors}->{$type}) {
            my $n = $b->{channel};
            my $input = $type eq 'fan' ? 'rpm' : $type;
            if ($kind eq $input && $index == $n) {
                push @ids, $id;
            } elsif ($kind eq 'hwm') {
                my @regs;
                if ($type eq 'fan') {
                    my $base = 0x68 + ($n - 2) * 8;
                    @regs = ($pwm[$n - 1], @{$tach[$n - 1]}, $base .. $base + 4);
                    if (defined($b->{curveBank})) {
                        my $ext = ($b->{curveBank} << 8) + 0x20 + ($n - 2) * 16;
                        push @regs, $ext, $ext + 1;
                    }
                } elsif ($type eq 'temperature') {
                    @regs = (0x28 + $n, 0x3e + 2 * $n, 0x3f + 2 * $n);
                } else {
                    @regs = ($voltage[$n]);
                }
                push @ids, $id if grep { $_ == $index } @regs;
            }
        } elsif (($b->{space} // '') eq 'sio') {
            push @ids, $id if $kind eq 'sio' && $index == ($b->{ldn} << 8 | $b->{offset});
        } else {
            push @ids, $id;
        }
    }
    return \@ids;
}

sub request {
    my ($conf, $op, $param, $qmp) = @_;
    my $r = PVE::QemuServer::Board::resolve($conf);
    my $caps = capabilities($r);
    # Already running machines may predate the new board default.
    if ($qmp && $r->{coretemp}) {
        my $props = $qmp->('qom-list', path => '/machine');
        delete $caps->{'cpu-temperature'} unless grep { $_->{name} eq 'cpu-temperature' } @$props;
    }
    my $id = $param->{id};
    die "unknown hardware component\n" if defined($id) && !$caps->{$id}
        && !($id eq 'all' && $op eq 'action' && $param->{action} eq 'restore');
    if ($op eq 'events') {
        # REST validation untaints values as strings. QMP requires JSON numbers.
        my $after = int($param->{after} // 0);
        my %args = (after => $after, limit => int($param->{limit} // 100));
        $args{device} = $param->{device} if defined($param->{device});
        $args{kind} = $param->{kind} if defined($param->{kind});
        my $page = $qmp->('query-hardware-events', %args);
        $page->{lost} = $page->{oldest} > $after + 1 ? $page->{oldest} - $after - 1 : 0;
        for my $event (@{ $page->{items} // [] }) {
            $event->{components} = event_components($caps, $event);
        }
        return $page;
    }
    if ($op eq 'index' || $op eq 'capabilities' || (($param->{action} // '') eq 'restore')) {
        if ($r->{superio} && $qmp) {
            my $props = $qmp->('device-list-properties', typename => 'it8613e-superio');
            my %defaults = map { $_->{name} => $_->{'default-value'} } @$props;
            for my $b (values %$caps) {
                next unless $b->{property};
                $b->{start} //= $defaults{$b->{property}};
                $b->{start} = int($b->{start}) if defined($b->{start});
            }
        }
        return { running => $qmp ? 1 : 0, capabilities => $caps } if $op eq 'index';
        return $caps if $op eq 'capabilities';
    }
    if ($op eq 'status' || $op eq 'get') {
        my $all = snapshot($r, $caps, $qmp, $id, $conf);
        return defined($id) ? $all->{$id} : $all;
    }
    if ($id eq 'all') {
        for my $key (sort keys %$caps) {
            apply_input($r, $caps->{$key}, $param, $qmp) if $caps->{$key}->{writable};
        }
    } else {
        apply_input($r, $caps->{$id}, $param, $qmp);
    }
    return undef;
}

1;
