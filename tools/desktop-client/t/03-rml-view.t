use v5.36;
use utf8;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Skynet::Desktop::View qw(replace_text replace_log show_page replace_choices);

# This test uses the real native library in headless mode when available.
plan skip_all => 'RmlUi 0.06 or later is not installed'
    unless eval { require RmlUi; RmlUi->VERSION(0.06); 1 };

{
    package Local::Log;

    # Capture native RmlUi diagnostics instead of printing them.
    sub new ($class) { bless { messages => [] }, $class }

    # Record warnings and errors from the native parser.
    sub log_message ($self, $level, $message) {
        push @{ $self->{messages} }, $message;
        return 0;
    }
}

# Encode the serialized representation expected from RmlUi's text nodes.
sub serialized ($text) {
    $text =~ s/&/&amp;/g;
    $text =~ s/</&lt;/g;
    $text =~ s/>/&gt;/g;
    $text =~ s/"/&quot;/g;
    return $text;
}

my $system = Local::Log->new;
ok(RmlUi::initialize(system => $system), 'headless RmlUi initialized') or BAIL_OUT('RmlUi initialization failed');
my $ctx = RmlUi::create_context('skynet-view-test', 400, 300);
my $doc = $ctx->load_document_from_string('<rml><body><div id="log"/><div id="identity"/></body></rml>');
my $log = $doc->get_element_by_id('log');
my $identity = $doc->get_element_by_id('identity');

my @messages = (
    'OUT {"action":"system.ping"}',
    'IN  {"action":"account.login_result","ok":1,"player":{"username":"test","id":1},"character":{"name":"testpilot","id":2}}',
    'IN  {"value":"{{binding}} <div> & café"}',
);
replace_log($log, @messages);
is($log->child_count, scalar @messages, 'all rows instantiated despite nested JSON');
for my $i (0..$#messages) {
    is($log->child($i)->get_inner_rml, serialized($messages[$i]), "row $i retained its literal contents");
}
replace_text($identity, 'Pilot {{literal}} & <x>');
is($identity->get_inner_rml, serialized('Pilot {{literal}} & <x>'), 'identity text stays literal');
replace_log($log, $messages[1]);
is($log->child_count, 1, 'refresh replaces log without duplicates');
is($log->child(0)->get_inner_rml, serialized($messages[1]), 'refreshed nested JSON preserved');
my $main = $ctx->load_document("$FindBin::Bin/../share/main.rml");
ok($main, 'desktop RML and stylesheet loaded') or BAIL_OUT('Desktop document could not be loaded');
$main->show;
for my $page (qw(server account alliance chat server)) {
    show_page($main, $page);
    ok($ctx->update, "$page layout updated");
    for my $name (qw(server account alliance chat)) {
        is($main->get_element_by_id("page-$name")->get_property('display'),
            $name eq $page ? 'block' : 'none', "$page: $name display property");
    }
}
replace_choices($main, 'member-choice', 'Choose member',
    [{ id => 12, name => 'Test {{pilot}} <&>' }, { id => 13, name => 'Other pilot' }], 12);
ok($main->get_element_by_id('member-choice'), 'native member dropdown rebuilt');
$ctx->update;
my @errors = grep { /Failed to instance text element|double curly brackets|data expression/i } @{ $system->{messages} };
is_deeply(\@errors, [], 'no data binding or instancing warnings');
$ctx->close;
RmlUi::shutdown();
done_testing;
