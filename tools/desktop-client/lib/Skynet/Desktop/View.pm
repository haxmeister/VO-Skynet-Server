package Skynet::Desktop::View;

use v5.36;
use Exporter qw(import);

our @EXPORT_OK = qw(replace_text replace_log replace_choices set_visible show_page visible_controls character_rows member_rows has_permission bind_chat_send);

# Set an element's text without passing user or protocol data to the RML parser.
sub replace_text ($element, $text) {
    $element->set_inner_rml('');
    $element->append_text($text) if length($text);
}

# Render each protocol message as its own literal text row.
sub replace_log ($element, @messages) {
    $element->set_inner_rml('');
    for my $message (@messages) {
        my $row = $element->append_element('div') or die "Could not create protocol row\n";
        $row->set_attribute('class', 'entry');
        $row->append_text($message);
    }
}

# Escape option text and values, including RmlUi's data-binding delimiters.
sub _escape_rml ($text) {
    $text =~ s/&/&amp;/g;
    $text =~ s/</&lt;/g;
    $text =~ s/>/&gt;/g;
    $text =~ s/"/&quot;/g;
    $text =~ s/\{/&#123;/g;
    $text =~ s/\}/&#125;/g;
    return $text;
}

# Rebuild the select widget; RmlUi moves its options into its internal list.
sub replace_choices ($doc, $id, $placeholder, $choices, $selected = '') {
    my $option = sub ($value, $label) {
        # The dropdown copies its selected label through the RML parser again.
        # A zero-width word joiner keeps literal double braces from becoming
        # binding delimiters on that second pass. The option ID is unchanged.
        $label =~ s/(?<=\{)\{/\x{2060}{/g;
        $label =~ s/(?<=\})\}/\x{2060}}/g;
        my $active = $value eq $selected ? ' selected="selected"' : '';
        return '<option value="' . _escape_rml($value) . '"' . $active . '>'
            . _escape_rml($label) . '</option>';
    };
    my $options = $option->('', $placeholder);
    for my $choice (@$choices) {
        $options .= $option->($choice->{id}, $choice->{name});
    }
    $doc->get_element_by_id("$id-container")->set_inner_rml(
        '<select id="' . $id . '">' . $options . '</select>');
}

# Display or hide a section without destroying its form or event listeners.
sub set_visible ($doc, $id, $visible, $display = 'block') {
    $doc->get_element_by_id($id)->set_property('display', $visible ? $display : 'none');
}

# Show one page at a time and highlight its tab.
sub show_page ($doc, $page) {
    for my $name (qw(server account alliance chat asteroids intelligence)) {
        my $active = $name eq $page;
        set_visible($doc, "page-$name", $active);
        $doc->get_element_by_id("tab-$name")->set_attribute('class', $active ? 'tab active' : 'tab');
    }
}

# Queue one shared send action for the button or Enter in the chat input.
sub bind_chat_send ($doc, $queue) {
    $doc->get_element_by_id('chat-send')->add_event_listener(click => sub { $queue->() });
    $doc->get_element_by_id('chat-text')->add_event_listener(change => sub ($event) {
        # RmlUi marks single-line Enter (including keypad Enter) as a linebreak.
        $queue->() if $event->{parameters}{linebreak};
    });
}

# Display all linked characters and mark only the one active on this connection.
sub character_rows ($characters, $active = undef) {
    return map {
        $_->{name} . (defined($active) && $_->{id} == $active ? ' (active)' : '')
    } @$characters;
}

# Check the effective permission list reported by the server.
sub has_permission ($member, $permission) {
    return 0 unless $member;
    return 1 if $member->{role} eq 'administrator';
    return scalar grep { $_ eq $permission } @{ $member->{permissions} // [] };
}

# Display the member's role and effective permissions.
sub member_rows ($members) {
    return map {
        $_->{name} . ($_->{role} eq 'administrator' ? ' - Administrator'
            : ' - Member' . (has_permission($_, 'invite') ? ' (can invite)' : '')
                . (has_permission($_, 'asteroid_read') ? ' (read asteroids)' : '')
                . (has_permission($_, 'asteroid_write') ? ' (submit scans)' : '')
                . (has_permission($_, 'presence_read') ? ' (presence)' : '')
                . (has_permission($_, 'sighting_report') ? ' (report sightings)' : '')
                . (has_permission($_, 'sighting_receive') ? ' (receive sightings)' : '')
                . (has_permission($_, 'standing_read') ? ' (read standings)' : '')
                . (has_permission($_, 'standing_write') ? ' (edit standings)' : '')
                . (has_permission($_, 'warranty_write') ? ' (edit warranties)' : ''))
    } @$members;
}

# Decide which controls make sense for the current session and membership.
# A known empty membership differs from one that has not been fetched yet.
sub visible_controls (%state) {
    my $connected = $state{status} eq 'Connected';
    my $closed = $state{status} eq 'Disconnected';
    my $player = $connected && $state{player};
    my $character = $player && $state{character};
    my $locked = $character && $state{game_session};
    my $known = $character && $state{membership_known};
    my $alliance = $known && $state{alliance};
    my $admin = $alliance && $alliance->{role} eq 'administrator';
    my $can_invite = $alliance && has_permission($alliance, 'invite');
    return {
        connect => $closed,
        disconnect => !$closed,
        'account-offline' => !$connected,
        'account-login-panel' => $connected && !$player,
        'game-test-controls' => $connected && !$player && $state{simulate},
        'account-session' => $player,
        'character-panel' => $player,
        'character-roster' => $player && $state{character_count},
        'character-switch-controls' => $player && !$locked && $state{character_count},
        'character-empty' => $player && $state{characters_known} && !$state{character_count},
        'character-locked' => $locked,
        'asteroid-offline' => !$connected,
        'asteroid-panel' => $connected,
        'intel-unavailable' => !$character,
        'intel-panel' => $character,
        'intel-simulator' => $locked && $state{simulate},
        'chat-unavailable' => !$character,
        'chat-panel' => $character,
        'chat-alliance' => $alliance,
        'alliance-unavailable' => !$character,
        'alliance-panel' => $character,
        'alliance-join-panel' => $known && !$alliance,
        'alliance-member-panel' => $alliance,
        'alliance-invite-panel' => $can_invite,
        'alliance-leave' => $alliance && !$admin,
        'member-management' => $admin && $state{removable_count},
        'invitation-actions' => $known && !$alliance && $state{invitation_count},
        'invite-actions' => $can_invite && $state{target_count},
    };
}

1;
