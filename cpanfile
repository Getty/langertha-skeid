requires 'Digest::SHA';
requires 'File::ShareDir', '1.118';
requires 'HTTP::Tiny', '0.080';
requires 'JSON::MaybeXS', '1.004004';
requires 'Langertha', '0.506';
requires 'Module::Runtime';
requires 'Mojolicious', '9.0';
requires 'Moo', '2.005005';
requires 'namespace::clean', '0.27';
requires 'YAML::PP', '0.038';
recommends 'Cpanel::JSON::XS', '4.20';

# DBD::Pg also serves customer_source (ADR 0026), loaded only when the config has the section.
recommends 'DBD::Pg';
recommends 'DBD::SQLite', '1.66';
recommends 'DBI', '1.643';

# Only `skeid pack` needs it (ADR 0030). Not a recommendation: the image installs those, and a
# packer has no place in it.
suggests 'PAR::Packer';

on test => sub {
  requires 'Path::Tiny';
  requires 'Test2::Suite';
  requires 'Test::File::ShareDir';
};
