package Skynet::Mail::Template;

use v5.36;
use Carp qw(croak);
use MIME::Base64 qw(encode_base64);

use constant WEBSITE => 'https://skynet.intergalactic-trade.org/';
use constant FROM => 'skynet@intergalactic-trade.org';

# Accept one ordinary ASCII mailbox, not a list, display name or header.
sub valid_address ($address) {
    return 0 unless defined($address) && !ref($address) && length($address) <= 254;
    my ($local, $domain) = $address =~ /\A([A-Za-z0-9_+.%!-]+)\@([A-Za-z0-9.-]+)\z/;
    return 0 unless defined($domain) && length($local) <= 64;
    return 0 if $local =~ /\A\.|\.\z|\.\./;
    return $domain =~ /\A(?:[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\z/ ? 1 : 0;
}

# The website is a trusted configuration value, not a request field.
sub valid_website ($website) {
    return defined($website) && !ref($website)
        && $website =~ m{\Ahttps://[a-z0-9](?:[a-z0-9.-]*[a-z0-9])?(?::[1-9][0-9]{0,4})?/\z}
        && ($website !~ /:([0-9]+)\/\z/ || $1 <= 65535);
}

sub _date () {
    my ($sec, $min, $hour, $day, $month, $year, $weekday) = gmtime;
    my @months = qw(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec);
    my @days = qw(Sun Mon Tue Wed Thu Fri Sat);
    return sprintf '%s, %02d %s %04d %02d:%02d:%02d +0000',
        $days[$weekday], $day, $months[$month], $year + 1900, $hour, $min, $sec;
}

sub _escape ($text) {
    $text =~ s/&/&amp;/g;
    $text =~ s/</&lt;/g;
    $text =~ s/>/&gt;/g;
    $text =~ s/"/&quot;/g;
    $text =~ s/'/&#39;/g;
    return $text;
}

# All three messages use the same account-site colors and layout.
# Only the future account backend may supply verification or reset links.
sub message (%option) {
    my $from = delete($option{from}) // FROM;
    my $website = delete($option{website}) // WEBSITE;
    my $to = delete $option{to};
    my $kind = delete $option{kind};
    my $url = delete $option{url};
    croak 'Unknown mail template options' if %option;
    croak 'Invalid website URL' unless valid_website($website);
    croak 'Invalid sender address' unless valid_address($from);
    croak 'Invalid recipient address' unless valid_address($to);
    croak 'Unknown mail template' unless defined($kind) && !ref($kind);

    my ($subject, $heading, $body, $button, $note);
    if ($kind eq 'test') {
        croak 'Test messages do not accept a custom link' if defined $url;
        $url = $website;
        ($subject, $heading, $body, $button, $note) = (
            'Skynet mail test', 'Mail delivery test',
            'Skynet successfully sent this test message through its mail service.',
            'Open Skynet', 'This is a test. No changes were made to your account.',
        );
    } elsif ($kind eq 'verification') {
        ($subject, $heading, $body, $button, $note) = (
            'Verify your Skynet email', 'Verify your email',
            'Confirm that this email address belongs to you.',
            'Verify email', 'If you did not request this, you can ignore this message.',
        );
    } elsif ($kind eq 'reset') {
        ($subject, $heading, $body, $button, $note) = (
            'Reset your Skynet website password', 'Reset your website password',
            'Follow the link below to choose a new website password. This link expires in 30 minutes and can be used only once. Your game password will not change.',
            'Reset password', 'If you did not request this, you can ignore this message.',
        );
    } else {
        croak 'Unknown mail template';
    }

    # Never permit a different host, credentials in a URL, whitespace, or HTML.
    croak 'Invalid Skynet account link' unless defined($url) && !ref($url)
        && length($url) <= 1024 && $url =~ /\A\Q$website\E[A-Za-z0-9._~%\/?#=&+\-]*\z/;

    my $plain = "$heading\r\n\r\n$body\r\n\r\n$button: $url\r\n\r\n$note\r\n\r\nSkynet | Player account\r\n";
    my $link = _escape($url);
    my $html = <<"HTML";
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>$subject</title>
</head>
<body style="margin:0;padding:0;background-color:#101820;color:#e5edf2;font-family:Arial,Helvetica,sans-serif;">
<table role="presentation" width="100%" cellspacing="0" cellpadding="0" bgcolor="#101820" style="background-color:#101820;">
<tr><td align="center" style="padding:32px 12px;">
<table role="presentation" width="100%" cellspacing="0" cellpadding="0" style="max-width:540px;">
<tr><td style="padding:0 0 18px 0;border-bottom:1px solid #324552;">
<span style="color:#ffb455;font-size:22px;font-weight:bold;letter-spacing:3px;">SKYNET</span>
<span style="color:#a8b7c3;font-size:13px;">&nbsp; Player account</span>
</td></tr>
<tr><td style="padding-top:24px;">
<table role="presentation" width="100%" cellspacing="0" cellpadding="0" bgcolor="#18252e" style="background-color:#18252e;border:1px solid #324552;border-radius:10px;">
<tr><td style="padding:28px 24px;color:#e5edf2;font-size:16px;line-height:1.55;">
<h1 style="margin:0 0 12px 0;color:#e5edf2;font-size:25px;line-height:1.25;">$heading</h1>
<p style="margin:0 0 24px 0;color:#a8b7c3;">$body</p>
<table role="presentation" cellspacing="0" cellpadding="0">
<tr><td bgcolor="#ffb455" style="background-color:#ffb455;border-radius:6px;">
<a href="$link" style="display:inline-block;color:#101820;font-weight:bold;text-decoration:none;padding:12px 24px;">$button</a>
</td></tr>
</table>
<p style="margin:24px 0 6px 0;color:#a8b7c3;font-size:13px;">If the button does not work, copy this link into your browser:</p>
<p style="margin:0;word-break:break-all;font-size:13px;"><a href="$link" style="color:#ffb455;">$link</a></p>
</td></tr></table>
</td></tr>
<tr><td style="padding:20px 4px;color:#a8b7c3;font-size:13px;line-height:1.5;">$note</td></tr>
</table>
</td></tr></table>
</body>
</html>
HTML
    $html =~ s/\r?\n/\r\n/g;
    # The underscore cannot occur in either base64-encoded body.
    my $boundary = 'skynet_multipart_alternative';
    return join("\r\n",
        "From: Skynet <$from>",
        "To: <$to>",
        "Subject: $subject",
        'Date: ' . _date(),
        'MIME-Version: 1.0',
        qq(Content-Type: multipart/alternative; boundary="$boundary"),
        '',
        "--$boundary",
        'Content-Type: text/plain; charset=UTF-8',
        'Content-Transfer-Encoding: base64',
        '',
        encode_base64($plain, "\r\n") . "--$boundary",
        'Content-Type: text/html; charset=UTF-8',
        'Content-Transfer-Encoding: base64',
        '',
        encode_base64($html, "\r\n") . "--$boundary--",
        '',
    );
}

1;
