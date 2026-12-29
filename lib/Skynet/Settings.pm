package Skynet::Settings;

use v5.36;
use JSON::PP ();

# These are display preferences, not alliance permissions or connection settings.
# Add new boolean settings here; missing rows use the declared default.
my %DEFAULTS = (
    account => {
        show_public_chat => 1,
        show_alliance_chat => 1,
    },
    character => {
        show_target_standing => 1,
    },
);

sub defaults ($scope) {
    return { %{ $DEFAULTS{$scope} } };
}

# Accept JSON booleans or 0/1 and return a plain integer.
# The allowlist prevents credentials, connection settings, and arbitrary keys
# from becoming remotely stored preferences.
sub normalize ($scope, $name, $value) {
    return (undef, 'Unknown setting for this scope')
        unless defined($name) && !ref($name) && exists $DEFAULTS{$scope}{$name};
    $value = $value ? 1 : 0 if JSON::PP::is_bool($value);
    return (undef, 'Setting value must be 0 or 1')
        unless defined($value) && !ref($value) && $value =~ /\A[01]\z/;
    return (0 + $value, undef);
}

1;
