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

package BeerFestDB::StillagePlanner;

use 5.008;

use strict;
use warnings;

use Moose;
use namespace::autoclean;

use Carp;
use Encode qw(decode encode FB_CROAK);
use LaTeX::Encode qw(latex_encode);
use YAML::Tiny;
use List::Util qw(min max);
use POSIX qw(ceil);
use BeerFestDB::StillagePlanner::CaskEntry;
use BeerFestDB::StillagePlanner::Config;
use BeerFestDB::StillagePlanner::SlotGroup;

our $VERSION = '0.01';

# Sentinel value for "assigned to deck"
use constant DECK_IDX => -1;

=head1 NAME

BeerFestDB::StillagePlanner - Automated assignment of casks to stillage positions

=head1 SYNOPSIS

  use BeerFestDB::ORM;
  use BeerFestDB::StillagePlanner;
  use BeerFestDB::StillagePlanner::Config;

  my $schema  = BeerFestDB::ORM->connect($dsn);
  my $config  = BeerFestDB::StillagePlanner::Config->new(
                    config_file => 'stillage_plan.yml' );
  my $festival = $schema->resultset('Festival')->find(1);

  my $planner = BeerFestDB::StillagePlanner->new(
      database => $schema,
      festival => $festival,
      config   => $config,
  );

  my $n_casks  = $planner->load_casks();
  my $n_groups = $planner->build_slots();
  $planner->initialise();
  print $planner->render();
  print $planner->render_latex();
  $planner->apply();   # writes stillage_location_id, stillage_bay,
                       # and bay_position_id back to the DB

=head1 DESCRIPTION

C<BeerFestDB::StillagePlanner> assigns unplaced casks (C<cask_management>
rows whose C<stillage_location_id> is NULL) to bay positions across one
or more named stillages.

The physical constraints come from a YAML configuration file (see
L<BeerFestDB::StillagePlanner::Config>):

=over 4

=item * Each container size has a B<physical width> (in metres).

=item * Each bay position within each stillage bay has a B<physical
width>.

=item * A B<margin fraction> (default 10 %) is added to each cask width,
so the effective pitch of a cask is C<cask_width x (1 + margin)>.  A
bay position can therefore hold at most
C<floor(bay_width / effective_cask_pitch)> casks.

=back

=head1 ATTRIBUTES

=head2 database

A connected L<DBIx::Class::Schema> instance.  Required.

=cut

has 'database' => (
    is       => 'ro',
    isa      => 'DBIx::Class::Schema',
    required => 1,
);

=head2 config

A L<BeerFestDB::StillagePlanner::Config> instance.  Required.

=cut

has 'config' => (
    is       => 'ro',
    isa      => 'BeerFestDB::StillagePlanner::Config',
    required => 1,
);

# ── Internal state ────────────────────────────────────────────────────────────

# Ordered list of CaskEntry objects (sorted alphabetically after initialise())
has '_cask_entries' => (
    is      => 'rw',
    isa     => 'ArrayRef[BeerFestDB::StillagePlanner::CaskEntry]',
    default => sub { [] },
);

# Ordered list of SlotGroup objects built from the config
has '_slot_groups' => (
    is      => 'rw',
    isa     => 'ArrayRef[BeerFestDB::StillagePlanner::SlotGroup]',
    default => sub { [] },
);

# _assignment[i] = slot group index for _cask_entries[i], or DECK_IDX
has '_assignment' => (
    is      => 'rw',
    isa     => 'ArrayRef[Int]',
    default => sub { [] },
);

# _used_width[gi] = sum of effective widths (cask_width*(1+margin))
#                   for all casks currently assigned to group gi
has '_used_width' => (
    is      => 'rw',
    isa     => 'ArrayRef[Num]',
    default => sub { [] },
);

with 'BeerFestDB::Role::MenuSelector';

# ── Public methods ────────────────────────────────────────────────────────────

=head1 METHODS

=head2 load_casks

Loads all active, unassigned C<cask_management> rows for the planner's
festival from the database (i.e. rows where C<stillage_location_id> is
NULL).  Product and brewery information
is resolved via the linked C<product_order>.

If the config specifies a C<product_categories> list, only casks whose
product belongs to one of the named categories are included; all others
are silently skipped.

If the config specifies a C<dispense_methods> list, only casks whose
container size has a matching dispense method are included; all others
are silently skipped.

Casks whose C<product_order_id> is NULL, or whose container size
description is absent from the config, are skipped with a warning.

Cask numbers within each product are assigned in ascending
C<cellar_reference> order.

Returns the number of cask entries loaded.

=cut

sub load_casks {
    my ($self) = @_;

    my $db          = $self->database;
    my $festival_id = $self->festival->get_column('festival_id');
    my $config      = $self->config;

    # Build a category allowlist (lower-cased) if the config restricts
    # which product categories to include.  Empty hash → no restriction.
    my %allowed_categories;
    if ( my $cats = $config->product_categories ) {
        %allowed_categories = map { lc($_) => 1 } @$cats;
    }

    # Build a dispense-method allowlist (lower-cased) if configured.
    my %allowed_dispense_methods;
    if ( my $dms = $config->dispense_methods ) {
        %allowed_dispense_methods = map { lc($_) => 1 } @$dms;
    }

    my @caskmans = $db->resultset('CaskManagement')->search(
        {
            festival_id          => $festival_id,
            stillage_location_id => undef,
        },
    )->all;

    my @entries;
    CASKMAN: for my $cm (@caskmans) {

        # Resolve product and brewery via product_order.  This path works
        # before the cask/festival_product tables have been populated.
        my ( $product, $company );
        my $po = $cm->product_order_id;
        if ( defined $po ) {
            $product = $po->product_id;
            $company = $product->company_id;
        } else {

            # Alternatively, if there is a physical cask, we can get the
            # product via the gyle.  This path works after the 
            # cask/festival_product tables have been populated.
            my $cask = $cm->casks->first;
            if ( defined $cask ) {
                $product = $cask->gyle_id->festival_product_id->product_id;
                $company = $product->company_id;
            } else {
            
                # The database doesn't prevent orphaned cask_management rows,
                # so we may encounter one.  Warn and skip it.
                warn "Skipping orphaned cask_management "
                    . $cm->get_column('cask_management_id')
                    . ": no product_order_id and no physical casks\n";
                next CASKMAN;
            }
        }

        # Apply product category filter if one is configured
        if ( %allowed_categories ) {
            my $cat = lc( $product->product_category_id->description );
            next unless $allowed_categories{$cat};
        }

        my $beer_name    = $product->name;
        my $brewery_name = $company->name;
        my $prod_id      = $product->get_column('product_id');
        my $sort_key     = lc("$brewery_name $beer_name");

        my $cs             = $cm->container_size_id;
        my $container_type = $cs->description;

        # Apply dispense method filter if one is configured
        if ( %allowed_dispense_methods ) {
            my $dm = lc( $cs->dispense_method_id->description );
            next unless $allowed_dispense_methods{$dm};
        }

        my $cask_width;
        eval { $cask_width = $config->container_width_for($container_type) };
        if ($@) {
            warn "Skipping cask_management "
                . $cm->get_column('cask_management_id')
                . ": $@";
            next;
        }

        push @entries, BeerFestDB::StillagePlanner::CaskEntry->new(
            cask_management     => $cm,
            beer_name           => $beer_name,
            brewery_name        => $brewery_name,
            sort_key            => $sort_key,
            cask_number         => 1,      # placeholder; corrected below
            cask_count          => 1,      # placeholder; corrected below
            is_sale_or_return   => ( $cm->is_sale_or_return // 0 ) ? 1 : 0,
            container_type      => $container_type,
            product_group_id    => $prod_id,
            cask_width          => $cask_width,
        );
    }

    # Number casks within each beer by ascending cellar_reference
    my %by_product;
    for my $entry (@entries) {
        push @{ $by_product{ $entry->product_group_id } }, $entry;
    }

    for my $prod_id ( sort keys %by_product ) {
        my @beer_casks = sort {
            $a->cask_management->get_column('cellar_reference')
                <=> $b->cask_management->get_column('cellar_reference')
        } @{ $by_product{$prod_id} };

        my $count = scalar @beer_casks;
        for my $i ( 0 .. $#beer_casks ) {
            $beer_casks[$i]->cask_number( $i + 1 );
            $beer_casks[$i]->cask_count($count);
        }
    }

    $self->_cask_entries( \@entries );
    return scalar @entries;
}

=head2 build_slots

Constructs the list of L<BeerFestDB::StillagePlanner::SlotGroup>
objects from the YAML config, resolving C<StillageLocation> and
C<BayPosition> rows against the database.

Must be called before L</initialise>.  Returns the number of slot
groups created.

=cut

sub build_slots {
    my ($self) = @_;
    my $groups = $self->config->build_slot_groups( $self->database, $self->festival );
    $self->_slot_groups($groups);
    return scalar @$groups;
}

=head2 initialise

Builds the initial assignment by sorting all loaded cask entries
alphabetically (by C<sort_key>, then C<cask_number>), then placing
them beer-by-beer using a greedy first-fit strategy.

Each beer is placed entirely within a single stillage location: for
every stillage, a trial first-fit placement of the beer's casks is
simulated across just that stillage's slot groups, and the stillage
that can accommodate the most of them is used.  Any casks of the beer
that do not fit there are sent to the deck rather than being placed on
a different stillage, so a beer is never split across stillages.

If C<initial_deck_reserve> is configured (see
L<BeerFestDB::StillagePlanner::Config/initial_deck_reserve>), that
many casks are then deliberately evicted back to the deck from each
slot group, freeing capacity for L</plan> to work with.

A configurable safety buffer (see
L<BeerFestDB::StillagePlanner::Config/deck_safety_buffer>) is added to
the estimated number of casks placed on the deck before assignment.

Must be called after both L</load_casks> and L</build_slots>.

=cut

sub initialise {
    my ($self) = @_;

    croak 'Call load_casks() and build_slots() before initialise()'
        unless @{ $self->_cask_entries } && @{ $self->_slot_groups };

    my @sorted = sort {
            $a->sort_key    cmp $b->sort_key
        ||  $a->cask_number <=> $b->cask_number
    } @{ $self->_cask_entries };

    my $groups   = $self->_slot_groups;
    my $n_groups = scalar @$groups;
    my $margin   = $self->config->margin;

    my $n_casks = scalar @sorted;
    my $deck_buffer_casks = ceil( $self->config->deck_safety_buffer * $n_casks );
    my $deck_probability = min(
        1,
        $self->capacity_deck_probability() + $deck_buffer_casks / $n_casks,
    );

    # Slot groups grouped by stillage, bay, then level. Within a tier,
    # preserve the configured position order so matching positions fill in
    # rounds before allocation moves to the next bay. Each tier group is
    # effectively an arrayref of slot group indices.
    my ( @stillage_ids, %stillage_levels, %stillage_tier_groups );
    for my $gi ( 0 .. $n_groups - 1 ) {
        my $sl_id = $groups->[$gi]->stillage_location->get_column('stillage_location_id');
        push @stillage_ids, $sl_id unless exists $stillage_levels{$sl_id};

        my ($level) = $groups->[$gi]->bay_position->description =~ /\A(\S+)/;
        push @{ $stillage_levels{$sl_id} }, $level
            unless grep { $_ eq $level } @{ $stillage_levels{$sl_id} };
        push @{ $stillage_tier_groups{$sl_id}{$level}{ $groups->[$gi]->bay_number } }, $gi;
    }

    # Build a slightly flatter list of tiers for each stillage, ordered
    # by stillage, bay number and level.
    my %stillage_tiers;
    for my $sl_id (@stillage_ids) {
        my %bay_numbers;
        for my $level ( @{ $stillage_levels{$sl_id} } ) {
            $bay_numbers{$_} = 1
                for keys %{ $stillage_tier_groups{$sl_id}{$level} };
        }
        for my $bay_number ( sort { $a <=> $b } keys %bay_numbers ) {
            for my $level ( @{ $stillage_levels{$sl_id} } ) {
                next unless exists $stillage_tier_groups{$sl_id}{$level}{$bay_number};
                push @{ $stillage_tiers{$sl_id} },
                    $stillage_tier_groups{$sl_id}{$level}{$bay_number};
            }
        }
    }

    my @used_w = (0) x $n_groups;
    my @assign = (DECK_IDX) x scalar(@sorted);
    my %stillage_cursor = map { $_ => [ 0, 0 ] } @stillage_ids;

    # Process casks beer-by-beer (contiguous runs after the alphabetical
    # sort, since all of a beer's casks share the same sort_key) so that
    # a beer is never split across stillage locations.
    my ( @beers, @beer_sizes );
    my $scan = 0;
    while ( $scan <= $#sorted ) {
        my $prod_id = $sorted[$scan]->product_group_id;
        my $start   = $scan;
        $scan++ while $scan <= $#sorted && $sorted[$scan]->product_group_id == $prod_id;
        push @beers,      [ $start .. $scan - 1 ];
        push @beer_sizes, $scan - $start;
    }

    my $deck_probabilities = _deck_cask_probabilities(
        $deck_probability, scalar(@sorted), \@beer_sizes
    );

    # Figure out which casks of each beer are expected to be placed on the deck
    # and record them in %deck_casks.  The deck probability is distributed across
    # all beers, starting with their last casks, so that the expected overflow
    # is spread across the product line.
    my %deck_casks;
    my $deck_draw = rand();
    my $cumulative_probability = 0;
    my $max_beer_size = max(0, @beer_sizes);
    for my $tail_rank ( 1 .. $max_beer_size ) {
        for my $beer_number ( 0 .. $#beers ) {
            next if $beer_sizes[$beer_number] < $tail_rank;

            my $cask_offset = $beer_sizes[$beer_number] - $tail_rank;
            my $probability = $deck_probabilities->[$beer_number][$cask_offset];
            my $before = int( $cumulative_probability + $deck_draw );
            $cumulative_probability += $probability;
            $deck_casks{$beer_number}{$cask_offset} = 1
                if int( $cumulative_probability + $deck_draw ) > $before;
        }
    }

    for my $beer_number ( 0 .. $#beers ) {
        my @beer_idx = @{ $beers[$beer_number] };
        my $beer_start = $beer_idx[0];

        # Remove decked casks from the list of casks to be placed in stillages
        @beer_idx = grep {
            !$deck_casks{$beer_number}{ $_ - $beer_start }
        } @beer_idx;

        my ( $best_placement, $best_count, $best_cursor, $best_stillage_id ) = ( {}, -1 );

        # Iterate over stillages, trying to place the beer's casks in each one.  The
        # stillage that can accommodate the most casks is used.  If a stillage cannot
        # fit all of the beer's casks, the remainder are left on the deck rather than
        # being placed on a different stillage.
        for my $sl_id (@stillage_ids) {
            my @trial_used = @used_w;
            my ( $trial_tier, $trial_group ) = @{ $stillage_cursor{$sl_id} };
            my %placement;
            my $count = 0;

            # Iterate over the beer's casks, trying to place each one in the current 
            # stillage's tiers.  If a cask cannot fit in the current tier, move to
            # the next tier.  If a cask cannot fit in any tier, it is not 
            # placed in this stillage.
            for my $bi (@beer_idx) {
                my $cw = $sorted[$bi]->cask_width;
                my $tiers = $stillage_tiers{$sl_id};

                TIER: for my $ti ( $trial_tier .. $#$tiers ) {
                    my $tier = $tiers->[$ti];
                    my $start = $ti == $trial_tier ? $trial_group : 0;
                    for my $offset ( 0 .. $#$tier ) {
                        my $position = ( $start + $offset ) % @$tier;
                        my $gi = $tier->[$position];
                        next unless $groups->[$gi]->can_fit( $trial_used[$gi], $cw );

                        $placement{$bi} = $gi;
                        $trial_used[$gi] += $cw * ( 1 + $margin );
                        $count++;
                        $trial_tier  = $ti;
                        $trial_group = ( $position + 1 ) % @$tier;
                        last TIER;
                    }
                }
            }

            # If this stillage can accommodate more casks than any previous stillage, remember
            # the placement and the cursor position for the next beer.
            if ( $count > $best_count ) {
                $best_count     = $count;
                $best_placement = \%placement;
                $best_cursor    = [ $trial_tier, $trial_group ];
                $best_stillage_id = $sl_id;
            }
            last if $best_count == scalar(@beer_idx);
        }

        $stillage_cursor{$best_stillage_id} = $best_cursor
            if defined $best_cursor;

        # Assign the best placement found for this beer's casks, leaving any unplaced
        # casks on the deck.
        for my $bi (@beer_idx) {
            if ( exists $best_placement->{$bi} ) {
                my $gi = $best_placement->{$bi};
                $assign[$bi]  = $gi;
                $used_w[$gi] += $sorted[$bi]->cask_width * ( 1 + $margin );
            }
        }
    }

    # Deliberately free up space for the planner: evict the last
    # $reserve casks placed in each slot group back to the deck.
    if ( my $reserve = $self->config->initial_deck_reserve ) {
        for my $gi ( 0 .. $n_groups - 1 ) {
            my @occupants = grep { $assign[$_] == $gi } 0 .. $#sorted;
            my $n_evict   = $reserve < @occupants ? $reserve : scalar @occupants;
            next unless $n_evict;

            for my $bi ( @occupants[ scalar(@occupants) - $n_evict .. $#occupants ] ) {
                $used_w[$gi] -= $sorted[$bi]->cask_width * ( 1 + $margin );
                $assign[$bi]  = DECK_IDX;
            }
        }
    }

    # Store sorted entries so _assignment[i] <-> _cask_entries[i] are consistent
    $self->_cask_entries( \@sorted );
    $self->_assignment( \@assign );
    $self->_used_width( \@used_w );
    return;
}

=head2 capacity_deck_probability

Calculates the expected fraction of casks that will be placed on the deck

=cut

sub capacity_deck_probability {

    my ( $self ) = @_;

    # Estimate the total capacity using the median cask width. The resulting
    # deck fraction is distributed across beers, starting with their last
    # casks, so estimated overflow is spread across the product line.
    my $median_cask_width = 0;
    my @cask_widths = map { $_->cask_width } @{ $self->_cask_entries };
    @cask_widths = sort { $a <=> $b } @cask_widths;
    my $n_casks = scalar @cask_widths;
    if ( $n_casks % 2 == 1 ) {
        $median_cask_width = $cask_widths[ $n_casks / 2 ];
    } else {
        $median_cask_width = ( $cask_widths[ $n_casks / 2 - 1 ] + $cask_widths[ $n_casks / 2 ] ) / 2;
    }
    my $total_capacity = 0;

    warn sprintf( "Median cask width: %.3f m\n", $median_cask_width );

    for my $group ( @{ $self->_slot_groups } ) {
        $total_capacity += $group->capacity_for($median_cask_width);
    }
    my $required_capacity = $n_casks;

    warn sprintf( "Total stillage capacity: %.1f casks\n", $total_capacity );
    warn sprintf( "Required capacity: %d casks\n", $required_capacity );

    return 1 - min( 1, $total_capacity / $required_capacity );
}

# Returns a per-cask deck probability for each beer, ordered by cask number.
# Expected deck placements are allocated by tail rank across all beers, so
# the last cask of each beer is considered before any penultimate cask.
sub _deck_cask_probabilities {
    my ( $deck_probability, $total_casks, $beer_sizes ) = @_;

    my @probabilities = map { [ (0) x $_ ] } @$beer_sizes;

    my $remaining = $deck_probability * $total_casks;
    my $max_size = max( 0, @$beer_sizes );

    for my $tail_rank ( 1 .. $max_size ) {
        my @candidates = grep { $beer_sizes->[$_] >= $tail_rank } 0 .. $#$beer_sizes;
        last unless @candidates;

        my $probability = min( 1, $remaining / scalar(@candidates) );
        for my $beer_number (@candidates) {
            $probabilities[$beer_number][ $beer_sizes->[$beer_number] - $tail_rank ] = $probability;
        }
        $remaining -= $probability * scalar(@candidates);
        last if $remaining <= 0;
    }

    return \@probabilities;
}

=head2 export_plan($file)

Writes the current assignment to a YAML file. Casks and slot groups are
identified by their database-backed IDs so the assignment can be loaded
by another planner run with the same festival and configuration.

The file contains a C<format> identifier, a format C<version>, the
C<festival_id>, and an C<assignments> sequence. Each assignment pairs a
C<cask_management_id> with a C<slot_group_id>; the value C<deck> denotes
a cask that does not fit on the stillage. Each assignment also has a
YAML comment with the cask name and human-readable destination. The
exported YAML is encoded as UTF-8.

=cut

sub export_plan {
    my ( $self, $file ) = @_;

    croak 'A YAML plan filename is required'
        unless defined $file && length $file;
    croak 'Call load_casks() and build_slots() before export_plan()'
        unless @{ $self->_cask_entries } && @{ $self->_slot_groups };
    croak 'Call initialise() or import_plan() before export_plan()'
        unless @{ $self->_assignment }
        && @{ $self->_assignment } == @{ $self->_cask_entries };

    my $casks  = $self->_cask_entries;
    my $groups = $self->_slot_groups;
    my $assign = $self->_assignment;
    my ( @assignments, %assignment_comments );

    for my $ci ( 0 .. $#$casks ) {
        my $gi = $assign->[$ci];
        my $entry = $casks->[$ci];
        croak "Invalid slot group index '$gi' for cask "
            . $entry->cask_management->get_column('cask_management_id')
            if $gi != DECK_IDX && ( $gi < 0 || $gi > $#$groups );

        my $cm_id = $entry->cask_management->get_column('cask_management_id');
        my $destination = $gi == DECK_IDX
            ? 'Deck (not assigned to a slot group)'
            : $groups->[$gi]->label;
        push @assignments, {
            cask_management_id => 0 + $cm_id,
            slot_group_id => $gi == DECK_IDX ? 'deck' : $groups->[$gi]->id,
        };
        my $cask_comment = 'Cask: ' . _decode_export_text( $entry->label );
        my $destination_comment = 'Destination: ' . _decode_export_text($destination);
        $_ =~ s/[\x00-\x1f\x7f]/ /g for $cask_comment, $destination_comment;
        $assignment_comments{$cm_id} = {
            cask        => $cask_comment,
            destination => $destination_comment,
        };
    }

    my $data = {
        format      => 'beerfestdb-stillage-plan',
        version     => 1,
        festival_id => 0 + $self->festival->get_column('festival_id'),
        assignments => \@assignments,
    };

    my $yaml = YAML::Tiny->new($data)->write_string;
    $yaml =~ s/^  -\n    cask_management_id: (\d+)\n    slot_group_id: (.+)$/
        _format_assignment_entry( $1, $2, \%assignment_comments )
    /mge;
    my $yaml_bytes = encode( 'UTF-8', $yaml );

    open my $fh, '>:raw', $file
        or croak "Failed to write stillage plan '$file': $!";
    print {$fh} $yaml_bytes
        or croak "Failed to write stillage plan '$file': $!";
    close $fh
        or croak "Failed to close stillage plan '$file': $!";
    return;
}

sub _format_assignment_entry {
    my ( $cm_id, $slot_group_id, $comments ) = @_;
    return "  -\n"
        . '    # ' . $comments->{$cm_id}{cask} . "\n"
        . "    cask_management_id: $cm_id\n"
        . '    # ' . $comments->{$cm_id}{destination} . "\n"
        . "    slot_group_id: $slot_group_id";
}

sub _decode_export_text {
    my ($text) = @_;
    return $text if utf8::is_utf8($text);
    return decode( 'UTF-8', $text, FB_CROAK );
}

=head2 import_plan($file)

Loads an assignment from a YAML file produced by L</export_plan>. The
saved plan must match the current festival and contain exactly the
currently loaded casks. Slot-group IDs and width constraints are
validated before the planner state is changed.

=cut

sub import_plan {
    my ( $self, $file ) = @_;

    croak 'A YAML plan filename is required'
        unless defined $file && length $file;
    croak 'Call load_casks() and build_slots() before import_plan()'
        unless @{ $self->_cask_entries } && @{ $self->_slot_groups };

    my $yaml = YAML::Tiny->read($file)
        or croak "Failed to parse stillage plan '$file': " . YAML::Tiny->errstr;
    my $data = $yaml->[0];
    croak "Stillage plan '$file' must contain a YAML mapping"
        unless ref($data) eq 'HASH';
    croak "Unsupported stillage plan format in '$file'"
        unless defined $data->{format} && !ref($data->{format})
            && $data->{format} eq 'beerfestdb-stillage-plan';
    croak "Unsupported stillage plan version in '$file'"
        unless defined $data->{version} && !ref($data->{version})
            && $data->{version} eq '1';

    my $festival_id = $self->festival->get_column('festival_id');
    croak "Stillage plan '$file' has no valid festival_id"
        unless defined $data->{festival_id}
            && !ref($data->{festival_id})
            && $data->{festival_id} =~ /\A\d+\z/;
    croak "Stillage plan '$file' is for festival $data->{festival_id}, not $festival_id"
        unless $data->{festival_id} eq $festival_id;
    croak "Stillage plan '$file' assignments must be a YAML sequence"
        unless ref($data->{assignments}) eq 'ARRAY';

    my @casks = sort {
            $a->sort_key     cmp $b->sort_key
        ||  $a->cask_number <=> $b->cask_number
    } @{ $self->_cask_entries };
    my $groups = $self->_slot_groups;
    my %cask_index = map {
        $casks[$_]->cask_management->get_column('cask_management_id') => $_
    } 0 .. $#casks;
    my %group_index = map { $groups->[$_]->id => $_ } 0 .. $#$groups;
    my ( @assign, @used_width, %seen );
    @assign     = (DECK_IDX) x scalar(@casks);
    @used_width = (0) x scalar(@$groups);

    for my $row ( @{ $data->{assignments} } ) {
        croak "Invalid assignment in stillage plan '$file'"
            unless ref($row) eq 'HASH'
                && defined $row->{cask_management_id}
                && !ref($row->{cask_management_id})
                && $row->{cask_management_id} =~ /\A\d+\z/
                && defined $row->{slot_group_id}
                && !ref($row->{slot_group_id});

        my $cm_id = $row->{cask_management_id};
        croak "Duplicate cask_management_id '$cm_id' in stillage plan '$file'"
            if $seen{$cm_id}++;
        croak "Cask $cm_id in stillage plan '$file' is not currently available"
            unless exists $cask_index{$cm_id};

        my $ci = $cask_index{$cm_id};
        my $slot_id = $row->{slot_group_id};
        next if $slot_id eq 'deck';

        croak "Unknown slot_group_id '$slot_id' in stillage plan '$file'"
            unless exists $group_index{$slot_id};
        my $gi = $group_index{$slot_id};
        my $width = $casks[$ci]->cask_width * ( 1 + $self->config->margin );
        croak "Slot group '$slot_id' exceeds capacity in stillage plan '$file'"
            unless $groups->[$gi]->can_fit( $used_width[$gi], $casks[$ci]->cask_width );

        $assign[$ci] = $gi;
        $used_width[$gi] += $width;
    }

    for my $cm_id ( keys %cask_index ) {
        croak "Cask $cm_id is missing from stillage plan '$file'"
            unless $seen{$cm_id};
    }

    $self->_cask_entries( \@casks );
    $self->_assignment( \@assign );
    $self->_used_width( \@used_width );
    return;
}

=head2 apply

Writes the current planned assignment back to the database inside a
single transaction.

For on-stillage casks, sets C<stillage_location_id>, C<stillage_bay>,
and C<bay_position_id>.

For deck casks, NULLs all three location fields.

Note: C<stillage_x_location>, C<stillage_y_location>, and
C<stillage_z_location> are not modified.

=cut

sub apply {
    my ($self) = @_;

    my $db     = $self->database;
    my $casks  = $self->_cask_entries;
    my $groups = $self->_slot_groups;
    my $assign = $self->_assignment;

    $db->txn_do(
        sub {
            for my $ci ( 0 .. $#$casks ) {
                my $cm = $casks->[$ci]->cask_management;
                my $gi = $assign->[$ci];

                if ( $gi != DECK_IDX ) {
                    my $g = $groups->[$gi];
                    $cm->update(
                        {
                            stillage_location_id => $g->stillage_location
                                ->get_column('stillage_location_id'),
                            stillage_bay    => $g->bay_number,
                            bay_position_id => $g->bay_position
                                ->get_column('bay_position_id'),
                        }
                    );
                }
                else {
                    $cm->update(
                        {
                            stillage_location_id => undef,
                            stillage_bay         => undef,
                            bay_position_id      => undef,
                        }
                    );
                }
            }
        }
    );

    return;
}

=head2 render

Returns a human-readable multi-line string of the current planned
assignment, grouped by slot group.  Includes effective width usage per
slot group, and a separate deck section for overflow casks.

=cut

sub render {
    my ($self) = @_;

    my $casks  = $self->_cask_entries;
    my $groups = $self->_slot_groups;
    my $assign = $self->_assignment;
    my $used_w = $self->_used_width;

    my @lines;

    my %by_gi;
    my @deck;
    for my $ci ( 0 .. $#$casks ) {
        my $gi = $assign->[$ci];
        if ( $gi == DECK_IDX ) {
            push @deck, $casks->[$ci];
        }
        else {
            push @{ $by_gi{$gi} }, $casks->[$ci];
        }
    }

    for my $gi ( 0 .. $#$groups ) {
        my $group  = $groups->[$gi];
        my $uw     = $used_w->[$gi] // 0;
        my @in_grp = sort { $a->sort_key cmp $b->sort_key }
                         @{ $by_gi{$gi} // [] };

        push @lines, sprintf( '[%s]  %.2fm / %.2fm used',
            $group->label, $uw, $group->width );

        if (@in_grp) {
            push @lines, '  ' . $_->label for @in_grp;
        }
        else {
            push @lines, '  (empty)';
        }
        push @lines, '';
    }

    if (@deck) {
        push @lines, '--- DECK ---';
        push @lines, '  ' . $_->label
            for sort { $a->sort_key cmp $b->sort_key } @deck;
        push @lines, '';
    }

    return join( "\n", @lines );
}

=head2 render_latex

Returns a standalone LaTeX document showing each stillage bay as a table.
Each slot group is a column, columns are grouped by their level (for
example, Top and Bottom), and rows show assigned casks in alphabetical
order within each slot group. Casks assigned to the deck are listed
separately.

Call L</load_casks>, L</build_slots>, and L</initialise> or
L</import_plan> before rendering.

=cut

sub render_latex {
    my ($self) = @_;

    my $casks  = $self->_cask_entries;
    my $groups = $self->_slot_groups;
    my $assign = $self->_assignment;
    croak 'Call load_casks() and build_slots() before render_latex()'
        unless @$casks && @$groups;
    croak 'Call initialise() or import_plan() before render_latex()'
        unless @$assign;
    croak 'Assignment length does not match the loaded casks'
        unless @$assign == @$casks;

    my ( %by_group, @deck, @bays, %bay_by_id );
    for my $ci ( 0 .. $#$casks ) {
        my $gi = $assign->[$ci];
        croak "Invalid slot group index '$gi' for cask "
            . $casks->[$ci]->cask_management->get_column('cask_management_id')
            if $gi != DECK_IDX && ( $gi < 0 || $gi > $#$groups );

        if ( $gi == DECK_IDX ) {
            push @deck, $casks->[$ci];
        }
        else {
            push @{ $by_group{$gi} }, $casks->[$ci];
        }
    }

    for my $gi ( 0 .. $#$groups ) {
        my $group = $groups->[$gi];
        my $description = $group->bay_position->description;
        my ( $level, $position ) = $description =~ /\A(\S+)(?:\s+(.+))?\z/;
        $level    = $description unless defined $level;
        $position = q{}          unless defined $position;

        my $bay_id = $group->bay_id;
        if ( !exists $bay_by_id{$bay_id} ) {
            $bay_by_id{$bay_id} = {
                stillage => $group->stillage_location->description,
                number   => $group->bay_number,
                levels   => [],
                groups   => {},
            };
            push @bays, $bay_by_id{$bay_id};
        }

        my $bay = $bay_by_id{$bay_id};
        push @{ $bay->{levels} }, $level
            unless exists $bay->{groups}{$level};
        push @{ $bay->{groups}{$level} }, {
            index    => $gi,
            position => $position,
            width    => $group->width,
        };
    }

    my @lines = (
        '\documentclass[a4paper]{article}',
        '\usepackage[margin=1cm]{geometry}',
        '\usepackage{pdflscape}',
        '\usepackage{array}',
        '\pagestyle{empty}',
        '\begin{document}',
        '\begin{landscape}',
    );

    for my $bay_index ( 0 .. $#bays ) {
        my $bay = $bays[$bay_index];
        my @columns = map { @{ $bay->{groups}{$_} } } @{ $bay->{levels} };

        # Column width here is effectively limited to 4cm so we can have up to 6 columns on a landscape A4 page.
        #  If we have more than 6 columns, the table will overflow the page.
        my $column_spec = '|'
            . join( '|', ('>{\raggedright\arraybackslash}p{4.0cm}') x @columns ) . '|';
        my @level_headers = map {
            '\multicolumn{' . scalar( @{ $bay->{groups}{$_} } )
                . '}{|c|}{\textbf{' . _latex_escape($_) . '}}'
        } @{ $bay->{levels} };
        my @position_headers = map {
            my $label = length $_->{position}
                ? _latex_escape($_->{position})
                : '\textemdash{}';
            '\shortstack{' . $label . '\\\\('
                . sprintf( '%.2f', $_->{width} ) . '\,m)}'
        } @columns;
        my $max_rows = 0;
        for my $column (@columns) {
            my $count = scalar @{ $by_group{ $column->{index} } // [] };
            $max_rows = $count if $count > $max_rows;
        }

        push @lines,
            '\section*{' . _latex_escape($bay->{stillage})
                . ' -- Bay ' . $bay->{number} . '}',
            '\small',
            '\begin{tabular}{' . $column_spec . '}',
            '\hline',
            join( ' & ', @level_headers ) . ' \\\\',
            '\hline',
            join( ' & ', @position_headers ) . ' \\\\',
            '\hline';

        if ($max_rows) {
            for my $row ( 0 .. $max_rows - 1 ) {
                my @cells = map {
                    my $entries = $by_group{ $_->{index} } // [];
                    $row < @$entries
                        ? _latex_escape( $entries->[$row]->label )
                        : '---'
                } @columns;
                push @lines, join( ' & ', @cells ) . ' \\\\',
                    '\hline';
            }
        }
        else {
            push @lines,
                '\multicolumn{' . scalar(@columns)
                    . '}{|c|}{No casks assigned.} \\\\',
                '\hline';
        }

        push @lines, '\end{tabular}', q{};
    }

    push @lines, '\end{landscape}';

    if (@deck) {
        push @lines, '\section*{Deck (not assigned to a slot group)}',
            '\begin{itemize}';
        push @lines, '\item ' . _latex_escape($_->label)
            for sort { $a->sort_key cmp $b->sort_key } @deck;
        push @lines, '\end{itemize}', q{};
    }

    push @lines, '\end{document}';
    return join( "\n", @lines ) . "\n";
}

# ── Private helpers ───────────────────────────────────────────────────────────

sub _latex_escape {
    my ($text) = @_;
    return latex_encode( _decode_export_text($text) );
}


no Moose;
__PACKAGE__->meta->make_immutable;

1;
__END__

=head1 COPYRIGHT AND LICENSE

Copyright (C) 2010-2026 by Tim F. Rayner

This library is released under version 3 of the GNU General Public
License (GPL).

=head1 BUGS

Probably.

=cut

