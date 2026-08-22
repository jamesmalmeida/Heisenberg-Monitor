#!/usr/bin/perl
use strict;
use warnings;
use File::Temp qw(tempfile);
use Cwd qw(abs_path);
use File::Basename qw(dirname);

# Load credentials from graph_mailer.conf (gitignored, never committed)
# abs_path(__FILE__) resolves through symlinks to the real script location
my %config;
my $config_file = dirname(abs_path(__FILE__)) . '/graph_mailer.conf';
open(my $cfg, '<', $config_file) or die "Cannot open $config_file: $!\nCopy graph_mailer.conf.example to graph_mailer.conf and fill in your credentials.\n";
while (<$cfg>) {
    chomp;
    next if /^\s*#/ || /^\s*$/;
    if (/^([A-Z_]+)=(.+)$/) { $config{$1} = $2 }
}
close $cfg;

my $CLIENT_ID     = $config{CLIENT_ID}     or die "Missing CLIENT_ID in $config_file\n";
my $CLIENT_SECRET = $config{CLIENT_SECRET} or die "Missing CLIENT_SECRET in $config_file\n";
my $TENANT_ID     = $config{TENANT_ID}     or die "Missing TENANT_ID in $config_file\n";
my $SENDER_EMAIL  = $config{SENDER_EMAIL}  or die "Missing SENDER_EMAIL in $config_file\n";

sub urlencode {
    my $s = shift;
    $s =~ s/([^A-Za-z0-9\-_.~])/sprintf("%%%02X", ord($1))/ge;
    return $s;
}

sub json_escape {
    my $s = shift;
    $s =~ s/\\/\\\\/g;
    $s =~ s/"/\\"/g;
    $s =~ s/\r?\n/\\n/g;
    $s =~ s/\t/\\t/g;
    return $s;
}

sub build_recipients {
    my $field = shift;
    my @addrs = split /\s*,\s*/, $field;
    return join(',', map { sprintf('{"emailAddress":{"address":"%s"}}', json_escape($_)) } @addrs);
}

my $raw = do { local $/; <STDIN> };

my %headers;
my $body = '';
my $in_headers = 1;
my $last_header = '';
for my $line (split /\n/, $raw) {
    $line =~ s/\r$//;
    if ($in_headers) {
        if ($line eq '') {
            $in_headers = 0;
        } elsif ($line =~ /^\s/ && $last_header) {
            $headers{$last_header} .= ' ' . $line;
            $headers{$last_header} =~ s/^\s+|\s+$//g;
        } elsif ($line =~ /^([A-Za-z0-9\-]+):\s*(.*)$/) {
            $last_header = lc($1);
            $headers{$last_header} = $2;
        }
    } else {
        $body .= $line . "\n";
    }
}

my $to      = $headers{to}      // '';
my $cc      = $headers{cc}      // '';
my $subject = $headers{subject} // '';

if ($subject =~ /=\?[Uu][Tt][Ff]-8\?[Qq]\?([^?]+)\?=/) {
    (my $qp = $1) =~ s/_/ /g;
    $qp =~ s/=([0-9A-Fa-f]{2})/chr(hex($1))/ge;
    $subject = $qp;
}

die "Missing To or Subject\n" unless $to && $subject;

my $token_data = "client_id="     . urlencode($CLIENT_ID)
    . "&scope="         . urlencode("https://graph.microsoft.com/.default")
    . "&client_secret=" . urlencode($CLIENT_SECRET)
    . "&grant_type=client_credentials";

my ($tf1, $tf1_name) = tempfile(UNLINK => 1);
print $tf1 $token_data;
close $tf1;

my $token_url  = "https://login.microsoftonline.com/$TENANT_ID/oauth2/v2.0/token";
my $token_json = `curl -s -X POST "$token_url" -H "Content-Type: application/x-www-form-urlencoded" --data-binary \@$tf1_name`;

my ($access_token) = $token_json =~ /"access_token":"([^"]+)"/;
die "Could not acquire token: $token_json\n" unless $access_token;

my $cc_fragment = $cc ? sprintf(',"ccRecipients":[%s]', build_recipients($cc)) : '';

my $payload = sprintf(
    '{"message":{"subject":"%s","body":{"contentType":"HTML","content":"%s"},"toRecipients":[%s]%s}}',
    json_escape($subject),
    json_escape($body),
    build_recipients($to),
    $cc_fragment
);

my ($tf2, $tf2_name) = tempfile(UNLINK => 1);
print $tf2 $payload;
close $tf2;

my $graph_url = "https://graph.microsoft.com/v1.0/users/$SENDER_EMAIL/sendMail";
my $resp_file = "/tmp/graph_mailer_resp_$$.txt";
my $http_code = `curl -s -o $resp_file -w "%{http_code}" -X POST "$graph_url" -H "Authorization: Bearer $access_token" -H "Content-Type: application/json" --data-binary \@$tf2_name`;

if ($http_code != 202) {
    my $resp_body = '';
    if (open(my $rfh, '<', $resp_file)) {
        local $/;
        $resp_body = <$rfh>;
        close $rfh;
    }
    print STDERR "graph_mailer: failed (HTTP $http_code): $resp_body\n";
    unlink $resp_file;
    exit 1;
}

unlink $resp_file;
exit 0;
