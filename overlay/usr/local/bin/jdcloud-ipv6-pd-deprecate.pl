#!/usr/bin/perl
# Deprecate stale IPv6 PD /64 prefixes on br-lan via a Router Advertisement PIO
# with Preferred Lifetime = 0 and Valid Lifetime = 0 (RFC 9096 section 3.5).
# Keeps the last seen GUA /64 prefixes in persistent state and runs safely from
# a systemd timer (or manually).
use strict;
use warnings;
use Socket qw(AF_INET6 SOCK_RAW IPPROTO_ICMPV6 IPPROTO_IPV6 IPV6_MULTICAST_HOPS
              IPV6_MULTICAST_LOOP pack_sockaddr_in6 inet_pton inet_ntop);
use JSON::PP qw(decode_json);
use Fcntl qw(O_WRONLY O_CREAT O_TRUNC LOCK_EX LOCK_NB);

my $IFACE = 'br-lan';
my $STATE_DIR = '/var/lib/jdcloud-ipv6-pd';
my $STATE_FILE = "$STATE_DIR/prefixes";
my $LOCK_FILE = "$STATE_DIR/lock";

# Match systemd-networkd defaults on br-lan (RouterLifetimeSec=1800, HopLimit 64).
my $RA_ROUTER_LIFETIME = 1800;
my $RA_CUR_HOP_LIMIT = 64;
my $RA_COPIES = 3;
my $RA_INTERVAL = 0.25;

sub read_current_prefixes {
    open(my $fh, '-|', 'ip', '-j', '-6', 'addr', 'show', 'dev', $IFACE, 'scope', 'global')
        or die "cannot run ip: $!\n";
    local $/;
    my $json = <$fh>;
    close($fh);
    die "ip addr failed\n" if $? != 0;
    my $data = eval { decode_json($json) };
    die "cannot parse ip JSON: $@\n" if $@;

    my %seen;
    for my $if (@$data) {
        for my $ai (@{ $if->{addr_info} || [] }) {
            next unless ($ai->{family} || '') eq 'inet6';
            next unless ($ai->{scope} || '') eq 'global';
            next unless (($ai->{prefixlen} || 0) == 64);
            next if defined($ai->{preferred_life_time}) && $ai->{preferred_life_time} == 0;
            next if ref($ai->{flags}) eq 'ARRAY' &&
                grep { lc($_) eq 'tentative' || lc($_) eq 'deprecated' } @{ $ai->{flags} };

            my $local = $ai->{local} or next;
            my $bin = inet_pton(AF_INET6, $local) or next;
            # Only global unicast (2000::/3), ignore ULA/link-local.
            next unless ((ord(substr($bin, 0, 1)) & 0xe0) == 0x20);

            my $netbin = substr($bin, 0, 8) . ("\0" x 8);
            my $net = inet_ntop(AF_INET6, $netbin) or next;
            $seen{lc("$net/64")} = 1;
        }
    }
    return sort keys %seen;
}

sub read_state {
    my %state;
    return %state unless -e $STATE_FILE;
    open(my $fh, '<', $STATE_FILE) or die "cannot read $STATE_FILE: $!\n";
    while (my $line = <$fh>) {
        $line =~ s/^\s+|\s+$//g;
        next if $line eq '' || $line =~ /^#/;
        if ($line =~ /^([0-9a-fA-F:]+)\/64$/) {
            $state{lc($line)} = 1;
        } else {
            warn "jdcloud-ipv6-pd: ignoring invalid state entry: $line\n";
        }
    }
    close($fh);
    return keys %state;
}

sub write_state {
    my (@prefixes) = @_;
    my $tmp = "$STATE_FILE.tmp.$$";
    sysopen(my $fh, $tmp, O_WRONLY | O_CREAT | O_TRUNC, 0644)
        or die "cannot write $tmp: $!\n";
    print $fh "$_\n" for sort @prefixes;
    close($fh) or do { unlink($tmp); die "cannot close $tmp: $!\n" };
    rename($tmp, $STATE_FILE) or do { unlink($tmp); die "cannot rename $tmp: $!\n" };
}

sub get_link_local {
    open(my $fh, '<', '/proc/net/if_inet6') or die "cannot read /proc/net/if_inet6: $!\n";
    while (my $line = <$fh>) {
        my @f = split(' ', $line);
        next unless @f >= 6 && $f[5] eq $IFACE;
        next unless hex($f[3]) == 0x20;    # link-local scope
        close($fh);
        return pack('H32', $f[0]);
    }
    close($fh);
    die "no link-local IPv6 address on $IFACE\n";
}

sub get_mac {
    open(my $fh, '<', "/sys/class/net/$IFACE/address") or die "cannot read $IFACE MAC: $!\n";
    my $mac = <$fh>;
    close($fh);
    chomp $mac;
    my @octets = split(/:/, $mac);
    die "invalid MAC address for $IFACE: $mac\n" unless @octets == 6;
    return pack('C6', map { hex($_) } @octets);
}

sub get_ifindex {
    open(my $fh, '<', "/sys/class/net/$IFACE/ifindex") or die "cannot read $IFACE ifindex: $!\n";
    my $idx = <$fh>;
    close($fh);
    chomp $idx;
    die "invalid ifindex for $IFACE: $idx\n" unless $idx =~ /^\d+$/;
    return int($idx);
}

sub checksum16 {
    my ($data) = @_;
    $data .= "\0" if length($data) % 2;
    my $sum = 0;
    $sum += $_ for unpack('n*', $data);
    while ($sum >> 16) {
        $sum = ($sum & 0xffff) + ($sum >> 16);
    }
    return $sum ^ 0xffff;
}

sub build_ra {
    my ($ll_bin, $mac_bin, $prefixes) = @_;
    # ICMPv6 Router Advertisement: type=134, code=0, checksum=0,
    # cur hop limit=64, flags=0 (no M/O), router lifetime=1800,
    # reachable=0, retransmit=0.
    my $data = pack('C C n C C n N N', 134, 0, 0, $RA_CUR_HOP_LIMIT, 0, $RA_ROUTER_LIFETIME, 0, 0);
    # Source Link-Layer Address option.
    $data .= pack('C C', 1, 1) . $mac_bin;

    # Prefix Information options for stale prefixes: /64, A+L flags,
    # Preferred Lifetime = 0, Valid Lifetime = 0, reserved = 0.
    for my $p (sort @$prefixes) {
        (my $addr = $p) =~ s{/64$}{} or next;
        my $pb = inet_pton(AF_INET6, $addr) or die "invalid prefix $p\n";
        $data .= pack('C C C C N N N', 3, 4, 64, 0xc0, 0, 0, 0) . $pb;
    }

    my $dst = inet_pton(AF_INET6, 'ff02::1');
    my $pseudo = $ll_bin . $dst . pack('N', length($data)) . "\0\0\0" . pack('C', 58);
    substr($data, 2, 2) = pack('n', checksum16($pseudo . $data));
    return $data;
}

sub send_ra {
    my ($pkt, $ll_bin, $ifindex) = @_;
    socket(my $sock, AF_INET6, SOCK_RAW, IPPROTO_ICMPV6) or die "socket: $!\n";
    setsockopt($sock, IPPROTO_IPV6, IPV6_MULTICAST_HOPS, pack('i', 255))
        or die "setsockopt IPV6_MULTICAST_HOPS: $!\n";
    # Best effort: avoid processing our own multicast RA.
    setsockopt($sock, IPPROTO_IPV6, IPV6_MULTICAST_LOOP, pack('i', 0));

    my $src = pack_sockaddr_in6(0, $ll_bin, $ifindex);
    bind($sock, $src) or die "bind: $!\n";
    my $dst = pack_sockaddr_in6(0, inet_pton(AF_INET6, 'ff02::1'), $ifindex);
    my $sent = 0;
    for my $i (0 .. $RA_COPIES - 1) {
        my $n = send($sock, $pkt, 0, $dst);
        die "send RA: $!\n" unless defined $n;
        $sent++ if $n == length($pkt);
        select(undef, undef, undef, $RA_INTERVAL) if $i < $RA_COPIES - 1;
    }
    close($sock);
    die "send RA: no complete packet sent\n" unless $sent > 0;
}

sub main {
    my @current = read_current_prefixes();
    # No GUA prefix right now (e.g. PPPoE down): keep the stored state so a
    # temporary WAN outage does not deprecate a prefix that may come back.
    return 0 unless @current;

    mkdir($STATE_DIR, 0755) unless -d $STATE_DIR;
    die "cannot create $STATE_DIR: $!\n" unless -d $STATE_DIR;

    sysopen(my $lock, $LOCK_FILE, O_WRONLY | O_CREAT, 0644)
        or die "cannot open $LOCK_FILE: $!\n";
    unless (flock($lock, LOCK_EX | LOCK_NB)) {
        print "jdcloud-ipv6-pd: another instance is running, skipping\n";
        return 0;
    }

    my %last = map { lc($_) => 1 } read_state();
    my %curr = map { lc($_) => 1 } @current;
    my @stale = sort grep { !$curr{$_} } keys %last;

    if (!%last) {
        write_state(@current);
        print "jdcloud-ipv6-pd: recorded current prefix(es): ", join(', ', sort keys %curr), "\n";
        return 0;
    }

    if (!@stale) {
        my @last_sorted = sort keys %last;
        my @curr_sorted = sort keys %curr;
        return 0 if join(',', @last_sorted) eq join(',', @curr_sorted);
        write_state(@current);
        print "jdcloud-ipv6-pd: updated prefix set: ", join(', ', @last_sorted),
              " -> ", join(', ', @curr_sorted), "\n";
        return 0;
    }

    my $ll_bin = get_link_local();
    my $mac_bin = get_mac();
    my $ifindex = get_ifindex();
    my $pkt = build_ra($ll_bin, $mac_bin, \@stale);
    send_ra($pkt, $ll_bin, $ifindex);

    # Only update state after the RA was sent, so a failed send is retried.
    write_state(@current);
    print "jdcloud-ipv6-pd: deprecated stale prefix(es): ", join(', ', @stale),
          "; current: ", join(', ', sort keys %curr), "\n";
    return 0;
}

exit(main());
