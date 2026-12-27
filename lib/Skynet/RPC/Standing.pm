package Skynet::RPC::Standing;

use v5.36;
use parent 'Skynet::RPC::StandingHandler';

# Look up a target's standing.
sub rpc_get ($self, $client, $message) { $self->_perform($client, 'standing.get', $message) }

# List a page for a local client cache.
sub rpc_list ($self, $client, $message) { $self->_perform($client, 'standing.list', $message) }

# Assign or update a standing.
sub rpc_set ($self, $client, $message) { $self->_perform($client, 'standing.set', $message) }

# Remove a standing without canceling a warranty.
sub rpc_remove ($self, $client, $message) { $self->_perform($client, 'standing.remove', $message) }

1;
