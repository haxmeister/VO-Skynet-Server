use v5.36;
use utf8;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Skynet::Desktop::View qw(replace_text replace_log);

# A recording element lets us test the exact calls without requiring a GUI.
{
    package Local::Element;

    # Create a small DOM recording fixture.
    sub new ($class, $tag = 'div') { bless { tag => $tag, children => [], attrs => {} }, $class }

    # Only empty markup may be passed to the parser.
    sub set_inner_rml ($self, $rml) {
        die "Untrusted markup reached the parser" if length $rml;
        $self->{children} = [];
    }

    # Record an appended element and return it.
    sub append_element ($self, $tag) {
        my $child = __PACKAGE__->new($tag);
        push @{ $self->{children} }, $child;
        return $child;
    }

    # Record the exact literal text sent to the DOM.
    sub append_text ($self, $text) {
        push @{ $self->{children} }, $text;
        return 1;
    }

    # Record an element attribute.
    sub set_attribute ($self, $name, $value) { $self->{attrs}{$name} = $value }
}

my $login = 'IN  {"action":"account.login_result","ok":1,"player":{"username":"haxmeister","id":1},"character":{"id":2,"name":"testpilot"}}';
my $special = 'IN  {"value":"{{binding}} <div> & café"}';
my $root = Local::Element->new;
replace_log($root, 'OUT {"action":"system.ping"}', $login, $special);
is(scalar @{ $root->{children} }, 3, 'one row per protocol message');
for my $row (@{ $root->{children} }) {
    is($row->{tag}, 'div', 'row element');
    is($row->{attrs}{class}, 'entry', 'existing scrolling and styling retained');
    is(scalar @{ $row->{children} }, 1, 'row contains one literal text node');
}
is($root->{children}[1]{children}[0], $login, 'nested login JSON retained exactly');
is($root->{children}[2]{children}[0], $special, 'binding braces, markup and Unicode stay literal');

replace_log($root, $special);
is(scalar @{ $root->{children} }, 1, 'replacing log removes old rows');
is($root->{children}[0]{children}[0], $special, 'replacement text retained');
replace_text($root, 'Pilot {{literal}} & <x>');
is_deeply($root->{children}, ['Pilot {{literal}} & <x>'], 'identity text cannot become markup');
replace_text($root, '');
is_deeply($root->{children}, [], 'empty text clears element');
done_testing;
