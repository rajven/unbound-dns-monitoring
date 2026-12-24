#!/usr/bin/perl

#
# Copyright (C) Roman Dmitriev, rnd@rajven.ru
#

use utf8;
use warnings;
use Encode;
use open qw(:std :encoding(UTF-8));
no warnings 'utf8';

use English;
use base;
use FindBin '$Bin';
use strict;
use POSIX;
use File::Tail;
use Fcntl qw(:flock);
use Net::Patricia;
use Net::DNS;
use Net::IDN::Encode qw(domain_to_ascii domain_to_unicode);

# config. An alternative config file may be given as the first argument;
# the systemd unit starts the daemon without arguments
my $CONFIG_FILE = shift(@ARGV) // '/etc/unbound-dns-monitor/unbound-dns-monitor.cfg';

# Read the config
my %config = read_bash_config($CONFIG_FILE);

# Use the variables
# ipset path
my $IPSET = $config{'IPSET_CMD'} || '/usr/sbin/ipset';
# for work youtubeUnblocker
my $youtube_direct = $config{'YOUTUBE_DIRECT'} || 0;
# enabled hook?
my $hook_enabled = $config{'IPSET_HOOK_ENABLED'} || 0;
my $ipset_hook = $config{'IPSET_HOOK'} || '/usr/local/bin/ipset-hook.sh';
# Normalize youtube_direct (yes/no -> 1/0)
if ($youtube_direct =~ /^(yes|1|on|true)$/i) {
    $youtube_direct = 1;
} else {
    $youtube_direct = 0;
}
# Normalize hook_enabled
if ($hook_enabled =~ /^(yes|1|on|true)$/i) {
    $hook_enabled = 1;
} else {
    $hook_enabled = 0;
}

# Query cache of this daemon: a processed A/HTTPS query is remembered for
# mute_time and repeated queries for the same name are skipped. With
# CACHE_ENABLED="no" (or 0/off/false) every matching query is resolved and
# processed again, so changed addresses reach the ipsets right away. Any
# other value, including unset, keeps the cache on (previous behaviour)
my $cache_enabled = 1;
if (defined $config{'CACHE_ENABLED'} && $config{'CACHE_ENABLED'} =~ /^(no|0|off|false)$/i) {
    $cache_enabled = 0;
}

my $dns_resolver = $config{'DNS_RESOLVER'} || '127.0.0.1';

my $ipset_dir = $config{'IPSET_CONF_DIR'} || '/etc/ipset.d';

my $RU_IPSET = $config{'RU_IPSET'} || 'RU_IPS';
my $YTB_ROUTES_IPSET = $config{'ROUTE_YOUTUBE_IPSET'} || 'route_youtube';

# === LOGGING SETUP ===

# Log level of this daemon. Only messages of the configured level and above
# are written; the same levels as in dns-monitor-lib.sh:
#   DEBUG - everything
#   INFO  - info, warnings, errors (default)
#   WARN  - warnings, errors
#   ERROR - errors only
my %LOG_LEVELS = (
    DEBUG => 0,
    INFO  => 1,
    WARN  => 2,
    ERROR => 3,
);

my $LOG_LEVEL = uc($config{'LOG_LEVEL'} // 'INFO');
$LOG_LEVEL = 'INFO' unless exists $LOG_LEVELS{$LOG_LEVEL};
my $LOG_THRESHOLD = $LOG_LEVELS{$LOG_LEVEL};

# === LOCKING AND INITIALIZATION ===

# Prevent multiple instances of the script
eval {
    open(SELF, "<", $0) or die "Cannot open $0 - $!";
    flock(SELF, LOCK_EX | LOCK_NB) or die "Another instance is already running";
};
if ($@) {
    log_error("Failed to acquire lock: $@");
    exit 1;
}
log_debug("Lock acquired successfully");

# === GLOBAL VARIABLES ===

my $ipset_exceptions =  new Net::Patricia;
my $added_exceptions = 0;
foreach my $excluded_subnet (keys %{$config{IPSET_EXCEPTIONS}}) {
    next if (!$excluded_subnet or $excluded_subnet=~/^#/);
    my $subnet_enabled = eval { $config{IPSET_EXCEPTIONS}->{$excluded_subnet} } // 0;
    if ($subnet_enabled) {
        $ipset_exceptions->add_string($excluded_subnet);
        $added_exceptions++;
        log_info("Added excluded subnet: $excluded_subnet (enabled)");
    } else {
        log_info("Skipped excluded subnet: $excluded_subnet (disabled or invalid)");
    }
}
my $exceptions_count = keys %{$config{IPSET_EXCEPTIONS}};
log_info("Processed $exceptions_count total exception subnets, added $added_exceptions subnets");

my %ipsets = %{$config{UNBOUND_IPSETS}};
my %ipsets_data;

# Routing ipsets (ROUTE_VPN_IPSETS: iface -> ipset name). They are not
# pattern-driven and do not appear in UNBOUND_IPSETS, but they must survive
# a reboot like the pattern sets: ipset-utils.sh start restores every conf
# file in $ipset_dir, so the daemon saves them as well
my %route_ipsets = %{ $config{'ROUTE_VPN_IPSETS'} // {} };

my @search_rules;

foreach my $row (@{$config{UNBOUND_PATTERNS_ARRAY}}) {
    push @search_rules, {
        %{ build_domain_rule($row->{key}) },
        ipset        => $row->{value},
        pattern      => $row->{key},
        original_key => $row->{key},
    };
}

# Domains that bypass the query cache (CHECK_ALWAYS): every query for them or
# for their subdomains is processed again, as if the cache were disabled.
# The entries are matched the same way as UNBOUND_PATTERNS: as a suffix of the
# queried name
my @always_rules;
foreach my $row (@{ $config{'CHECK_ALWAYS_ARRAY'} // [] }) {
    my $domain = $row->{key} // '';
    next if $domain =~ /^\s*#/;
    my $rule = build_domain_rule($domain);
    # an empty entry would match every queried name
    next unless length $rule->{domain};
    push @always_rules, $rule;
}
if (@always_rules) {
    log_info("CHECK_ALWAYS: " . scalar(@always_rules) . " domain(s) bypass the query cache: "
        . join(", ", map { $_->{domain} } @always_rules));
    if (!$cache_enabled) {
        log_info("CHECK_ALWAYS has no additional effect while the cache is disabled");
    }
} else {
    log_info("CHECK_ALWAYS: no domains bypass the query cache");
}

# Initialize ipsets
eval {
    init_ipsets();
};
if ($@) {
    log_error("Failed to initialize ipsets: $@");
    exit 1;
}

# Patricia tree for internal IPv4 cache (already added IPs)
my $dns_cache = new Net::Patricia;

# Patricia tree for RU_IPS ipset (Russian IP ranges)
my $ru_patricia = new Net::Patricia;
my $route_youtube= new Net::Patricia;

# Load RU_IPS ipset into Patricia tree
load_ipset_data($RU_IPSET,$ru_patricia);
load_ipset_data($YTB_ROUTES_IPSET,$route_youtube) if ($youtube_direct);

foreach my $ipset_name (keys %ipsets) {
    $ipsets_data{$ipset_name} = new Net::Patricia;
    load_ipset_data($ipset_name,$ipsets_data{$ipset_name});
}

# Signal handlers
$SIG{INT} = sub {
    log_info("Caught SIGINT, exiting...");
    eval { save_ipsets(); };
    if ($@) {
        log_error("Error during save on SIGINT: $@");
    }
    exit 0;
};

$SIG{TERM} = sub {
    log_info("Caught SIGTERM, exiting...");
    eval { save_ipsets(); };
    if ($@) {
        log_error("Error during save on SIGTERM: $@");
    }
    exit 0;
};

# Time to suppress duplicate events
my $mute_time = 3600;

# In-memory caches grow with every query/IP seen (see prune_caches), so they
# are pruned periodically. The pruning interval equals mute_time: by then all
# mute entries are expired anyway, so dropping them does not change behavior.
my $prune_interval = $mute_time;
my $last_prune_time = time();

# Timestamps of IPs registered in $dns_cache (needed to prune old entries)
my %dns_cache_added_at;

# Log file path
my $log_file = '/var/log/unbound/unbound.log';

if (!-f $log_file) {
    log_warning("Log file $log_file does not exist yet, will wait for it");
}

# Track processed domains to avoid spam
# processed_domains->{domain_name}-{query_type}
my %processed_domains;

# Track IPs already added to ipset
my %ipset_added;

# DNS resolver instance
my $resolver = Net::DNS::Resolver->new(
    nameservers => [$dns_resolver],
    udp_timeout => 2,
    tcp_timeout => 2,
    retry       => 1,
    recurse     => 1,
);

log_info("Starting DNS monitor script");
log_debug("Debug mode is enabled");
log_info("Mute time set to $mute_time seconds");
if ($cache_enabled) {
    log_info("Query cache enabled (CACHE_ENABLED): repeated queries for a name are skipped within mute_time");
} else {
    log_info("Query cache disabled (CACHE_ENABLED): every matching query is processed");
}
log_info("Log file: $log_file");

# Main infinite log-processing loop
while (1) {
    eval {
        my $unbound_log = File::Tail->new(
            name               => $log_file,
            maxinterval        => 5,
            interval           => 1,
            ignore_nonexistent => 1,
        );

        if (!$unbound_log) {
            die "Failed to open $log_file: $!";
        }

        log_info("Successfully opened log file for monitoring");

        while (my $logline = $unbound_log->read) {
            next unless $logline;
            chomp($logline);

            # Periodic cleanup to keep the caches bounded
            if (time() - $last_prune_time >= $prune_interval) {
                prune_caches();
                $last_prune_time = time();
            }

            log_info("Processing log line: $logline");

            if ($logline =~ /info:\s+[\d\.]+\s+([^\s]+)\.\s+(A|HTTPS)\s+IN\s*$/) {
                my $domain = lc($1);
                my $q_type = uc($2) // 'A';

                next if (!$domain);

                log_info("Found $q_type query for domain: $domain");

                # Query cache: skip names handled recently. It is bypassed for
                # the domains from CHECK_ALWAYS and when the cache is disabled,
                # so they are resolved and processed on every query
                my $check_always = is_check_always($domain);
                my $use_cache = $cache_enabled && !$check_always;
                if ($use_cache && exists $processed_domains{$domain}{$q_type}) {
                    my $time_since = time() - $processed_domains{$domain}{$q_type};
                    if ($time_since < $mute_time) {
                        log_info("Skipping $domain (processed $time_since seconds ago, mute_time=$mute_time)");
                        next;
                    }
                }
                $processed_domains{$domain}{$q_type} = time() if $use_cache;
                if ($check_always) {
                    log_info("Domain $domain is in CHECK_ALWAYS, processed on every query");
                }

                my $action = match_domain($domain);
                if (!$action) {
                    log_info("No pattern match for domain: $domain");
                    next;
                }

                log_info("Domain $domain matched $action action pattern, resolving...");

                my @ipv4_list = resolve_domain_ipv4($domain,$q_type);
                if (!@ipv4_list) {
                    log_warning("No IPv4 addresses resolved for $domain");
                    next;
                }

                log_info("Resolved " . scalar(@ipv4_list) . " IP(s) for $domain IN $q_type");

                foreach my $ip (@ipv4_list) {
                    if ($ipset_exceptions->match_string($ip)) {
                        log_warning("Skipping ${ip} for ${domain}: excluded subnet");
                        next;
                        }
                    add_ip_to_ipset($ip, $domain, $action);
                }
            }
        }
    };

    if ($@) {
        log_error("Critical error in main loop: $@");
        log_info("Waiting 60 seconds before restart...");
        sleep(60);
    }
}

exit;

# Compile a suffix-match rule for a config domain entry: IDN -> punycode,
# trim leading/trailing dots, then build "(?:^|\.)escaped$" so the rule
# matches the name itself and all of its subdomains. Shared by the
# UNBOUND_PATTERNS and CHECK_ALWAYS rule sets.
sub build_domain_rule {
    my ($domain) = @_;
    my $punycode_domain = eval { domain_to_ascii($domain) } // $domain;
    $punycode_domain =~ s/^\s*\.//g;
    $punycode_domain =~ s/\.\s*$//g;
    my $escaped = quotemeta($punycode_domain);
    return {
        regex  => qr/(?:^|\.)${escaped}$/i,
        domain => lc($punycode_domain),
    };
}

sub match_domain {
    my ($domain) = @_;
    log_debug("Analyze domain $domain...");
    foreach my $rule (@search_rules) {
        if ($domain =~ $rule->{regex}) {
            log_info("Domain $domain matched pattern: " . $rule->{pattern});
            return $rule->{ipset};
        }
    }
    return undef;
}

# True when the queried name is listed in CHECK_ALWAYS itself or as one of
# its subdomains
sub is_check_always {
    my ($domain) = @_;
    return 0 unless @always_rules;
    foreach my $rule (@always_rules) {
        return 1 if $domain =~ $rule->{regex};
    }
    return 0;
}

# Resolve domain recursively, return list of unique IPv4 addresses
sub resolve_domain_ipv4 {
    my ($domain,$query_type) = @_;
    my %seen_ips;
    my %visited;

    log_debug("Starting recursive resolution for $domain");
    my @results = _resolve_recursive($domain, $query_type, \%seen_ips, \%visited);
    log_debug("Resolution for $domain returned " . scalar(@results) . " IP(s)");

    return @results;
}

# Recursive helper for CNAME/A/HTTPS resolution
sub _resolve_recursive {
    my ($name, $query_type, $seen_ips_ref, $visited_ref) = @_;
    $query_type = uc($query_type) // 'A';
    if (exists $visited_ref->{$name}) {
        log_debug("Prevented infinite loop at $name");
        return ();
    }
    $visited_ref->{$name} = 1;
    log_info("Resolving: $name (type: $query_type)");
    my $query = eval { $resolver->search($name, $query_type) };
    if (!$query || $@) {
        log_warning("DNS query failed for $name ($query_type): " . ($@ || "unknown error"));
        return ();
    }
    my @results;
    foreach my $rr ($query->answer) {
        if ($rr->type eq 'A') {
            my $ip = $rr->address;
            if (exists $seen_ips_ref->{$ip}) {
                log_debug("Duplicate IP $ip for $name, skipping");
                next;
            }
            $seen_ips_ref->{$ip} = 1;
            push @results, $ip;
            log_debug("Found A record: $name -> $ip");
        }
        elsif ($rr->type eq 'HTTPS') {
            log_debug("Processing HTTPS record for $name");
            # Extract IPs from the HTTPS record
            my @ips = extract_ips_from_https($rr);
            foreach my $ip (@ips) {
                if (!exists $seen_ips_ref->{$ip}) {
                    $seen_ips_ref->{$ip} = 1;
                    push @results, $ip;
                    log_info("Found IPv4 hint in HTTPS: $name -> $ip");
                }
            }
            # Get the target (if present)
            my $rdata = $rr->rdata;
            # Skip the priority field
            my $offset = 2;
            my $target = '';
            while ($offset < length($rdata) && substr($rdata, $offset, 1) ne "\x00") {
                $target .= substr($rdata, $offset, 1);
                $offset++;
            }
            # If there is a target and it is neither empty nor the current domain
            if ($target && $target ne '.' && $target ne '' && $target ne $name) {
                log_info("Following HTTPS target: $name -> $target");
                push @results, _resolve_recursive($target, 'A', $seen_ips_ref, $visited_ref);
            }
        }
        elsif ($rr->type eq 'CNAME') {
            my $cname = lc($rr->cname);
            log_info("Following CNAME: $name -> $cname");
            push @results, _resolve_recursive($cname, $query_type, $seen_ips_ref, $visited_ref);
        }
    }
    if (!@results && $query_type eq 'HTTPS') {
        log_debug("No IPs extracted from HTTPS record for $name");
    }
    return @results;
}

sub extract_ips_from_https {
    my ($rr) = @_;
    my @ips;
    my $rdata = $rr->rdata;
    my $offset = 0;
    # Read the priority (2 bytes)
    my $priority = unpack("n", substr($rdata, $offset, 2));
    $offset += 2;
    # Read the target (up to the null byte)
    while ($offset < length($rdata) && substr($rdata, $offset, 1) ne "\x00") {
        $offset++;
    }
    # Skip the null byte
    $offset++;
    # Read the parameters
    while ($offset + 4 <= length($rdata)) {
        my $key = unpack("n", substr($rdata, $offset, 2));
        my $len = unpack("n", substr($rdata, $offset + 2, 2));
        $offset += 4;
        last if $offset + $len > length($rdata);
        # ipv4hint
        if ($key == 4) {
            my $value = substr($rdata, $offset, $len);
            my @ip_ints = unpack("N*", $value);
            foreach my $ip_int (@ip_ints) {
                my $ip = join('.', unpack('C4', pack('N', $ip_int)));
                push @ips, $ip;
            }
        }
        $offset += $len;
    }
    return @ips;
}

# Add IP to Patricia cache and ipset if not already present
sub add_ip_to_ipset {
    my ($ip, $domain, $action) = @_;

    # Check Patricia cache first
    if ($dns_cache->match_string($ip)) {
        log_info("IP $ip already in Patricia cache, skipping");
        return;
    }

    # Check local ipset tracker
    my $set_name = $action;
    if (exists $ipset_added{$ip} && $ipset_added{$ip} eq $set_name) {
        log_info("IP $ip already tracked in $set_name, skipping");
        return;
    }

    # Add to Patricia cache
    $dns_cache->add_string($ip);
    $dns_cache_added_at{$ip} = time();

    # For direct action: skip if IP belongs to RU_IPS
    if ($action eq 'direct') {
        if ($ru_patricia->match_string($ip)) {
            log_info("IP $ip is in $RU_IPSET range, skipping addition to direct set");
            return;
        }
    }

    # For youtube action: skip if IP belongs to route_youtube
    if ($action eq 'youtube' && $youtube_direct && $route_youtube) {
        if ($route_youtube->match_string($ip)) {
            log_info("IP $ip is in custom $YTB_ROUTES_IPSET range, skipping addition to youtube set");
            return;
        }
    }

    # Check exists in loaded ipset data
    if ($ipsets_data{$action}->match_string($ip)) {
        log_info("IP $ip already in $action ipset, skipping addition to set");
        return;
    }

    # Prepare comment (whitelist-sanitized, may become empty)
    my $comment = prepare_comment($domain);

    # Execute ipset command in list form: the comment originates from DNS
    # log data, so it must never be reassembled into a shell command line
    my @ipset_cmd = ($IPSET, 'add', $set_name, $ip, '-exist');
    push @ipset_cmd, 'comment', $comment if length $comment;

    my $result = system(@ipset_cmd);
    log_debug("IPSET run: @ipset_cmd");
    if ($result == 0) {
        $ipset_added{$ip} = $set_name;
        log_info("Added $ip to $set_name (comment: $comment)");
        $ipsets_data{$action}->add_string($ip,$comment);
        if ($hook_enabled && -e $ipset_hook) {
            log_debug("Hook run: $ipset_hook $set_name $ip $comment");
            run_hook_async($ipset_hook, $set_name, $ip, $comment);
        }
    }
    else {
        log_error("Failed to add $ip to ipset, exit code: $result");
        $dns_cache->remove_string($ip);
        delete $dns_cache_added_at{$ip};
    }
}

# Spawn the hook without a shell and without leaving zombies: fork an
# intermediate child that exits right away (reaped below), while the
# grandchild detaches, redirects its output and exec()s the hook with an
# argument list. The targeted waitpid() never interferes with system().
sub run_hook_async {
    my ($hook, @hook_args) = @_;

    my $child = fork();
    if (!defined $child) {
        log_warning("Cannot fork for hook: $!");
        return;
    }
    if ($child == 0) {
        my $grandchild = fork();
        if (!defined $grandchild) {
            POSIX::_exit(1);
        }
        if ($grandchild == 0) {
            # Do not keep the single-instance lock in the detached process
            close(SELF);
            open(STDOUT, '>', '/dev/null');
            open(STDERR, '>', '/dev/null');
            exec($hook, @hook_args) or POSIX::_exit(1);
        }
        POSIX::_exit(0);
    }
    # Parent: wait only for the intermediate child (it exits immediately);
    # the grandchild is re-parented to init and reaped there
    waitpid($child, 0);
}

# Periodic cleanup of in-memory caches. Without it they grow without bound
# on a busy resolver: %processed_domains records every A/HTTPS query,
# $dns_cache and %ipset_added record every added IP, and the daemon
# eventually hits its systemd MemoryMax. Entries older than $mute_time are
# expired anyway, and re-processing them is idempotent: a re-appearing
# domain is simply re-resolved, and the Patricia mirror of the live ipset
# still reports known IPs, so nothing is added twice.
sub prune_caches {
    my $now = time();

    my $domains_before = scalar keys %processed_domains;
    foreach my $domain (keys %processed_domains) {
        foreach my $q_type (keys %{ $processed_domains{$domain} }) {
            if ($now - $processed_domains{$domain}{$q_type} >= $mute_time) {
                delete $processed_domains{$domain}{$q_type};
            }
        }
        delete $processed_domains{$domain}
            unless %{ $processed_domains{$domain} };
    }

    my $ips_before = scalar keys %dns_cache_added_at;
    foreach my $ip (keys %dns_cache_added_at) {
        next unless $now - $dns_cache_added_at{$ip} >= $mute_time;
        delete $dns_cache_added_at{$ip};
        delete $ipset_added{$ip};
        $dns_cache->remove_string($ip);
    }

    log_info(sprintf(
        'Cache pruning: domains %d -> %d, tracked IPs %d -> %d',
        $domains_before, scalar(keys %processed_domains),
        $ips_before, scalar(keys %dns_cache_added_at),
    ));
}

# Build a safe ipset comment from the domain in the DNS log: keep only a
# fixed whitelist of characters and cap the length (ipset limit is 255).
# The comment travels into ipset/hook arguments, so instead of trying to
# escape shell metacharacters, everything outside [A-Za-z0-9._-] is dropped.
sub prepare_comment {
    my ($template) = @_;
    my $original = $template;
    $template =~ s/[^A-Za-z0-9._-]//g;
    $template = substr($template, 0, 255);
    log_debug("Comment prepared: '$original' -> '$template'");
    return $template;
}

sub log_message {
    my ($level, $message) = @_;
    # WARNING is the name used in the daemon, WARN in the shell library
    my $weight = ($level eq 'WARNING') ? $LOG_LEVELS{WARN} : $LOG_LEVELS{$level};
    $weight = $LOG_LEVELS{INFO} unless defined $weight;
    return if $weight < $LOG_THRESHOLD;
    print "[$level] $message\n";
}

sub log_debug {
    log_message("DEBUG", $_[0]);
}

sub log_info {
    log_message("INFO", $_[0]);
}

sub log_warning {
    log_message("WARNING", $_[0]);
}

sub log_error {
    log_message("ERROR", $_[0]);
}

# === IPSET INITIALIZATION ===
sub init_ipsets {
    log_info("Initializing ipsets...");

    # Create the save directory if it does not exist
    if (!-d $ipset_dir) {
        eval {
            mkdir $ipset_dir or die "Cannot create $ipset_dir: $!";
            log_info("Created directory: $ipset_dir");
        };
        if ($@) {
            log_error("Failed to create directory $ipset_dir: $@");
            return;
        }
    }

    foreach my $set (keys %ipsets) {
        my $type = $ipsets{$set};
        my $file = "$ipset_dir/$set.conf";
        # Check whether the ipset already exists
        my $check = system("$IPSET list $set >/dev/null 2>&1");
        if ($check == 0) {
            log_info("ipset $set already exists, skipping restore/create");
            next;
        }
        # ipset does not exist, try to restore it from the file
        if (-f $file) {
            log_info("Restoring ipset $set from $file...");
            my $result = system("$IPSET restore < $file 2>/dev/null");
            if ($result != 0) {
                log_warning("Failed to restore $set from $file, exit code: $result, will create new");
                # Create a new one if the restore failed
                log_info("Creating ipset $set...");
                $result = system("$IPSET create $set $type comment 2>/dev/null");
                if ($result != 0) {
                    log_error("Failed to create ipset $set, exit code: $result");
                } else {
                    log_debug("Successfully created $set");
                }
            } else {
                log_debug("Successfully restored $set");
            }
        } else {
            # No file, create a new ipset
            log_info("Creating ipset $set...");
            my $result = system("$IPSET create $set $type comment 2>/dev/null");
            if ($result != 0) {
                log_error("Failed to create ipset $set, exit code: $result");
            } else {
                log_debug("Successfully created $set");
            }
        }
    }
}

sub save_ipsets {
    log_info("Saving ipsets to $ipset_dir...");

    # pattern sets plus the routing sets from ROUTE_VPN_IPSETS and, when the
    # bypass is on, the YouTube set (they are not in UNBOUND_IPSETS, but must
    # be restored at boot like everything else)
    my @route_sets = grep { defined && length } values %route_ipsets;
    push @route_sets, $YTB_ROUTES_IPSET if $youtube_direct;

    my %save_list = map { $_ => 1 } (keys %ipsets, @route_sets);
    # routing sets are created by the route scripts and may not exist (no
    # tunnel up yet) - their absence is not a save error
    my %is_route_only = map { $_ => 1 }
        grep { !exists $ipsets{$_} } @route_sets;

    foreach my $set (sort keys %save_list) {
        my $file = "$ipset_dir/$set.conf";
        my $tmp  = "$file.tmp";

        if ($is_route_only{$set} && system("$IPSET list -n $set >/dev/null 2>&1") != 0) {
            log_debug("Routing ipset $set does not exist, nothing to save");
            next;
        }

        my $cmd = "$IPSET save $set > $tmp 2>/dev/null";
        my $res = system($cmd);

        if ($res == 0) {
            eval {
                rename $tmp, $file or die "Cannot rename $tmp to $file: $!";
                log_info("Saved $set to $file");
            };
            if ($@) {
                log_error("Failed to rename temp file for $set: $@");
            }
        } else {
            eval { unlink $tmp };
            log_error("Failed to save $set, exit code: $res");
        }
    }
}

# === READ BASH CONFIG ===
sub read_bash_config {
    my ($file) = @_;
    my %config;
    open(my $fh, '<', $file) or die "Cannot open $file: $!";
    
    my $in_array = 0;
    my $array_name = '';
    
    while (my $line = <$fh>) {
        chomp $line;
        next if $line =~ /^\s*#/;
        next if $line =~ /^\s*$/;

        # 1. Handle the beginning of an array
        # Supports: VAR=(, declare -A VAR=(, declare -gA VAR=(, declare -g -A VAR=(
        # The array may also be closed on the same line: VAR=( item1 item2 )
        if (!$in_array && $line =~ /^\s*(?:declare\s+(?:-[a-zA-Z]+\s*)+)?(\S+)\s*=\s*\((.*)$/) {
            $array_name = $1;
            $in_array = 1;
            $in_array = 0 if _store_array_items(\%config, $array_name, $2);
            next;
        }

        # 2. Handle the end of an array and the items inside it: an unquoted
        # ')' closes the array, also when it follows the last item on its line
        if ($in_array) {
            $in_array = 0 if _store_array_items(\%config, $array_name, $line);
            next;
        }

        # 4. Plain variables (supports export VAR=)
        if ($line =~ /^\s*(?:export\s+)?(\S+)\s*=\s*(.*?)\s*$/) {
            my $name = $1;
            my $value = $2;
            $value =~ s/^["']//;
            $value =~ s/["']$//;
            $config{$name} = $value;
        }
    }
    close($fh);
    return %config;
}

# === PARSE ARRAY ITEMS ===
# Store the items parsed from one line of an array definition
sub _store_array_items {
    my ($config_ref, $array_name, $content) = @_;
    my ($rows, $closed) = _parse_array_content($content);

    foreach my $row (@$rows) {
        $config_ref->{$array_name}{$row->{key}} = $row->{value};
    }
    push(@{$config_ref->{$array_name.'_ARRAY'}}, @$rows);

    return $closed;
}

# Parse the items of one line of an array definition. Both forms found in
# the config are supported: [key]=value (maps such as UNBOUND_PATTERNS) and
# bare values (plain lists such as DETECT_IP_DOMAINS or CHECK_ALWAYS); a bare
# value is stored as key and value at once. Returns the list of rows and a
# flag telling whether an unquoted ')' closed the array on this line
sub _parse_array_content {
    my ($content) = @_;
    my ($tokens, $closed) = _split_array_tokens($content);
    my @rows;

    foreach my $token (@$tokens) {
        $token =~ s/^\s+//;
        $token =~ s/\s+$//;
        # tolerate a trailing comma after an item
        $token =~ s/,$//;
        next unless length $token;

        # Support both formats: [key]=value and key=value
        # \[? ... \]? - optional square brackets around the key
        if ($token =~ /^\[?([^\]=]+)\]?\s*=\s*(.*)\s*$/) {
            push(@rows, { key => $1, value => $2 });
        } else {
            push(@rows, { key => $token, value => $token });
        }
    }

    return (\@rows, $closed);
}

# Split the content of an array definition into items the way bash does:
# whitespace separates items, quoted parts keep their spaces (the quotes are
# dropped), an unquoted ')' closes the array and an unquoted '#' at the start
# of an item begins a comment. Returns the list of items and a flag telling
# whether the array was closed on this line
sub _split_array_tokens {
    my ($content) = @_;
    my @tokens;
    my $closed = 0;
    my $i = 0;
    my $len = length $content;

    while ($i < $len) {
        my $char = substr($content, $i, 1);

        # whitespace between items
        if ($char =~ /\s/) {
            $i++;
            next;
        }

        # unquoted comment up to the end of the line
        if ($char eq '#') {
            last;
        }

        my $token = '';
        while ($i < $len) {
            $char = substr($content, $i, 1);
            last if $char =~ /\s/;
            # an unquoted ')' closes the array (also right after an item:
            # "foo)" and a bare ")" between items both end up here)
            if ($char eq ')') {
                $closed = 1;
                last;
            }
            if ($char eq '"' || $char eq "'") {
                my $end = index($content, $char, $i + 1);
                $end = $len if $end < 0;    # unterminated quote: take the rest
                $token .= substr($content, $i + 1, $end - $i - 1);
                $i = $end + 1;
                next;
            }
            $token .= $char;
            $i++;
        }
        push(@tokens, $token) if length $token;
        last if $closed;
    }

    return (\@tokens, $closed);
}

# === LOAD IPSET INTO PATRICIA ===
sub load_ipset_data {
    my $ipset_name = shift;
    my $patricia_ref = shift;

    log_info("Loading ipset $ipset_name into Patricia tree...");

    # Check if ipset exists
    my $check = system("$IPSET list $ipset_name >/dev/null 2>&1");
    if ($check != 0) {
        log_warning("$ipset_name ipset does not exist, try create...");
        # Determine ipset type based on naming convention
        my $ipset_type = "hash:ip";
        if ($ipset_name eq $RU_IPSET) {
                # Strict match for RU_IPS
                $ipset_type = "hash:net";
                log_debug("$RU_IPSET detected, using hash:net type");
            }
            elsif ($ipset_name =~ /^route_/) {
                # Everything starting with 'route_'
                $ipset_type = "hash:net";
                log_debug("$ipset_name starts with 'route_', using hash:net type");
                }
                else { log_debug("$ipset_name using default hash:ip type"); }
        $check = system("$IPSET create $ipset_name $ipset_type family inet hashsize 1024 maxelem 2655360 comment");
        if ($check != 0) {
            log_warning("$ipset_name ipset does not exist and create failed, skipping load");
            return;
        }
        log_info("ipset $ipset_name created.");
    }

    # Use ipset list and parse output
    my $list_cmd = "$IPSET list $ipset_name";
    open(my $fh, "-|", $list_cmd) or do {
        log_error("Cannot run '$list_cmd': $!");
        return;
    };

    my $count = 0;
    while (my $line = <$fh>) {
        chomp $line;
        my $comment = '';
        # Format: IP[/mask] [comment "text"]
        # Examples:
        #   192.168.1.1
        #   149.154.175.209 comment "pluto-1.web.telegram.org"
        #   10.0.0.0/24 comment "internal network"
        if ($line =~ /^\s*(\d+\.\d+\.\d+\.\d+)(?:\/(\d+))?\s+(?:comment\s+)?(?:"([^"]*)"|(\S+))?\s*$/) {
            my $ip = $1;
            my $mask = $2 // 32;
            my $cidr = "$ip/$mask";
            my $comment_text = $3 // $4 // '';
            $comment_text =~ s/^"|"$//g;
            if ($comment_text) {
                $patricia_ref->add_string($cidr, \$comment_text);
            } else {
                $patricia_ref->add_string($cidr);
            }
            $count++;
            log_debug("Added $cidr to $ipset_name Patricia");
        } else {
            # Handle lines without optional parts
            if ($line =~ /^\s*(\d+\.\d+\.\d+\.\d+)(?:\/(\d+))?\s*$/) {
                my $ip = $1;
                my $mask = $2 // 32;
                my $cidr = "$ip/$mask";
                $patricia_ref->add_string($cidr);
                $count++;
                log_debug("Added $cidr to $ipset_name Patricia");
            }
        }
    }
    close $fh;
    log_info("Loaded $count networks from $ipset_name ipset");
}
