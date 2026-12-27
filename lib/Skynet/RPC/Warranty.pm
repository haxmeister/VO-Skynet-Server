package Skynet::RPC::Warranty;

use v5.36;
use parent 'Skynet::RPC::StandingHandler';

# Start a new warranty or extend unexpired protection.
sub rpc_grant ($self, $client, $message) { $self->_perform($client, 'warranty.grant', $message) }

# Cancel protection without affecting the underlying standing.
sub rpc_revoke ($self, $client, $message) { $self->_perform($client, 'warranty.revoke', $message) }

1;
