use v5.36;
use Test::More;
use MIME::Base64 qw(decode_base64);
use Skynet::Mail::Template;

sub render (%params) {
    return Skynet::Mail::Template::message(to => 'player@example.org', %params);
}

sub parts ($mail) {
    my ($boundary) = $mail =~ /boundary="([^"]+)"/;
    my @parts = split /\Q--$boundary\E/, $mail;
    my @bodies;
    for my $part (@parts[1, 2]) {
        my ($headers, $encoded) = split /\r\n\r\n/, $part, 2;
        like($headers, qr/Content-Transfer-Encoding: base64/, 'MIME encoding header');
        push @bodies, decode_base64($encoded);
    }
    return @bodies;
}

my $test = render(kind => 'test');
like($test, qr/\AFrom: Skynet <skynet\@intergalactic-trade\.org>\r\nTo: <player\@example\.org>\r\n/, 'sender and recipient headers');
like($test, qr/^Subject: Skynet mail test\r$/m, 'test subject');
like($test, qr/^Date: \w{3}, \d{2} \w{3} \d{4} \d\d:\d\d:\d\d \+0000\r$/m, 'date header');
like($test, qr/MIME-Version: 1\.0\r\nContent-Type: multipart\/alternative/, 'multipart message');
like($test, qr/Content-Type: text\/plain; charset=UTF-8/, 'plain text fallback');
like($test, qr/Content-Type: text\/html; charset=UTF-8/, 'HTML email');
unlike($test, qr/(?<!\r)\n|\r(?!\n)/, 'only CRLF line breaks');
ok(!grep(length($_) > 998, split(/\r\n/, $test)), 'valid MIME line lengths');
my ($plain, $html) = parts($test);
like($plain, qr/Mail delivery test/, 'plain text content');
like($plain, qr{https://skynet\.intergalactic-trade\.org/}, 'plain text link');
like($html, qr/SKYNET/, 'Skynet brand');
like($html, qr/Mail delivery test/, 'styled test message');
for my $color (('#101820', '#18252e', '#ffb455', '#e5edf2', '#a8b7c3', '#324552')) {
    like($html, qr/\Q$color\E/, "account site color $color");
}
unlike($html, qr/<(?:script|img|link)\b/i, 'no external assets or scripts');

for my $kind (qw(verification reset)) {
    my $link = "https://skynet.intergalactic-trade.org/#$kind=example&source=mail";
    my ($text, $styled) = parts(render(kind => $kind, url => $link));
    like($text, qr/\Q$link\E/, "$kind has a plain text link");
    my $escaped = $link;
    $escaped =~ s/&/&amp;/g;
    like($styled, qr/href="\Q$escaped\E"/, "$kind link safely escaped");
    like($styled, qr/If you did not request this/, "$kind has an ignore notice");
}

for my $address ('player+mail@example.org', 'my.name@some.sub-domain.org') {
    ok(Skynet::Mail::Template::valid_address($address), 'common mailbox accepted');
}
for my $address ("victim\@example.org\r\nBcc: attacker\@example.org", 'a@example.org,b@example.org',
    'Name <player@example.org>', 'a..b@example.org', 'a@-example.org', 'a@example..org', undef) {
    ok(!Skynet::Mail::Template::valid_address($address), 'invalid mailbox rejected');
    ok(!eval { render(kind => 'test', to => $address); 1 }, 'invalid recipient rejected before rendering');
}
ok(!eval { render(kind => 'test', from => "a\@example.org\r\nBcc: b\@example.org"); 1 }, 'sender header injection rejected');
for my $link ('http://skynet.intergalactic-trade.org/', 'https://evil.example/',
    'https://skynet.intergalactic-trade.org.evil.example/', 'https://skynet.intergalactic-trade.org@evil.example/',
    'https://skynet.intergalactic-trade.org/" onclick="bad', undef) {
    ok(!eval { render(kind => 'reset', url => $link); 1 }, 'unsafe account link rejected');
}
ok(!eval { render(kind => 'unknown'); 1 }, 'unknown template rejected');
ok(!eval { render(kind => 'test', url => 'https://skynet.intergalactic-trade.org/'); 1 }, 'test link fixed');

done_testing;
