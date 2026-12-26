use v5.36;
use Test::More;
use DBI;
use File::Temp qw(tempdir);
use FindBin qw($Bin);
use IPC::Open3;
use Symbol qw(gensym);

my $directory = tempdir(CLEANUP => 1);
my $script = "$Bin/../import-flyboy";
my @columns = qw(sector objectId Aquean Silicate Carbonic Ferric Ishik
    VanAzek Xithricite Lanthanic Denic Pyronic Apicene Pentric Heliocene Sammic);
my $header = "CREATE TABLE `roids` (\n"
    . join('', map { "  `$_` int(11) DEFAULT NULL,\n" } @columns[0 .. 1])
    . join('', map { "  `$_` float DEFAULT NULL,\n" } @columns[2 .. $#columns - 1])
    . "  `Sammic` varchar(10) DEFAULT NULL,\n"
    . "  PRIMARY KEY (`sector`,`objectId`)\n) ENGINE=InnoDB;\n";
my $footer = "-- Dump completed on 2021-01-01 00:00:00\n";
my $row1 = join(',', 5, 2, 55.3, ('NULL') x 12, "'0.5'");
my $row2 = join(',', 5, 3, ('NULL') x 14);
my $row3 = join(',', 6, 2, 'NULL', 17.1, ('NULL') x 12);
my $data = "INSERT INTO `roids` VALUES ($row1),($row2);\n"
    . "INSERT INTO `roids` VALUES ($row3);\n";

# Write a small synthetic dump with the same shape as the Flyboy backup.
sub write_dump ($name, $content) {
    my $path = "$directory/$name.sql";
    open my $fh, '>:raw', $path or die $!;
    print {$fh} $content;
    close $fh or die $!;
    return $path;
}

# Run the converter as a separate command and capture its exit status and output.
sub run_import ($source, $destination) {
    my $error = gensym;
    my $pid = open3(my $in, my $out, $error, $^X, $script, $source, $destination);
    close $in;
    my $stdout = do { local $/; <$out> } // '';
    my $stderr = do { local $/; <$error> } // '';
    waitpid($pid, 0);
    return ($? >> 8, $stdout, $stderr);
}

my $source = write_dump('valid', $header . $data . $footer);
my $dest = "$directory/staging.sqlite3";
my ($status, $stdout, $stderr) = run_import($source, $dest);
is($status, 0, 'converter succeeds');
is($stderr, '', 'no conversion errors');
like($stdout, qr/Asteroids: 3\nSectors: 2\nAsteroids without ore data: 1\n/, 'reports correct counts');
is((stat($dest))[2] & 0777, 0600, 'output file is private');
my $dbh = DBI->connect("dbi:SQLite:dbname=$dest", '', '', { RaiseError => 1 });
is_deeply($dbh->selectall_arrayref('SELECT * FROM roids ORDER BY sector, objectId'), [
    [5, 2, 55.3, (undef) x 12, '0.5'],
    [5, 3, (undef) x 14],
    [6, 2, undef, 17.1, (undef) x 12],
], 'rows, repeated object IDs in different sectors, missing percentages and Sammic survive');
is_deeply($dbh->selectall_arrayref('PRAGMA integrity_check'), [['ok']], 'SQLite is intact');
$dbh->disconnect;

($status, $stdout, $stderr) = run_import($source, $dest);
isnt($status, 0, 'refuses existing database');
like($stderr, qr/Cannot create new SQLite file/, 'reports refusal');
ok(-e $dest, 'existing database remains');
($status) = run_import($source, $source);
isnt($status, 0, 'refuses source as destination');
open my $original, '<:raw', $source or die $!;
is(do { local $/; <$original> }, $header . $data . $footer, 'original backup unchanged');
close $original;

my @cases = (
    ['duplicate', $header . $data . "INSERT INTO `roids` VALUES ($row1);\n" . $footer, qr/UNIQUE constraint/],
    ['truncated', $header . $data, qr/Incomplete or empty Flyboy dump/],
    ['empty', $header . $footer, qr/Incomplete or empty Flyboy dump/],
    ['malformed', $header . "INSERT INTO `roids` VALUES ($row1),bad;\n" . $footer, qr/Malformed asteroid data/],
    ['percentage', $header . "INSERT INTO `roids` VALUES (" . join(',', 1, 1, 101, ('NULL') x 13) . ");\n" . $footer, qr/Invalid Aquean percentage/],
    ['column_order', ($header =~ s/`Aquean`/`WrongOre`/r) . $data . $footer, qr/Unexpected Flyboy column order/],
    ['unexpected_table', $header . $data . "INSERT INTO `other` VALUES (1);\n" . $footer, qr/Unexpected table or insert/],
    ['extra_sql', $header . "INSERT INTO `roids` VALUES ($row1); DROP TABLE roids;\n" . $footer, qr/Unexpected text after asteroid data/],
);
for my $case (@cases) {
    my ($name, $content, $error) = @$case;
    my $path = write_dump($name, $content);
    my $output = "$directory/$name.sqlite3";
    my ($result, undef, $diagnostic) = run_import($path, $output);
    isnt($result, 0, "$name: rejected");
    like($diagnostic, $error, "$name: clear diagnostic");
    ok(!-e $output, "$name: no partial output database");
}

done_testing;
