# Skynet email

Skynet uses an external SMTP sender to deliver account email. The server
does not need to run a mail server or keep an SMTP password in its own
configuration.

The mail module runs the sender in a separate process using Linux::Event.
The game and website event loop can keep handling requests while the SMTP
server responds. Each send has a 30-second timeout. Up to four mail jobs
can run at once.

## Set up the sender

Install `msmtp` on the VPS. Configure it as the same Linux user who runs
Skynet. On the test VPS, that user is `debian`.

The sender uses the default account in that user's `~/.msmtprc`. Keep
the file private with `chmod 600 ~/.msmtprc`. Do not commit this file or
your SMTP password to Git.

The production mailbox is `skynet@intergalactic-trade.org`. Its SMTP
server is `mail.intergalactic-trade.org` on port 465 with TLS enabled and
STARTTLS disabled (TLS starts as soon as the connection opens). Use the
mailbox password, not a Skynet player password.

## Test delivery

From the server repository on the VPS, as the Skynet service user:

```sh
perl tools/skynet-mail-test you@example.org
```

Replace the example address with your own. The command sends one real
test email. Check your inbox and junk folder. A successful result means
the SMTP service accepted the message, not that it reached the inbox.

The test message uses the account site's dark colors, orange button and
Skynet branding. It also includes a plain-text version. No remote images,
fonts or scripts are needed.

## Use the mail module

```perl
my $mail = Skynet::Mail->new(loop => $loop);
$mail->send({ kind => 'test', to => 'you@example.org' }, sub ($reply) {
    if ($reply->{ok}) {
        # The SMTP sender accepted the message.
    } else {
        # Delivery failed, timed out, or the mail service was busy.
    }
});
```

Keep the mail object alive until all pending jobs have finished. The
callback receives a hash with `ok` and, on failure, a short `error`.
A message that cannot be started may fail immediately. Invalid template
inputs raise an exception. The module passes messages to the sender on
stdin, without a shell. It does not log the SMTP output or email contents.

The default command is `/usr/bin/msmtp -t`. Tests replace it with a fake
sender. The sender address defaults to `skynet@intergalactic-trade.org`.

When the account website is enabled, it uses the same mail sender
automatically. New signups request a verification email. Existing players
can sign in and request a link from account settings. The link uses the
configured HTTPS website origin. The link is valid for 24 hours and can
be used only once. A new request replaces any older pending link.

An accepted mail job is not proof of delivery. If a message does not
arrive, sign in and request another. The previously verified address
remains in place until the replacement is verified. See
[website accounts](web-accounts.md) for details.

Players with a verified email address can use **Forgot password?** on
the login page. The reset email uses the same styling and contains a
one-use link valid for 30 minutes. Requests give the same acknowledgement
whether or not the account and address match. The sender uses the verified
address saved in the database, not an address supplied by the request.

## Automated tests

```sh
prove -lv t/90-mail-template.t t/91-mail-transport.t
```

The tests do not use SMTP or send real email.
