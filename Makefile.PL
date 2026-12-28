use v5.36;
use ExtUtils::MakeMaker;

WriteMakefile(
    NAME             => 'Skynet::Server',
    VERSION_FROM     => 'lib/Skynet/Server.pm',
    ABSTRACT         => 'Vendetta Online Skynet server',
    LICENSE          => 'mit',
    MIN_PERL_VERSION => '5.036000',
    PREREQ_PM        => {
        'Linux::Event' => '0.122',
        'JSON::PP'     => 0,
        'Digest::SHA'  => 0,
        'DBI'          => 0,
        'DBD::SQLite'  => '1.76',
        'Crypt::Argon2' => '0.010',
    },
    TEST_REQUIRES => {
        'Test::More' => 0,
    },
    EXE_FILES => ['bin/skynet-server', 'bin/skynet-db-worker'],
);
