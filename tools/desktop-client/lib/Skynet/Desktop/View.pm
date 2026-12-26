package Skynet::Desktop::View;

use v5.36;
use Exporter qw(import);

our @EXPORT_OK = qw(replace_text replace_log);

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

1;
