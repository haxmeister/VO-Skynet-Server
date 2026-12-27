use v5.36;
use utf8;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Skynet::Desktop::View qw(visible_controls show_page replace_choices character_rows member_rows has_permission bind_chat_send);

# Supply defaults for rendering without a running server.
sub visibility (%state) {
    return visible_controls(
        status => 'Connected', player => undef, character => undef,
        membership_known => 0, alliance => undef, simulate => 0, game_session => 0,
        characters_known => 0, character_count => 0,
        removable_count => 0, invitation_count => 0, target_count => 0, %state);
}

my $player = { id => 1, username => 'pilot' };
my $character = { id => 2, name => 'Pilot' };
my %identity = (player => $player, character => $character);
my $v = visibility(status => 'Disconnected', %identity);
ok($v->{connect} && !$v->{disconnect}, 'disconnected client shows Connect');
ok($v->{'account-offline'} && !$v->{'account-session'}, 'offline account actions hidden');
ok(!$v->{'alliance-panel'}, 'offline alliance actions hidden');
ok(!$v->{'chat-panel'} && $v->{'chat-unavailable'}, 'offline chat hidden');

$v = visibility();
ok($v->{disconnect} && !$v->{connect}, 'connected client shows Disconnect');
ok($v->{'account-login-panel'} && !$v->{'game-test-controls'}, 'normal login has no simulated character field');
ok(visibility(simulate => 1)->{'game-test-controls'}, 'simulator offers game character field');

$v = visibility(player => $player, characters_known => 1);
ok($v->{'account-session'} && !$v->{'account-login-panel'}, 'logged-in account shows logout, not login');
ok($v->{'character-panel'} && $v->{'character-empty'}, 'account without characters explains next step');
ok(!$v->{'alliance-panel'} && $v->{'alliance-unavailable'}, 'alliance requires selected character');
ok(!$v->{'chat-panel'}, 'chat requires selected character');

$v = visibility(%identity, simulate => 1, game_session => 1, character_count => 2);
ok($v->{'character-panel'} && $v->{'character-roster'}, 'game session shows all linked characters');
ok($v->{'character-locked'} && !$v->{'character-switch-controls'}, 'game session cannot change selected character');
ok(visibility(%identity, simulate => 1, character_count => 2)->{'character-switch-controls'}, 'simulator desktop session may select character');
$v = visibility(%identity, character_count => 2);
ok($v->{'character-roster'} && $v->{'character-switch-controls'}, 'normal desktop shows roster and selector');
ok(!visibility(player => $player, character_count => 0)->{'character-switch-controls'}, 'no empty selector');
my @characters = ($character, { id => 3, name => 'Alternate Pilot' });
is_deeply([character_rows(\@characters, 2)], ['Pilot (active)', 'Alternate Pilot'], 'all linked characters listed with active marker');
is_deeply([character_rows(\@characters, 3)], ['Pilot', 'Alternate Pilot (active)'], 'active marker follows character selection');
is_deeply([character_rows(\@characters)], ['Pilot', 'Alternate Pilot'], 'account without active selection still shows all characters');
is_deeply([character_rows([])], [], 'empty roster stays empty');
ok($v->{'alliance-panel'} && !$v->{'alliance-join-panel'}, 'unknown membership not treated as unallied');

$v = visibility(%identity, membership_known => 1, invitation_count => 1);
ok($v->{'alliance-join-panel'} && $v->{'invitation-actions'}, 'unallied character can create or accept invitations');
ok(!$v->{'alliance-member-panel'} && !$v->{'alliance-invite-panel'}, 'unallied character cannot manage members');
ok($v->{'chat-panel'} && !$v->{'chat-alliance'}, 'unallied character can only use public chat');

$v = visibility(%identity, membership_known => 1, alliance => { role => 'member' }, removable_count => 2, target_count => 1);
ok($v->{'alliance-member-panel'} && $v->{'alliance-leave'}, 'ordinary member sees roster and leave');
ok($v->{'chat-panel'} && $v->{'chat-alliance'}, 'ordinary member sees both chat channels');
ok($v->{'intel-panel'} && !$v->{'intel-simulator'}, 'desktop member can view intelligence but not simulate sightings');
ok(visibility(%identity, simulate => 1, game_session => 1)->{'intel-simulator'},
    'explicit game simulator exposes test controls');
ok(!visibility(%identity, simulate => 1, game_session => 0)->{'intel-simulator'},
    'desktop login in simulator does not expose reporting controls');
ok(!$v->{'alliance-join-panel'} && !$v->{'alliance-invite-panel'}, 'ordinary member sees no admin actions');
ok(!$v->{'member-management'} && !$v->{'invite-actions'}, 'member without grants cannot invite or remove');

$v = visibility(%identity, membership_known => 1,
    alliance => { role => 'member', permissions => ['invite'] }, removable_count => 2, target_count => 1);
ok($v->{'alliance-invite-panel'} && $v->{'invite-actions'}, 'delegated member can invite');
ok(!$v->{'member-management'} && $v->{'alliance-leave'}, 'invite grant does not allow managing other members');
ok(!has_permission({ role => 'member', permissions => [] }, 'invite'), 'empty grants deny invitations');
is_deeply([member_rows([
    { name => 'Founder', role => 'administrator', permissions => ['invite'] },
    { name => 'Pilot', role => 'member', permissions => ['invite'] },
    { name => 'New Pilot', role => 'member', permissions => [] },
])], ['Founder - Administrator', 'Pilot - Member (can invite)', 'New Pilot - Member'],
    'member roster marks delegated invitation permission');
is_deeply([member_rows([
    { name => 'Reader', role => 'member', permissions => ['asteroid_read'] },
    { name => 'Scanner', role => 'member', permissions => ['asteroid_write'] },
    { name => 'Both', role => 'member', permissions => ['asteroid_read', 'asteroid_write'] },
])], ['Reader - Member (read asteroids)', 'Scanner - Member (submit scans)',
    'Both - Member (read asteroids) (submit scans)'],
    'member roster distinguishes asteroid read and write grants');

$v = visibility(%identity, membership_known => 1, alliance => { role => 'administrator' }, removable_count => 2, target_count => 1);
ok($v->{'alliance-invite-panel'} && $v->{'member-management'} && $v->{'invite-actions'}, 'administrator sees management and invitation controls');
ok(!$v->{'alliance-leave'} && !$v->{'alliance-join-panel'}, 'administrator cannot leave or create another alliance');

# Supply a small DOM fixture so tabs and named choices can be checked headlessly.
{
    package Local::Document;
    # Create a recording document.
    sub new ($class) { bless {}, $class }
    # Create each element on first access.
    sub get_element_by_id ($self, $id) { $self->{$id} //= bless {}, 'Local::Node' }
    package Local::Node;
    # Record style changes.
    sub set_property ($self, $key, $value) { $self->{style}{$key} = $value }
    # Record class changes.
    sub set_attribute ($self, $key, $value) { $self->{attrs}{$key} = $value }
    # Record native event listeners so button and keyboard behavior can be tested.
    sub add_event_listener ($self, $event, $callback) { $self->{events}{$event} = $callback }
    # Record the complete dropdown replacement.
    sub set_inner_rml ($self, $markup) { $self->{markup} = $markup }
}
my $doc = Local::Document->new;
for my $page (qw(server account alliance chat asteroids intelligence server)) {
    show_page($doc, $page);
    for my $name (qw(server account alliance chat asteroids intelligence)) {
        is($doc->{"page-$name"}{style}{display}, $name eq $page ? 'block' : 'none', "$page: $name visibility");
        is($doc->{"tab-$name"}{attrs}{class}, $name eq $page ? 'tab active' : 'tab', "$page: $name highlight");
    }
}

replace_choices($doc, 'member-choice', 'Choose member', [
    { id => 12, name => 'Pilot <&> {{x}}' }, { id => 13, name => 'Other pilot' },
], 12);
my $markup = $doc->{'member-choice-container'}{markup};
like($markup, qr/<option value="12" selected="selected">Pilot &lt;&amp;&gt; &#123;\x{2060}&#123;x&#125;\x{2060}&#125;<\/option>/,
    'named choice escapes markup and binding characters and retains internal ID');
like($markup, qr/<option value="13">Other pilot<\/option>/, 'second member uses own ID');
replace_choices($doc, 'member-choice', 'Choose member', []);
unlike($doc->{'member-choice-container'}{markup}, qr/Other pilot/, 'changing character clears previous choices');

# Both input methods queue the same action; ordinary text changes do not send.
my $send_requests = 0;
bind_chat_send($doc, sub { ++$send_requests });
my $change = $doc->{'chat-text'}{events}{change};
$change->({ parameters => { value => 'typing', linebreak => 0 } });
is($send_requests, 0, 'typing does not send');
$change->({ parameters => { value => 'message', linebreak => 1 } });
is($send_requests, 1, 'Enter queues send');
$doc->{'chat-send'}{events}{click}->({});
is($send_requests, 2, 'button queues the same send action');

# Check that every visibility ID and tab exists in the actual document.
open my $rml, '<', "$FindBin::Bin/../share/main.rml" or die $!;
my $markup_file = do { local $/; <$rml> };
my %ids;
$ids{$1}++ while $markup_file =~ /\bid="([^"]+)"/g;
for my $id (sort keys %$v, qw(permission-choice permission-choice-container permission-grant permission-revoke chat-public chat-refresh chat-send chat-text chat-log chat-composer chat-channel-label asteroid-sector asteroid-ore asteroid-ore-container asteroid-group-by asteroid-group-by-container asteroid-scope asteroid-scope-container asteroid-ore-summary asteroid-minimum asteroid-search asteroid-summary asteroid-results asteroid-previous asteroid-next intel-alliance-label intel-refresh intel-current-sector intel-sector intel-update intel-clear-sector intel-observed intel-report intel-presence-summary intel-presence-list intel-sighting-summary intel-sighting-list intel-live-tab intel-standings-tab intel-live-view intel-standings-view standing-reader standing-search standing-search-button standing-reload standing-summary standing-results standing-editor standing-name standing-choice-container standing-choice standing-note standing-set standing-remove warranty-editor warranty-name warranty-duration warranty-grant warranty-revoke), map { ("tab-$_", "page-$_") } qw(server account alliance chat asteroids intelligence)) {
    is($ids{$id}, 1, "$id is present once in the document");
}
ok(index($markup_file, 'id="chat-log"') < index($markup_file, 'id="chat-composer"'),
    'chat transcript precedes the composer');
like($markup_file, qr/id="chat-composer"[^>]*>\s*<input id="chat-text"[^>]*>\s*<button id="chat-send"/,
    'input and send button share the same composer');
done_testing;
