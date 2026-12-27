use v5.36;
use utf8;
use Test::More;
use FindBin;
use File::Basename qw(dirname);
use lib "$FindBin::Bin/../lib";
use Skynet::Desktop::View qw(replace_text replace_log show_page replace_choices set_visible bind_chat_send);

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
for my $page (qw(server account alliance chat asteroids server)) {
    show_page($main, $page);
    ok($ctx->update, "$page layout updated");
    for my $name (qw(server account alliance chat asteroids)) {
        is($main->get_element_by_id("page-$name")->get_property('display'),
            $name eq $page ? 'block' : 'none', "$page: $name display property");
    }
}
replace_choices($main, 'member-choice', 'Choose member',
    [{ id => 12, name => 'Test {{pilot}} <&>' }, { id => 13, name => 'Other pilot' }], 12);
ok($main->get_element_by_id('member-choice'), 'native member dropdown rebuilt');
$ctx->update;
# Check the shared chat layout with real RmlUi geometry and native input events.
$ctx->set_dimensions(900, 760);
show_page($main, 'chat');
set_visible($main, 'chat-unavailable', 0);
set_visible($main, 'chat-panel', 1);
set_visible($main, 'chat-alliance', 1, 'inline-block');
my $chat_log = $main->get_element_by_id('chat-log');
my $input = $main->get_element_by_id('chat-text');
my $send = $main->get_element_by_id('chat-send');
my $composer = $main->get_element_by_id('chat-composer');
$ctx->update;
my (undef, $log_y, undef, $log_h) = $chat_log->bounding_box;
my (undef, $composer_y) = $composer->bounding_box;
my ($input_x, $input_y, $input_w, $input_h) = $input->bounding_box;
my ($send_x, $send_y, undef, $send_h) = $send->bounding_box;
cmp_ok($composer_y, '>=', $log_y + $log_h, 'composer is below transcript');
cmp_ok(abs($input_y - $send_y), '<=', 1, 'input and Send align vertically');
cmp_ok(abs($input_h - $send_h), '<=', 1, 'input and Send have equal heights');
cmp_ok($send_x, '>=', $input_x + $input_w, 'Send appears beside input');

my $requests = 0;
bind_chat_send($main, sub { ++$requests });
$send->dispatch_event('click');
is($requests, 1, 'native click queues send');
SKIP: {
    my $font = dirname($INC{'RmlUi.pm'}) . '/RmlUi/fonts/LatoLatin-Regular.ttf';
    skip 'bundled RmlUi font unavailable', 4 unless -f $font && RmlUi::load_font_face($font);
    $main->set_property('font-family', 'LatoLatin');
    $ctx->update;
    ok($input->focus, 'chat input takes keyboard focus');
    $ctx->process_text_input('hello');
    is($requests, 1, 'native typing does not submit');
    # RmlUi 6.3 Input.h: KI_RETURN = 72 and KI_NUMPADENTER = 61.
    $ctx->process_key_down(72);
    $ctx->process_key_up(72);
    is($requests, 2, 'native Enter queues send');
    $ctx->process_key_down(61);
    $ctx->process_key_up(61);
    is($requests, 3, 'native keypad Enter queues send');
}
my @errors = grep { /Failed to instance text element|double curly brackets|data expression/i } @{ $system->{messages} };
is_deeply(\@errors, [], 'no data binding or instancing warnings');
$ctx->close;
RmlUi::shutdown();
done_testing;
