use v5.36;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/lib";
use Skynet::TestWire qw(frame_message has_frame take_message);
use File::Temp qw(tempdir);
use IO::Socket::INET;
use IO::Select;
use Time::HiRes qw(clock_gettime CLOCK_MONOTONIC);
use DBI;
use Crypt::Argon2 qw(argon2id_pass);
use Skynet::Database::Worker;
use Skynet::Server;
use Skynet::Protocol;

my $dir = tempdir(CLEANUP => 1);
my $path = "$dir/test.sqlite3";
Skynet::Database::Worker->new($path)->close;
my $db = DBI->connect("dbi:SQLite:dbname=$path", '', '', { RaiseError => 1, PrintError => 0 });
$db->do('PRAGMA foreign_keys = ON');
my $hash = argon2id_pass('x', '0123456789abcdef', 2, '19M', 1, 32);
$db->do('INSERT INTO players (id, username, password_hash) VALUES (1, ?, ?), (2, ?, ?), (3, ?, ?)',
    undef, 'Founder', $hash, 'Member', $hash, 'Other', $hash);
$db->do(q{INSERT INTO characters (id, player_id, name) VALUES (1, 1, 'Founder'), (2, 2, 'Member'), (3, 3, 'Other'), (4, 2, 'Alt')});
$db->do(q{INSERT INTO alliances (id, name, admin_character_id) VALUES (1, 'One', 1), (2, 'Two', 3)});
$db->do('UPDATE characters SET alliance_id=1 WHERE id IN (1,2)');
$db->do('UPDATE characters SET alliance_id=2 WHERE id=3');
# Simulate an existing version 6 database so default permission migration is tested.
$db->do('DROP TABLE alliance_standings');
$db->do('ALTER TABLE alliances DROP COLUMN standing_revision');
$db->do('DROP TABLE player_web_email');
$db->do('DROP TABLE player_web_credentials');
$db->do('DROP TABLE player_settings');
$db->do('DROP TABLE character_settings');
$db->do('DROP INDEX characters_legacy_name');
$db->do('ALTER TABLE characters DROP COLUMN retired_at');
$db->do('DROP INDEX characters_vo_id');
$db->do('ALTER TABLE characters DROP COLUMN vo_character_id');
$db->do('DROP TABLE alliance_asteroid_offers');
$db->do('PRAGMA user_version = 6');

# Insert a known public or private record with its recorded percentages.
sub seed ($sector, $object, $alliance, %ores) {
    $db->do('INSERT INTO asteroids (sector,object_id,alliance_id) VALUES (?,?,?)', undef, $sector,$object,$alliance);
    my $id = $db->sqlite_last_insert_rowid;
    $db->do('INSERT INTO asteroid_ores VALUES (?,?,?)', undef,$id,$_,$ores{$_}) for keys %ores;
}
seed(5,1,undef,Ferric=>80,Aquean=>20);
seed(5,2,undef,Ferric=>20);
seed(5,3,undef);
seed(257,1,undef,Ferric=>100);
seed(5,1,1,Ferric=>100); # Old private copy of a now-public asteroid.
seed(5,4,1,Ferric=>90,Denic=>10);
seed(5,4,2,Ferric=>50,Sammic=>50);
$db->disconnect;

my $server = Skynet::Server->new(port=>0,database_path=>$path);
$server->start;

# Open a TCP peer with independent input buffering.
sub peer () {
    my $sock = IO::Socket::INET->new(PeerAddr=>'127.0.0.1',PeerPort=>$server->port,Proto=>'tcp',Timeout=>3)
        or BAIL_OUT("Connection failed: $!");
    return { socket=>$sock, select=>IO::Select->new($sock), input=>'' };
}

# Send a request over the actual protocol and wait for the matching response.
sub call ($peer,$action,%params) {
    my $bytes = frame_message({ action=>$action,%params });
    syswrite($peer->{socket},$bytes)==length($bytes) or die 'send failed';
    my $deadline = clock_gettime(CLOCK_MONOTONIC)+4;
    until (has_frame($peer->{input})) {
        BAIL_OUT("Timeout for $action") if clock_gettime(CLOCK_MONOTONIC)>=$deadline;
        $server->loop->run_once(20);
        if ($peer->{select}->can_read(0)) {
            my $n=sysread($peer->{socket},my $buf,65536);
            BAIL_OUT('peer closed') unless $n;
            $peer->{input}.=$buf;
        }
    }
    my $reply= take_message(\$peer->{input});
    is($reply->{action},$action.'_result',"$action result");
    return $reply;
}

# Log in as the selected game character.
sub login ($user,$char) {
    my $p=peer();
    ok(call($p,'account.login',username=>$user,password=>'x',character_name=>$char)->{ok},"$char logged in");
    return $p;
}

my $guest=peer();
my $public=call($guest,'asteroid.summary',sector=>5);
is_deeply($public->{location},{type=>'sector',sector=>5,name=>'Sol II E-1'},'location echoed for hover correlation');
is($public->{scope},'public','default public scope');
is($public->{asteroid_count},3,'three known public asteroids');
is($public->{asteroids_with_ore},2,'recorded ore count');
is($public->{asteroids_without_ore},1,'unknown composition retained');
is_deeply($public->{ores},{
    Ferric=>{count=>2,min_percentage=>20,max_percentage=>80,average_percentage=>50},
    Aquean=>{count=>1,min_percentage=>20,max_percentage=>20,average_percentage=>20}
},'statistics use recorded percentages only');
my $system=call($guest,'asteroid.summary',system=>'Sol II');
is($system->{location}{system_id},1,'system resolves');
is($system->{asteroid_count},3,'system includes correct sectors only');
my $universe=call($guest,'asteroid.summary');
is($universe->{location}{type},'universe','no location requests universe');
is_deeply([@$universe{qw(asteroid_count sector_count system_count asteroids_with_ore asteroids_without_ore)}],
    [4,2,2,3,1],'whole-universe totals');
is($universe->{ores}{Ferric}{average_percentage},66.67,'average rounded to two decimals');
my $empty=call($guest,'asteroid.summary',sector=>99);
is_deeply($empty->{ores},{},'empty sector has no fabricated ore statistics');
is($empty->{asteroid_count},0,'no records means zero known asteroids');
my $spoof=call($guest,'asteroid.summary',sector=>5,scope=>'visible',player_id=>1,character_id=>1,alliance_id=>1);
is_deeply($spoof,$public,'anonymous cannot claim private identity');
ok(!call($guest,'asteroid.summary',sector=>5,system=>'Sol II')->{ok},'conflicting filters rejected');
ok(!call($guest,'asteroid.summary',scope=>'alliance')->{ok},'unknown scope rejected');
ok(!call($guest,'asteroid.summary',system=>'invalid')->{ok},'invalid system rejected');

my $founder=login('Founder','Founder');
my $member=login('Member','Member');
my $other=login('Other','Other');
my $alt=login('Member','Alt');
my $own=call($member,'asteroid.summary',sector=>5,scope=>'visible',alliance_id=>2);
is($own->{alliance_id},1,'server derives actual alliance, ignores supplied ID');
is($own->{scope},'visible','default member read permission allows private data');
is($own->{asteroid_count},4,'public plus unique own records, no duplicate private copy');
is_deeply($own->{ores}{Ferric},{count=>3,min_percentage=>20,max_percentage=>90,average_percentage=>63.33},
    'private ore stats merged with public data');
ok(exists($own->{ores}{Denic}) && !exists($own->{ores}{Sammic}),'other alliance ore excluded');
my $own_system=call($member,'asteroid.summary',system=>'Sol II',scope=>'visible');
is($own_system->{asteroid_count},4,'system totals include only permitted records');
is_deeply($own_system->{ores},$own->{ores},'system ore totals honor visibility');
my $own_universe=call($member,'asteroid.summary',scope=>'visible');
is($own_universe->{asteroid_count},5,'universe totals include permitted records across systems');
ok(exists($own_universe->{ores}{Denic}) && !exists($own_universe->{ores}{Sammic}),'universe does not leak other alliances');
my $foreign=call($other,'asteroid.summary',sector=>5,scope=>'visible');
ok(exists($foreign->{ores}{Sammic}) && !exists($foreign->{ores}{Denic}),'other alliance sees only its own plus public');
is_deeply(call($alt,'asteroid.summary',sector=>5,scope=>'visible'),$public,'alternate character cannot borrow membership');
is_deeply(call($member,'asteroid.summary',sector=>5),$public,'member can explicitly view public data only');
my $rows=call($member,'asteroid.search',sector=>5,scope=>'visible');
is(scalar @{$rows->{asteroids}},4,'individual search uses same visible records');
is_deeply(call($member,'asteroid.search',sector=>5,scope=>'visible',ore=>'Ferric',group_by=>'sector')->{groups},
    [{sector=>5,name=>'Sol II E-1',count=>3,best_percentage=>90}],'group summary honors same permission and public precedence');
ok(call($founder,'alliance.permission_revoke',target_character_id=>2,permission=>'asteroid_read')->{ok},'admin revokes asteroid read');
is_deeply(call($member,'asteroid.summary',sector=>5,scope=>'visible'),$public,'revoked member gets public summary immediately');
is(scalar @{call($member,'asteroid.search',sector=>5,scope=>'visible')->{asteroids}},3,'revoked member gets only public search');
ok(call($founder,'alliance.permission_grant',target_character_id=>2,permission=>'asteroid_read')->{ok},'admin restores read');
is(call($member,'asteroid.summary',sector=>5,scope=>'visible')->{asteroid_count},4,'grant restores own alliance data');
ok(call($founder,'alliance.remove',target_character_id=>2)->{ok},'member removed');
is_deeply(call($member,'asteroid.summary',sector=>5,scope=>'visible'),$public,'removed member sees public only');
$server->stop;
done_testing;
