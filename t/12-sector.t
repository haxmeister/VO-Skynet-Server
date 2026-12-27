use v5.36;
use Test::More;
use Skynet::Sector;

my @locations = (
    [1, 'Sol II A-1'],
    [16, 'Sol II P-1'],
    [17, 'Sol II A-2'],
    [256, 'Sol II P-16'],
    [257, 'Betheshee A-1'],
    [5597, 'Odia M-14'],
    [4777, 'Dau I-11'],
    [7680, 'Dantia P-16'],
    [8193, 'Unknown A-1'],
    [8232, 'Unknown H-3'],
    [8414, 'Unknown N-14'],
    [8448, 'Unknown P-16'],
);
for my $case (@locations) {
    my ($id, $name) = @$case;
    is(Skynet::Sector::name($id), $name, "$id maps to $name");
    is(Skynet::Sector::id($name), $id, "$name maps back to $id");
    is(Skynet::Sector::id(lc $name), $id, 'case-insensitive location');
}
is(Skynet::Sector::id('Odia-M14'), 5597, 'legacy spelling');
is(Skynet::Sector::id('Odia M14'), 5597, 'optional grid separator');
is(Skynet::Sector::id('  odia  m-14  '), 5597, 'surrounding whitespace');
is(Skynet::Sector::id('SolII-A1'), 1, 'legacy Sol II spelling');
is(Skynet::Sector::id('Geira  Rutilus A-1'), 513, 'multiword system name');
is(Skynet::Sector::id('5597'), 5597, 'numeric sector remains supported');
is(Skynet::Sector::id(9999), 9999, 'unmapped numeric sector remains searchable');
for my $invalid ('', 0, -1, 2147483648, 'Odia Q-1', 'Odia A-17', 'Odia A-0',
                 'Unknown System A-1', '1 OR 1=1', [], undef) {
    ok(!defined(Skynet::Sector::id($invalid)), 'invalid location rejected');
}
ok(!defined(Skynet::Sector::name(7681)), 'unmapped system 31 has no invented name');
ok(!defined(Skynet::Sector::name(7937)), 'unmapped system 32 has no invented name');
is(Skynet::Sector::label(9999), 'Sector 9999', 'numeric fallback for unmapped system');
is(Skynet::Sector::label(5597), 'Odia M-14', 'readable known sector label');
is(Skynet::Sector::system_id('Odia'), 22, 'system name resolves');
is(Skynet::Sector::system_id(' geira  rutilus '), 3, 'multiword system names and whitespace');
is(Skynet::Sector::system_id('solii'), 1, 'legacy system spelling');
is(Skynet::Sector::system_name(1), 'Sol II', 'canonical system name');
is_deeply(Skynet::Sector::system_range('Sol II'), [1, 256], 'first system range');
is_deeply(Skynet::Sector::system_range('Betheshee'), [257, 512], 'second system starts after first');
is_deeply(Skynet::Sector::system_range('odia'), [5377, 5632], 'Odia system range');
is_deeply(Skynet::Sector::system_range('Unknown'), [8193, 8448], 'Unknown system range');
ok(!defined(Skynet::Sector::system_id('5597')), 'numeric sector is not a system name');
ok(!defined(Skynet::Sector::system_id('Odia M-14')), 'exact location is not a whole system');
ok(!defined(Skynet::Sector::system_range('Atlantis')), 'unknown system rejected');
ok(!defined(Skynet::Sector::system_range([])), 'non-string system rejected');
is(Skynet::Sector::system_number(31), 31, 'explicit numeric system can be unmapped');
is_deeply(Skynet::Sector::system_range(31), [7681, 7936], 'numeric system range works for unknown names');
ok(!defined(Skynet::Sector::system_range(0)), 'invalid numeric system rejected');
ok(!defined(Skynet::Sector::system_range(8388609)), 'numeric system outside supported range rejected');
done_testing;
