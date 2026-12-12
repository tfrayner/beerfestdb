#
# This file is part of BeerFestDB, a beer festival product management
# system.
# 
# Copyright (C) 2010-2026 Tim F. Rayner
#
# This program is free software: you can redistribute it and/or modify
# it under the terms of the GNU General Public License as published by
# the Free Software Foundation, either version 3 of the License, or
# (at your option) any later version.
#
# This program is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
# GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License
# along with this program.  If not, see <http://www.gnu.org/licenses/>.
#
# $Id$

package BeerFestDB::Web::Controller;
use Moose;
use namespace::autoclean;

use List::Util qw(first);
use Carp;
use utf8;
use Encode;
use JSON::MaybeXS qw(JSON is_bool);
use Data::Dumper;

BEGIN {extends 'Catalyst::Controller'; }

with 'BeerFestDB::Role::DBHashRefValidator';

has 'model_view_map' => ( is  => 'rw',
                          isa => 'HashRef' );

=head1 NAME

BeerFestDB::Web::Controller - Base class for BeerFestDB Controllers

=head1 DESCRIPTION

Catalyst Controller base class.

=head1 METHODS

=head2 generate_json_and_detach

Passed a resultset object, maps it onto the view JSON objects and detaches.

=cut

sub raise_exception : Private {

    my ( $self, $c, $message ) = @_;

    $c->error($message);

    die($message);
}

sub generate_json_and_detach : Private {

    my ( $self, $c, $rs ) = @_;

    my @objects;
    while ( my $obj = $rs->next ) {
        push @objects, $self->generate_object_viewhash($obj, $c);
    }

    $c->stash->{ 'success' } = JSON()->true();
    $c->stash->{ 'objects' } = \@objects;
    $c->forward( 'View::JSON' );
}

sub generate_object_viewhash : Private {

    # Context is included here solely as a way to retrieve configured
    # default objects (e.g. currency) in subclasses.
    my ( $self, $obj, $c ) = @_;

    # Maps View onto Model columns.
    my %mv_map = %{ $self->model_view_map() };

    my %obj_info;
    foreach my $key ( keys %mv_map ) {
        my $value = $self->viewhash_from_model($key, $obj);

        # We used to constrain this to just output defined values, but
        # that led to failures in the R package when querying
        # e.g. lists of Casks, none of whom have a defined comment. So
        # bear in mind that some of the following will be undef.
        $obj_info{ $key } = $value;
    }

    return \%obj_info;
}

=head2 form_json_and_detach

=cut

sub form_json_and_detach : Private {

    my ( $self, $c, $rs, $pk ) = @_;

    my $id = $c->request->param( $pk );

    if ( defined $id ) {
        my $obj = $rs->find({ $pk => $id });

        if ( $obj ) {
            $c->stash->{ 'data' } = $self->generate_object_viewhash( $obj, $c );
            $c->stash->{ 'success' } = JSON()->true();
        }
        else {
            $c->stash->{ 'success' } = JSON()->false();
            $c->stash->{ 'error' } = qq{Error: Unable to find $pk "$id".};
        }
    }
    else {
        $c->stash->{ 'success' } = JSON()->false();
        $c->stash->{ 'error' } = "Error: $pk is not defined.";
    }

    $c->forward( 'View::JSON' );

    return;
}

sub viewhash_from_model : Private {

    # Method using a JSON view object attribute name (from
    # model_view_map), to retrieve the appropriate model attribute
    # from a DBIx::Class::Row object.
    my ( $self, $view_key, $dbrow, $lookup ) = @_;

    unless ( defined $dbrow ) {
        return;
    }

    $lookup ||= $self->model_view_map()->{ $view_key } || $view_key;

    if ( ref $lookup eq 'HASH' ) {

        # Hashrefs should contain relationship => column style
        # structures (this is recursive).
        my @children;
        foreach my $relation ( keys %$lookup ) {
            push @children,
                $self->viewhash_from_model( $lookup->{$relation},
                                            $dbrow->$relation,
                                            $lookup->{$relation} );
        }

        if ( scalar @children > 1 ) {
            confess("Error: Multiple keys in model_view_map"
                        . " relationships are not supported.");
        }
        elsif ( scalar @children < 1 ) {
            return;
        }
        return $children[0];
    }
    else {
        return $dbrow->get_column( $lookup );
    }
}

sub _get_product_category : Private {

    my ( $self, $c, $dbobj, $null_okay ) = @_;

    # Sometimes we will be passed a null object during subsequent
    # recursion; e.g. into orphaned CaskManagement objects.
    if ( ! $dbobj ) {
        return if $null_okay; # Only CaskManagement for the moment.
        $self->raise_exception($c, "Unable to track object back to product_category.\n");
    }

    my $result_source = $dbobj->result_source();
    my $rs            = $result_source->resultset();
    my $classname     = $result_source->source_name();

    $c->log->debug("Tracking product_category for $classname object...");

    my %catmap = (
        'Product'               => sub { $_[0]->product_category_id() },
        'ProductCharacteristic' => sub { $self->_get_product_category( $c, $_[0]->product_id ) },
        'FestivalProduct'       => sub { $self->_get_product_category( $c, $_[0]->product_id ) },
        'Gyle'                  => sub { $self->_get_product_category( $c, $_[0]->festival_product_id->product_id ) },
        'Cask'                  => sub { $self->_get_product_category( $c, $_[0]->gyle_id->festival_product_id->product_id ) },
        'CaskMeasurement'       => sub { $self->_get_product_category( $c, $_[0]->cask_id->gyle_id->festival_product_id->product_id ) },
        'ProductOrder'          => sub { $self->_get_product_category( $c, $_[0]->product_id ) },
        'CaskManagement'        => sub { $self->_get_product_category( $c, $_[0]->casks->first() ||
                                                                           $_[0]->product_order_id, 1 ) },
    );

    if ( my $fun = $catmap{ $classname } ) {
        return $fun->($dbobj);
    }
    else {
        $self->raise_exception($c, qq{Product category retrieval mapping not implemented for "$classname" objects.\n});
    }
}

sub _check_category_membership : Private {

    my ($self, $c, $pcat) = @_;
    
    # Admin users get all the privs.
    return 1 if $c->check_any_user_role('admin');

    my $pcat_id = $pcat->get_column('product_category_id');

    # Test that pcat is in $c->user's roles->categories.
    my $found = $c->user->search_related('user_roles')
                        ->search_related('role_id')
                        ->search_related('category_auths',
                                         { product_category_id => $pcat_id })
                        ->count();

    if ( ! $found ) {
        $c->log->error(sprintf(
            qq{User %s lacks authorisation for product_category %s (ID %d)},
            $c->user->get_column('username'),
            $pcat->description(),
            $pcat_id
        ));
        return 0;
    }

    return 1;
}

=head2 _valid_oidc_access_token

Check that the access token provided by an OIDC client (e.g., the dashboard) is valid.

=cut

sub _valid_oidc_access_token {
    my ( $self, $c, $token ) = @_;

    return 0 unless $c->can('openidconnect') && $c->can('_oidc_jwt')
        && $c->_oidc_jwt();

    my @expected_audiences = keys %{ $c->config->{'Plugin::OpenIDConnect'}->{'clients'} // {} };
    return 0 unless scalar @expected_audiences;

    my $claims;
    my $verified = 0;

    # Beware that this allows any of the configured OIDC clients to be used
    # to access the associated endpoints. We may wish to restrict this to
    # the dashboard client alone in future.
    for my $aud (@expected_audiences) {
        eval {
            $claims = $c->openidconnect->jwt->verify_token(
                $token,
                expected_audience => $aud,
            );
            $verified = 1;
            last;
        };
    }

    return 0 unless $verified && ref $claims eq 'HASH';
    return 0 unless ($claims->{typ} // q{}) eq 'at+JWT';
    return 0 unless defined $claims->{sub} && length $claims->{sub};

    return 1;
}

sub _confirm_category_authorisation : Private {

    my ($self, $c, $dbobj) = @_;

    my $classname = $dbobj->result_source()->source_name();

    $c->log->debug(qq{"Confirming category authorisation for $classname object..."});

    if ( ! $c->user ) {
        $self->raise_exception($c, "Error: user not logged in. How could this happen?!\n");
    }

    # Admin users get all the privs.
    return if $c->check_any_user_role('admin');

    # Make sure this list matches the keys of %catmap, above.
    if ( first { $_ eq $classname } qw( Product ProductCharacteristic FestivalProduct Gyle
                                        Cask ProductOrder CaskManagement
                                        CaskMeasurement  ) ) {

        my $pcat    = $self->_get_product_category($c, $dbobj);

        # Creation of new CaskManagements has to occur in the absence
        # of any link to product_category.
        return if ( ! defined $pcat && $classname eq 'CaskManagement' );

        $c->log->debug("Located product_category " . $pcat->description());

        $self->_check_category_membership($c, $pcat) or
            $self->raise_exception(
                $c,
                sprintf(qq{Error: You do not have authorisation to make changes to the "%s" category.\n}, $pcat->description())
            );
    }
    else {

        # If it's anything else, the user needs to be an admin.
        if ( ! $c->check_any_user_role('manager') ) {
            $c->log->error(sprintf(qq{User %s lacks manager/admin privileges to edit %s objects.}),
                            $c->user->get_column('username'),
                            $classname);
            $self->raise_exception($c,
                                   "Attempting to edit an object which requires"
                                   . " manager or admin privileges\n");
        }
    }
}

sub _get_festival : Private {

    my ( $self, $c, $dbobj, $null_okay ) = @_;

    # Sometimes we will be passed a null object during subsequent recursion; e.g. into orphaned
    # CaskManagement objects that are fine to edit and/or delete in subsequent operations.
    if ( ! $dbobj ) {
        return if $null_okay; # Only CaskManagement for the moment.
        $self->raise_exception($c, "Unable to track object back to festival.\n");
    }

    my $result_source = $dbobj->result_source();
    my $rs            = $result_source->resultset();
    my $classname     = $result_source->source_name();

    my %catmap = (
        'Festival'              => sub { $_[0]->name() },
        'FestivalOpening'       => sub { $self->_get_festival( $c, $_[0]->festival_id ) },
        'FestivalEntry'         => sub { $self->_get_festival( $c, $_[0]->festival_opening_id->festival_id ) },
        'FestivalProduct'       => sub { $self->_get_festival( $c, $_[0]->festival_id ) },
        'MeasurementBatch'      => sub { $self->_get_festival( $c, $_[0]->festival_id ) },
        'Bar'                   => sub { $self->_get_festival( $c, $_[0]->festival_id ) },
        'StillageLocation'      => sub { $self->_get_festival( $c, $_[0]->festival_id ) },
        'OrderBatch'            => sub { $self->_get_festival( $c, $_[0]->festival_id ) },
        'ProductOrder'          => sub { $self->_get_festival( $c, $_[0]->order_batch_id->festival_id ) },
        'Gyle'                  => sub { $self->_get_festival( $c, $_[0]->festival_product_id->festival_id ) },
        'Cask'                  => sub { $self->_get_festival( $c, $_[0]->gyle_id->festival_product_id->festival_id ) },
        'CaskMeasurement'       => sub { $self->_get_festival( $c, $_[0]->cask_id->gyle_id->festival_product_id->festival_id ) },
        'CaskManagement'        => sub { $self->_get_festival( $c, $_[0]->casks->first() ||  # Use the cask or PO recursion
                                                                   $_[0]->product_order_id, 1 ) },
    );

    if ( my $fun = $catmap{ $classname } ) {
        return $fun->($dbobj);
    }
    else {
        return;
    }
}

sub _belongs_to_current_festival : Private {

    my ( $self, $c, $dbobj ) = @_;

    my $festival = $self->_get_festival($c, $dbobj);

    if ( defined $festival ) {
        my $defaults = $c->model('DB::SystemDefaults')->find(1);
        if ( $defaults && $defaults->festival() ) {
            return $festival eq $defaults->festival()->get_column('name');
        } else {
            return $festival eq $c->config->{'current_festival'};  # Fallback to config file if no defaults found.
        }
    }
    else {
        return 1;  # If it doesn't belong to a festival, it's fair game.
    }
}

sub _add_object_column_attributes : Private {

    my ( $self, $dbobj, $rec, $primary_cols, $mv_map ) = @_;

    my @hashrefs;
    
    VIEW_KEY:
    foreach my $view_key (keys %$rec) {

        # Skip primary columns; we've already dealt with them.
        next VIEW_KEY if ( first { $view_key eq $_ } @$primary_cols );

        # There's a strong risk of key collision from an upper
        # recursion into this one here; to fix this, we have to manage
        # the $mv_map hashref as part of that recursion.
        my $lookup ||= $mv_map->{ $view_key } || $view_key;
        
        if ( ref $lookup eq 'HASH' ) {
            push @hashrefs, $view_key;
        }
        else {
            my $dbval = $rec->{ $view_key };

            # For some reason these don't want to autoconvert, so we
            # do this manually.
            if ( is_bool($dbval) ) {
                $dbval = $dbval ? 1 : 0;
            }

            # Don't try and save empty strings as integers - strict
	        # MySQL mode complains.
	        my $dt = $dbobj->result_source()
		                   ->column_info( $lookup )
                           ->{data_type};
	        if ( defined $dbval && $dbval eq q{} ) {
                if ( $dt eq 'tinyint' ) {
                    $dbval = 0;
                }
                elsif ( $dt eq 'integer' || $dt eq 'decimal' ) {  # int so we can delete cask.stillage_bay
                    $dbval = undef;
                }
            }
            
            $dbobj->set_column( $lookup, $dbval );
        }
    }

    return \@hashrefs;
}

sub _add_object_relationships : Private {

    my ( $self, $c, $rs, $dbobj, $rec, $hashrefs, $mv_map ) = @_;

    $c->log->debug(sprintf(qq{Processing relationships for %s object...},
                            $dbobj->result_source()->source_name()));

    $c->log->debug("Adding hashrefs: " . Dumper $hashrefs);

    foreach my $view_key (@$hashrefs) {

        my $lookup ||= $mv_map->{ $view_key } || $view_key;
        $c->log->debug(sprintf(qq{Processing relationship for view_key %s with lookup %s},
                                $view_key, Dumper $lookup));
        
        my @children = keys %$lookup;

        if ( scalar @children > 1 ) {
            confess("Error: Multiple keys in model_view_map"
                        . " relationships are not supported.");
        }
        elsif ( scalar @children < 1 ) {
            confess("Error: model_view_map contains empty hashrefs.");
        }

        my $rel = $children[0];

        my $next_attr = $lookup->{ $rel };
        my $next_rs   = $rs->result_source()->related_source( $rel )->resultset();
        my $next_rec  = {};
        my $next_map  = {};
        my $next_id   = $dbobj->get_column($rel);

        # We have to use the related primary key to safely retrieve
        # the object.
        $c->log->debug("Processing relationship $rel with ID $next_id");
        if ( defined $next_id ) {
            $next_rec->{ $rel } = $next_id;
        }

        # This part is needed to distinguish what to do for more
        # deeply-nested mv_maps. In such cases only the related
        # primary id ($next_id) is used to retrieve the object; to
        # edit the bridging object it must be linked to a view_key via
        # an indeterminate number of hashrefs.
        if ( ref $next_attr eq 'HASH' ) {
            $next_map = $next_attr;
        }
        else {
            $next_rec->{ $next_attr } = $rec->{ $view_key };
        }
        
        # Database updates are not done below here, for the sake of
        # interface consistency. (FIXME we're currently reviewing
        # this, hence 0 on next line; it may be that we need recursive
        # updates for e.g. cask->cask_management and the interface is
        # better controlled by using read-only fields).
        my $value = $self->build_database_object( $next_rec, $c, $next_rs, $next_map, 0 );
        my @pks = $next_rs->result_source()->primary_columns();
        if ( scalar @pks != 1 ) {
            confess("Error: Unable to update relationship with table not having only one primary column.");
        }
        my $pk = $pks[0];
        $c->log->debug("Setting relationship $rel to " . $value->$pk );
        $dbobj->set_column( $rel, $value->$pk );
    }

    return;
}

sub build_database_object : Private {

    my ( $self, $rec, $c, $rs, $mv_map, $no_update ) = @_;

    foreach my $key ( keys %$rec ) {
        delete $rec->{$key}
            unless $self->value_is_acceptable( $rec->{$key} );
    }

    # Passed a JSON record nested hashref, Catalyst context and the
    # appropriate DBIC::ResultSet object, create database objects
    # recursively (depth first).
    $mv_map ||= $self->model_view_map();

    # Firstly, find or create our top-level object. Don't insert a new
    # object yet, since it won't have all the requisite information.
    my %dbobj_info;
    my @primary_cols = $rs->result_source()->primary_columns();
    foreach my $pk ( @primary_cols ) {
        my $value = $rec->{ $pk };
        if ( defined $value ) {
            $dbobj_info{ $pk } = $value;
        }
    }
    $c->log->debug("Querying data: " . Dumper \%dbobj_info);
    my $dbobj = $rs->find_or_new( \%dbobj_info );
    $c->log->debug(sprintf(qq{Found object: %s with ID %s},
                            $dbobj->result_source()->source_name() // 'unknown',
                            $dbobj->id // 'null'));

    # Secondly, deal with simple table-based attributes.
    my $hashrefs = $self->_add_object_column_attributes($dbobj, $rec, \@primary_cols, $mv_map);

    # Thirdly, we handle the relationships.
    $self->_add_object_relationships($c, $rs, $dbobj, $rec, $hashrefs, $mv_map);

    # Note that this will raise an exception to derail the enclosing
    # transaction if the user is not authorised to make changes.
    if ( $dbobj->is_changed() ) {
        $self->_confirm_category_authorisation($c, $dbobj);
        $self->_belongs_to_current_festival($c, $dbobj) or
            $self->raise_exception(
                $c,
                "Attempting to edit an object which does not belong to the current festival.\n"
            );
    }

    unless ( $no_update ) {
        $c->log->debug(sprintf(qq{Saving %s object with ID %s...},
                                $dbobj->result_source()->source_name() // 'unknown',
                                $dbobj->id // 'null'));
        eval {
            $dbobj->update_or_insert();
        };
        if ($@) {

	    my @missing = $self->resultset_missing_requirements( $rec, $rs );
        $c->log->debug("Missing required fields: " . join(", ", @missing) );

	    my $message;
	    if ( scalar @missing ) {
	        my @bad = map { s/_id\z//xms; s/_+/ /g; $_ } @missing;
	        $message = sprintf("Unable to save %s object (missing values for ",
				   $rs->result_source->source_name())
		  . join(", ", @bad) . ").";
	    }
	    else {
    		my $valstr = join(', ', map { $_ . ' => ' . $rec->{$_} } keys %$rec);
	    	$message = sprintf("Unable to save %s object with values: %s",
		                       $rs->result_source->source_name(), $valstr);
	    }
         
  	    # Called within a transaction, we die hard.
        $c->log->error("%s: %s", $message, $@);    
	    $self->raise_exception( $c, $message . "\n" );
        }
    }

    return( $dbobj );
}

sub value_is_acceptable : Private {  # Required by DBHashRefValidator

    my ( $self, $value ) = @_;

    return 1;  # Undef values must be allowed if we want to break relationships.
}

=head2 decode_json_changes

Extract the JSON data from the request and decode it into a Perl data structure. This is
overridden in some controllers to perform additional parsing of the data; e.g. to parse
price fields.

=cut

sub decode_json_changes : Private {

    my ( $self, $c ) = @_;
 
    my $j = JSON::MaybeXS->new(utf8 => 1);
    my $data;
    eval { $data = $j->decode( encode('UTF-8', $c->request->param( 'changes' ) ) ) };
    if ($@) {
        $c->error("Unable to parse submitted JSON upload: $@");
        $self->detach_with_txn_failure( $c );
    }

    return $data;
}

=head2 write_to_resultset

Passed a resultset and a context object, map the changes in the
context back to the database column names, and attempt to write it to
the database.

=cut

sub write_to_resultset : Private {

    my ( $self, $c, $rs ) = @_;

    my $data = $self->decode_json_changes( $c );

    my @ids;

    # Wrap everything in a transaction - all should pass, or none.
    eval {
        $rs->result_source()->schema()->txn_do(
            sub {
                foreach my $rec ( @{ $data } ) {
                    my $dbobj = $self->build_database_object( $rec, $c, $rs );
                    push @ids, $dbobj->id;
                }
            }
        );
    };
    if ( $@ or scalar @{ $c->error } ) {
        if ( ! scalar @{ $c->error } ) {

            # Generate a log error if nothing is to be displayed in the web interface.
            $c->log->error( $@ );
        }
        $self->detach_with_txn_failure( $c );
    };

    $c->stash->{ 'ids' } = \@ids;
    $c->stash->{ 'success' } = JSON()->true();
    $c->forward( 'View::JSON' );

    return;
}

=head2 delete_from_resultset

Passed a resultset and a context object, delete the appropriate
objects from the database.

=cut

sub delete_database_object : Private {

    my ( $self, $c, $rec ) = @_;

    # Note that this will raise an exception to derail the enclosing
    # transaction if the user is not authorised to make changes.
    $self->_confirm_category_authorisation($c, $rec);
    $self->_belongs_to_current_festival($c, $rec) or
        $self->raise_exception(
            $c,
            "Attempting to delete an object which does not belong to the current festival.\n"
        );

    eval {
        $rec->delete();
    };
    if ($@) {
        my $id    = join(",", $rec->id);
        my $class = $rec->result_source->source_name();
        $self->raise_exception($c, sprintf("Unable to delete %s object with ID=%s\n",
                                           $class, $id));
    }
}

sub delete_from_resultset : Private {

    my ( $self, $c, $rs ) = @_;

    my $data = $self->decode_json_changes( $c );

    eval {
        $rs->result_source()->schema()->txn_do(
            sub {
                foreach my $id ( @{ $data } ) {
                    my $rec = $rs->find($id);
                    $self->delete_database_object( $c, $rec ) if $rec;
                }
            }
        );
    };
    if ( $@ or scalar @{ $c->error } ) {
        if ( ! scalar @{ $c->error } ) {

            # Generate a log error if nothing is to be displayed in the web interface.
            $c->log->error( $@ );
        }
        $self->detach_with_txn_failure( $c );
    };

    $c->stash->{ 'success' } = JSON()->false();
    $c->forward( 'View::JSON' );
}

sub detach_with_txn_failure : Private {

    my ( $self, $c, $error ) = @_;

    $error ||= join("; ", @{ $c->error });

    $c->clear_errors();

    $error =~ s/\A (.*) [\r\n]* \z/$1/xms;

    $error = "Database not changed: $error";
    $c->log->error($error);
    $c->response->status('403');  # Forbidden; must use this or
                                  # similar for ExtJS to detect
                                  # failure.
    $c->stash->{ 'success' } = JSON()->false();
    $c->stash->{ 'error' }   = $error;
    $c->forward( 'View::JSON' );
}

=head2 get_default_sale_volume

=cut

sub get_default_sale_volume : Private {

    my ( $self, $c ) = @_;

    my $defaults = $c->model('DB::SystemDefaults')->find(1);
    my $sale_volume;
    $sale_volume = $defaults->sale_volume() if $defaults;
    if ( ! defined $sale_volume ) {
        $c->log->debug("No default sale_volume found in system_defaults; checking config file...");
        $sale_volume = $c->model('DB::SaleVolume')->find({
            description => $c->config->{'default_sale_volume'},
        }) or $self->raise_exception($c, "Error retrieving default sale volume; check config settings.\n");
    }

    $c->stash->{ 'default_sale_volume' } = $sale_volume->sale_volume_id();

    return;
}

=head2 get_default_product_category

=cut

sub get_default_product_category : Private {

    my ( $self, $c ) = @_;

    my $defaults = $c->model('DB::SystemDefaults')->find(1);
    my $pcat;
    $pcat = $defaults->product_category() if $defaults;
    if ( ! defined $pcat ) {
        $c->log->debug("No default product_category found in system_defaults; checking config file...");
        $pcat = $c->model('DB::ProductCategory')->find({
            description => $c->config->{'default_product_category'},
        }) or $self->raise_exception($c, "Error retrieving default product_category; check config settings.\n");
    }

    $c->stash->{ 'default_product_category' } = $pcat->product_category_id();

    return;
}

=head1 COPYRIGHT AND LICENSE

Copyright (C) 2010-2026 by Tim F. Rayner

This library is released under version 3 of the GNU General Public
License (GPL).

=cut

__PACKAGE__->meta->make_immutable;

1;
