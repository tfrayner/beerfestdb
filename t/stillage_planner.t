use strict;
use warnings;
use Test::More;
use Test::Exception;
use File::Temp qw(tempfile);
use Encode qw(decode encode FB_CROAK);
use lib 't/lib';
use TestFestivalDB qw(schema);

BEGIN { use_ok 'BeerFestDB::StillagePlanner' }
BEGIN { use_ok 'BeerFestDB::StillagePlanner::CaskEntry' }
BEGIN { use_ok 'BeerFestDB::StillagePlanner::Config' }
BEGIN { use_ok 'BeerFestDB::StillagePlanner::SlotGroup' }

my $s = schema();

# ── Test helpers ──────────────────────────────────────────────────────────────

my $CONFIG_FILE = 't/data/stillage_plan_test.yml';

sub make_config {
    return BeerFestDB::StillagePlanner::Config->new(
        config_file => $CONFIG_FILE,
    );
}

sub make_planner {
    my $fest = $s->resultset('Festival')->find(1);
    return BeerFestDB::StillagePlanner->new(
        database => $s,
        festival => $fest,
        config   => make_config(),
        @_,
    );
}

# ── Extra fixtures ────────────────────────────────────────────────────────────
#
# The pristine TestFestivalDB provides:
#   Festival 1, Company 1 (TestBrewer), Product 1 (TestBeer),
#   OrderBatch 1, StillageLocation 1 (TestStillage),
#   CaskManagement 1 (firkin, cellar_ref=1, stillage_location_id=1).
#
# We add:
#   - "PlannerTestStillage" (StillageLocation 2) for build_slot_groups to find
#   - BayPosition vocab rows (Top Front id=1, Bottom Front id=6)
#   - Two more companies/products, each with a ProductOrder and several
#     unassigned CaskManagement rows (stillage_location_id => undef)
#   - One SOR cask (is_sale_or_return=1) to exercise the SOR deck penalty

# PlannerTestStillage (referenced by t/data/stillage_plan_test.yml)
$s->resultset('StillageLocation')->find_or_create({
    stillage_location_id => 2,
    festival_id          => 1,
    description          => 'PlannerTestStillage',
});

# BayPosition vocab: Top Front = id 1, Bottom Front = id 6
# (from initialise_vocabs.sql; test DB may not have them yet)
$s->resultset('BayPosition')->find_or_create({ bay_position_id => 1, description => 'Top Front' });
$s->resultset('BayPosition')->find_or_create({ bay_position_id => 6, description => 'Bottom Front' });

# --- Company 2 / AardvarkBrew ---
$s->resultset('Company')->find_or_create({
    company_id        => 2,
    company_region_id => 5,
    name              => 'AardvarkBrew',
});
$s->resultset('Product')->find_or_create({
    product_id          => 2,
    company_id          => 2,
    product_category_id => 2,
    name                => 'Amber',
});

# ProductOrder 1: AardvarkBrew Amber firkins
$s->resultset('ProductOrder')->find_or_create({
    product_order_id       => 1,
    order_batch_id         => 1,
    product_id             => 2,
    distributor_company_id => 2,
    container_size_id      => 1,   # firkin
    cask_count             => 2,
    currency_id            => 1,
    is_sale_or_return      => 0,
});

# CaskManagement 2 & 3: two unassigned firkins for AardvarkBrew Amber
# cellar_reference 10/11 to avoid conflict with existing cm_id=1 (ref=1)
$s->resultset('CaskManagement')->find_or_create({
    cask_management_id   => 2,
    festival_id          => 1,
    container_size_id    => 1,   # firkin
    currency_id          => 1,
    product_order_id     => 1,
    stillage_location_id => undef,
    cellar_reference     => 10,
});
$s->resultset('CaskManagement')->find_or_create({
    cask_management_id   => 3,
    festival_id          => 1,
    container_size_id    => 1,
    currency_id          => 1,
    product_order_id     => 1,
    stillage_location_id => undef,
    cellar_reference     => 11,
});

# --- Company 3 / ZymurgyZone ---
$s->resultset('Company')->find_or_create({
    company_id        => 3,
    company_region_id => 5,
    name              => 'ZymurgyZone',
});
$s->resultset('Product')->find_or_create({
    product_id          => 3,
    company_id          => 3,
    product_category_id => 2,
    name                => 'Zenith',
});

# ProductOrder 2: ZymurgyZone Zenith firkins
$s->resultset('ProductOrder')->find_or_create({
    product_order_id       => 2,
    order_batch_id         => 1,
    product_id             => 3,
    distributor_company_id => 3,
    container_size_id      => 1,   # firkin
    cask_count             => 2,
    currency_id            => 1,
    is_sale_or_return      => 0,
});

# CaskManagement 4 & 5: two unassigned firkins for ZymurgyZone Zenith
# CaskManagement 5 is SOR (flag set directly on the cask_management row)
$s->resultset('CaskManagement')->find_or_create({
    cask_management_id   => 4,
    festival_id          => 1,
    container_size_id    => 1,
    currency_id          => 1,
    product_order_id     => 2,
    stillage_location_id => undef,
    cellar_reference     => 20,
});
$s->resultset('CaskManagement')->find_or_create({
    cask_management_id    => 5,
    festival_id           => 1,
    container_size_id     => 1,
    currency_id           => 1,
    product_order_id      => 2,
    stillage_location_id  => undef,
    cellar_reference      => 21,
    is_sale_or_return     => 1,
});

# ── Config tests ──────────────────────────────────────────────────────────────

subtest 'Config loads YAML correctly' => sub {
    my $cfg;
    lives_ok { $cfg = make_config() } 'Config->new lives';

    cmp_ok( $cfg->margin, '==', 0.10, 'margin is 0.10' );
    is( $cfg->container_width_for('firkin'),    0.45, 'firkin width 0.45' );
    is( $cfg->container_width_for('kilderkin'), 0.58, 'kilderkin width 0.58' );
    dies_ok { $cfg->container_width_for('nonexistent') }
        'container_width_for dies for unknown size';
    is( $cfg->deck_safety_buffer, 0, 'configured zero disables deck safety buffer' );
    my $default_buffer_cfg = BeerFestDB::StillagePlanner::Config->new(
        config_file => 't/data/stillage_plan_filter_test.yml',
    );
    is( $default_buffer_cfg->deck_safety_buffer, 0.02,
        'deck safety buffer defaults to 2%' );
    my ( $invalid_buffer_fh, $invalid_buffer_file ) = tempfile();
    print {$invalid_buffer_fh} "deck_safety_buffer: 1.01\n";
    close $invalid_buffer_fh;
    my $invalid_buffer_cfg = BeerFestDB::StillagePlanner::Config->new(
        config_file => $invalid_buffer_file,
    );
    dies_ok { $invalid_buffer_cfg->deck_safety_buffer }
        'deck safety buffer rejects values above 1';
    unlink $invalid_buffer_file;

    # product_categories is set in the test YAML
    my $cats = $cfg->product_categories;
    ok( defined $cats && ref($cats) eq 'ARRAY', 'product_categories returns arrayref' );
    is( $cats->[0], 'foreign beer', 'first category is foreign beer' );

    # dispense_methods is set in the test YAML
    my $dms = $cfg->dispense_methods;
    ok( defined $dms && ref($dms) eq 'ARRAY', 'dispense_methods returns arrayref' );
    is( $dms->[0], 'cask', 'first dispense method is cask' );
};

# ── product_categories filter test ───────────────────────────────────────────

subtest 'load_casks respects product_categories filter' => sub {
    # Config with product_categories: [beer] -- test products are all
    # 'foreign beer' (category_id=2), so the filter should exclude them all.
    my $filter_cfg = BeerFestDB::StillagePlanner::Config->new(
        config_file => 't/data/stillage_plan_filter_test.yml',
    );
    my $cats = $filter_cfg->product_categories;
    is( $cats->[0], 'beer', 'filter config has beer category' );

    my $fest = $s->resultset('Festival')->find(1);
    my $p = BeerFestDB::StillagePlanner->new(
        database => $s,
        festival => $fest,
        config   => $filter_cfg,
    );
    my $n;
    lives_ok { $n = $p->load_casks() } 'load_casks with category filter lives';
    is( $n, 0, 'category filter excludes all foreign beer casks' );
};

# ── dispense_methods filter test ──────────────────────────────────────────────

subtest 'load_casks respects dispense_methods filter' => sub {
    # Config with dispense_methods: [key keg] -- test casks all use
    # container_size_id=1 (firkin, dispense_method='cask'), so the filter
    # should exclude them all.
    my $dm_filter_cfg = BeerFestDB::StillagePlanner::Config->new(
        config_file => 't/data/stillage_plan_dm_filter_test.yml',
    );
    my $dms = $dm_filter_cfg->dispense_methods;
    is( $dms->[0], 'key keg', 'DM filter config has key keg method' );

    my $fest = $s->resultset('Festival')->find(1);
    my $p = BeerFestDB::StillagePlanner->new(
        database => $s,
        festival => $fest,
        config   => $dm_filter_cfg,
    );
    my $n;
    lives_ok { $n = $p->load_casks() } 'load_casks with DM filter lives';
    is( $n, 0, 'DM filter excludes all cask-dispense casks' );
};

# ── SlotGroup tests ───────────────────────────────────────────────────────────

subtest 'SlotGroup capacity_for and can_fit' => sub {
    my $sl  = $s->resultset('StillageLocation')->find(2);
    my $bp  = $s->resultset('BayPosition')->find(1);

    my $sg = BeerFestDB::StillagePlanner::SlotGroup->new(
        stillage_location => $sl,
        bay_number        => 1,
        bay_position      => $bp,
        width             => 4.0,
        margin            => 0.10,
    );

    # capacity = floor(4.0 / (0.45 * 1.1)) = floor(4.0 / 0.495) = floor(8.08) = 8
    is( $sg->capacity_for(0.45), 8, 'capacity_for firkin width = 8' );

    ok(  $sg->can_fit(0.0,  0.45), 'can fit first cask into empty slot' );
    ok(  $sg->can_fit(3.5,  0.45), 'can fit when sum is within width' );
    ok( !$sg->can_fit(3.6,  0.45), 'cannot fit when sum exceeds width' );
    # effective pitch = 0.45 * 1.1 = 0.495; 8 casks use 3.96m; 4.0 - 3.96 = 0.04 to spare
    ok(  $sg->can_fit(3.96, 0.001), 'can fit tiny cask into nearly-full slot' );

    is( $sg->bay_id,   '2:1',   'bay_id is stillage_id:bay_num' );
};

# ── build_slots test ──────────────────────────────────────────────────────────

subtest 'build_slots returns correct slot groups' => sub {
    my $p = make_planner();
    my $n;
    lives_ok { $n = $p->build_slots() } 'build_slots lives';

    # Config has 3 positions: Bay1/TopFront(4m), Bay1/BottomFront(3m), Bay2/TopFront(2m)
    is( $n, 3, 'build_slots returns 3 slot groups' );

    my $groups = $p->_slot_groups;
    cmp_ok( $groups->[0]->width, '==', 4.0, 'first group width 4.0' );
    cmp_ok( $groups->[1]->width, '==', 3.0, 'second group width 3.0' );
    cmp_ok( $groups->[2]->width, '==', 2.0, 'third group width 2.0' );
};

# ── load_casks test ───────────────────────────────────────────────────────────

subtest 'load_casks loads only unassigned casks' => sub {
    my $p = make_planner();
    my $n;
    lives_ok { $n = $p->load_casks() } 'load_casks lives';

    # CaskManagement 1 is already assigned (stillage_location_id=1) -- should be skipped
    # CaskManagement 2-5 are unassigned
    is( $n, 4, 'load_casks returns 4 unassigned casks' );

    my $entries = $p->_cask_entries;
    my @sor = grep { $_->is_sale_or_return } @$entries;
    is( scalar @sor, 1, 'one SOR cask loaded' );

    # Check cask_width is populated
    for my $e (@$entries) {
        ok( defined $e->cask_width && $e->cask_width > 0,
            'cask_width populated for ' . $e->label );
    }

    # Verify cask numbering within each beer
    my %by_product;
    push @{ $by_product{ $_->product_group_id } }, $_ for @$entries;
    for my $prod_id ( keys %by_product ) {
        my @beer = sort { $a->cask_number <=> $b->cask_number }
                        @{ $by_product{$prod_id} };
        is( $beer[0]->cask_number, 1,
            "first cask of product $prod_id numbered 1" );
        is( $beer[-1]->cask_count, scalar @beer,
            "cask_count matches total for product $prod_id" );
    }
};

subtest 'load_casks resolves product through a physical cask' => sub {
    my $cm = $s->resultset('CaskManagement')->create({
        cask_management_id   => 6,
        festival_id          => 1,
        container_size_id    => 1,
        currency_id          => 1,
        product_order_id     => undef,
        stillage_location_id => undef,
        cellar_reference     => 30,
    });
    ok( !defined $cm->get_column('product_order_id'), 'fixture has no product order' );
    $s->resultset('Cask')->create({
        cask_id             => 2,
        gyle_id             => 1,
        cask_management_id  => $cm->get_column('cask_management_id'),
    });

    my $p = make_planner();
    my $n;
    lives_ok { $n = $p->load_casks() } 'load_casks lives without a product order';
    is( $n, 5, 'physical cask is included in loaded casks' );

    my ($entry) = grep {
        $_->cask_management->get_column('cask_management_id') == 6
    } @{ $p->_cask_entries };
    ok( defined $entry, 'cask-management row is loaded via its physical cask' );
    if ($entry) {
        is( $entry->product_group_id, 1, 'product is resolved through the gyle festival product' );
        is( $entry->beer_name, 'TestBeer', 'beer name is resolved from the product' );
        is( $entry->brewery_name, 'TestBrewer', 'brewery is resolved from the product' );
    }

    $s->resultset('Cask')->find(2)->delete;
    $cm->delete;
};

# ── initialise test ───────────────────────────────────────────────────────────

subtest 'deck probabilities prioritize the last casks across beers' => sub {
    my $probabilities = BeerFestDB::StillagePlanner::_deck_cask_probabilities(
        0.75, 6, [ 3, 2, 1 ]
    );

    is_deeply(
        $probabilities,
        [ [ 0, 0.75, 1 ], [ 0.75, 1 ], [ 1 ] ],
        'last casks are selected before penultimate casks',
    );
    my $expected_deck_casks = 0;
    $expected_deck_casks += $_ for map { @$_ } @$probabilities;
    cmp_ok(
        abs( $expected_deck_casks - 4.5 ), '<', 1e-9,
        'expected deck placements match the estimated over-capacity',
    );
};

subtest 'deck safety buffer adds the configured number of casks' => sub {
    my $p = make_planner(
        config => BeerFestDB::StillagePlanner::Config->new(
            config_file => 't/data/stillage_plan_buffer_test.yml',
        ),
    );
    is( $p->config->deck_safety_buffer, 0.25,
        'configured deck safety buffer is available' );
    $p->load_casks();
    $p->build_slots();
    lives_ok { $p->initialise() } 'initialise applies deck safety buffer';

    my @deck = grep {
        $_ == BeerFestDB::StillagePlanner::DECK_IDX
    } @{ $p->_assignment };
    is( scalar @deck, 1, '25% buffer decks one of four casks' );
};

subtest 'initialise builds a valid assignment' => sub {
    my $p = make_planner();
    $p->load_casks();
    $p->build_slots();
    lives_ok { $p->initialise() } 'initialise lives';

    my $assign = $p->_assignment;
    my $casks  = $p->_cask_entries;
    is( scalar @$assign, scalar @$casks, 'assignment length matches cask count' );

    # All assignments must be DECK_IDX(-1) or a valid group index
    my $n_groups = scalar @{ $p->_slot_groups };
    for my $ci ( 0 .. $#$assign ) {
        ok( $assign->[$ci] == BeerFestDB::StillagePlanner::DECK_IDX
                || ( $assign->[$ci] >= 0 && $assign->[$ci] < $n_groups ),
            "assignment[$ci] is valid (got $assign->[$ci])" );
    }

    # Used widths must be non-negative and <= group width
    my $used_w = $p->_used_width;
    my $groups = $p->_slot_groups;
    for my $gi ( 0 .. $#$groups ) {
        cmp_ok( $used_w->[$gi], '>=', 0,
            "used_w[$gi] >= 0" );
        cmp_ok( $used_w->[$gi], '<=', $groups->[$gi]->width + 1e-9,
            "used_w[$gi] <= group width" );
    }
};

subtest 'initialise cycles positions within each level and bay' => sub {
    my $p = make_planner();
    $p->load_casks();
    $p->build_slots();

    my $stillage = $p->_slot_groups->[0]->stillage_location;
    my $top_front = $s->resultset('BayPosition')->find(1);
    my $top_back  = $s->resultset('BayPosition')->search(
        { description => 'Top Back' }
    )->first;
    ok( $top_back, 'Top Back bay position exists in the test database' );
    my @groups;
    for my $bay_number ( 1, 2 ) {
        for my $position ( $top_front, $top_back ) {
            push @groups, BeerFestDB::StillagePlanner::SlotGroup->new(
                stillage_location => $stillage,
                bay_number        => $bay_number,
                bay_position      => $position,
                width             => 0.5,
                margin            => $p->config->margin,
            );
        }
    }
    $p->_slot_groups( \@groups );

    lives_ok { $p->initialise() } 'initialise distributes casks across position groups';
    is_deeply(
        $p->_assignment,
        [ 0, 1, 2, 3 ],
        'fills Top Front and Top Back in bay 1 before moving to bay 2',
    );
};

subtest 'initialise fills each bay across levels before moving to the next bay' => sub {
    my $p = make_planner();
    $p->load_casks();
    $p->build_slots();

    my $stillage = $p->_slot_groups->[0]->stillage_location;
    my $top_front = $s->resultset('BayPosition')->find(1);
    my $bottom_front = $s->resultset('BayPosition')->find(6);
    my @groups;
    for my $position ( $top_front, $bottom_front ) {
        for my $bay_number ( 1, 2 ) {
            push @groups, BeerFestDB::StillagePlanner::SlotGroup->new(
                stillage_location => $stillage,
                bay_number        => $bay_number,
                bay_position      => $position,
                width             => 0.5,
                margin            => $p->config->margin,
            );
        }
    }
    $p->_slot_groups( \@groups );

    lives_ok { $p->initialise() } 'initialise fills bays across levels';
    is_deeply(
        $p->_assignment,
        [ 0, 2, 1, 3 ],
        'fills Top and Bottom in bay 1 before moving to bay 2',
    );
};

# ── initialise: no split beers test ───────────────────────────────────────────

subtest 'initialise never splits a beer across two stillage locations' => sub {
    my $p = BeerFestDB::StillagePlanner->new(
        database => $s,
        festival => $s->resultset('Festival')->find(1),
        config   => BeerFestDB::StillagePlanner::Config->new(
            config_file => 't/data/stillage_plan_split_test.yml',
        ),
    );
    $p->load_casks();    # cm2/3 AardvarkBrew Amber, cm4/5 ZymurgyZone Zenith
    $p->build_slots();   # each of the two stillages holds exactly 1 firkin
    lives_ok { $p->initialise() } 'initialise lives with narrow single-cask bays';

    my $casks  = $p->_cask_entries;
    my $groups = $p->_slot_groups;
    my $assign = $p->_assignment;

    my %stillages_by_product;
    for my $ci ( 0 .. $#$casks ) {
        my $gi = $assign->[$ci];
        next if $gi == BeerFestDB::StillagePlanner::DECK_IDX;
        my $sl_id = $groups->[$gi]->stillage_location->get_column('stillage_location_id');
        $stillages_by_product{ $casks->[$ci]->product_group_id }{$sl_id} = 1;
    }

    for my $prod_id ( keys %stillages_by_product ) {
        is( scalar( keys %{ $stillages_by_product{$prod_id} } ), 1,
            "product $prod_id is placed on a single stillage location" );
    }

    # With only one cask's worth of room per stillage, at least one cask
    # of each two-cask beer must have overflowed to the deck rather than
    # being placed on the other stillage.
    my @deck = grep { $assign->[$_] == BeerFestDB::StillagePlanner::DECK_IDX } 0 .. $#$casks;
    cmp_ok( scalar(@deck), '>=', 2, 'at least one cask per beer overflowed to the deck' );
};

# ── initialise: deck reserve test ─────────────────────────────────────────────

subtest 'initialise reserves deck space per slot group when configured' => sub {
    my $p = BeerFestDB::StillagePlanner->new(
        database => $s,
        festival => $s->resultset('Festival')->find(1),
        config   => BeerFestDB::StillagePlanner::Config->new(
            config_file => 't/data/stillage_plan_reserve_test.yml',
        ),
    );
    $p->load_casks();    # 4 unassigned casks, ample capacity for all of them
    $p->build_slots();   # single slot group
    lives_ok { $p->initialise() } 'initialise lives with initial_deck_reserve set';

    my $casks  = $p->_cask_entries;
    my $assign = $p->_assignment;

    my @deck = grep { $assign->[$_] == BeerFestDB::StillagePlanner::DECK_IDX } 0 .. $#$casks;
    is( scalar(@deck), 1,
        'exactly initial_deck_reserve (1) cask evicted to the deck despite ample capacity' );
};

# ── render test ───────────────────────────────────────────────────────────────

subtest 'render returns a non-empty string' => sub {
    my $p = make_planner();
    $p->load_casks();
    $p->build_slots();
    $p->initialise();

    my $out;
    lives_ok { $out = $p->render() } 'render lives';
    ok( defined $out && length($out) > 0, 'render returns non-empty string' );
};

subtest 'render_latex groups slot columns by level' => sub {
    my $p = make_planner();
    $p->load_casks();
    $p->build_slots();

    my $stillage = $p->_slot_groups->[0]->stillage_location;
    my @groups = map {
        BeerFestDB::StillagePlanner::SlotGroup->new(
            stillage_location => $stillage,
            bay_number        => 1,
            bay_position      => $s->resultset('BayPosition')->find($_),
            width             => 0.5,
            margin            => $p->config->margin,
        );
    } ( 1, 3, 6 );    # Top Front, Top Back, Bottom Front
    $p->_slot_groups( \@groups );
    $p->initialise();

    my $out;
    lives_ok { $out = $p->render_latex() } 'render_latex lives';
    like( $out, qr/\\documentclass\[a4paper\]\{article\}/,
        'returns a standalone A4 LaTeX document' );
    like( $out, qr/\\begin\{landscape\}.*\\end\{landscape\}/s,
        'bay tables are enclosed in a landscape page' );
    like( $out, qr/\\section\*\{PlannerTestStillage -- Bay 1\}/,
        'report contains the stillage bay heading' );
    like( $out, qr/\\multicolumn\{2\}\{\|c\|\}\{\\textbf\{Top\}\}/,
        'Top slot-group columns share a level heading' );
    like( $out, qr/\\multicolumn\{1\}\{\|c\|\}\{\\textbf\{Bottom\}\}/,
        'Bottom slot-group column has its own level heading' );
    like( $out, qr/AardvarkBrew \/ Amber \(firkin\)/,
        'report includes assigned cask labels' );
    like( $out, qr/Deck \(not assigned to a slot group\)/,
        'report lists deck assignments separately' );
    like( BeerFestDB::StillagePlanner::_latex_escape('A & B_50%'),
        qr/A \\& B\\_50\\%/, 'report text escapes LaTeX special characters' );
};

subtest 'YAML plans round-trip assignments by stable IDs' => sub {
    my ( $fh, $file ) = tempfile();
    close $fh or die "Unable to close temporary plan file: $!";

    my $original = make_planner();
    $original->load_casks();
    $original->build_slots();
    $original->initialise();

    my @entries = @{ $original->_cask_entries };
    my $entry = $entries[0];
    $entries[0] = BeerFestDB::StillagePlanner::CaskEntry->new(
        cask_management   => $entry->cask_management,
        beer_name         => encode( 'UTF-8', 'Cr' . chr(0xE9) . 'me' ),
        brewery_name      => encode( 'UTF-8', 'Caf' . chr(0xE9) . ' ' . chr(0x1F37A) ),
        sort_key          => $entry->sort_key,
        cask_number       => $entry->cask_number,
        cask_count        => $entry->cask_count,
        is_sale_or_return => $entry->is_sale_or_return,
        container_type    => $entry->container_type,
        product_group_id  => $entry->product_group_id,
        cask_width        => $entry->cask_width,
    );
    $original->_cask_entries( \@entries );

    my ( %expected, %expected_comments );
    my $casks  = $original->_cask_entries;
    my $groups = $original->_slot_groups;
    my $assign = $original->_assignment;
    for my $ci ( 0 .. $#$casks ) {
        my $cm_id = $casks->[$ci]->cask_management->get_column('cask_management_id');
        my $is_deck = $assign->[$ci] == BeerFestDB::StillagePlanner::DECK_IDX;
        $expected{$cm_id} = $is_deck ? 'deck' : $groups->[ $assign->[$ci] ]->id;
        my $destination = $is_deck
            ? 'Deck (not assigned to a slot group)'
            : $groups->[ $assign->[$ci] ]->label;
        my $cask_label = $casks->[$ci]->label;
        $cask_label = decode( 'UTF-8', $cask_label, FB_CROAK )
            unless utf8::is_utf8($cask_label);
        $destination = decode( 'UTF-8', $destination, FB_CROAK )
            unless utf8::is_utf8($destination);
        $expected_comments{$cm_id} = {
            cask        => 'Cask: ' . $cask_label,
            destination => 'Destination: ' . $destination,
        };
    }

    lives_ok { $original->export_plan($file) } 'export_plan writes YAML';
    open my $plan_fh, '<', $file or die "Unable to read temporary plan file: $!";
    my $yaml_bytes = do { local $/; <$plan_fh> };
    close $plan_fh or die "Unable to close temporary plan file: $!";
    my $yaml_text = decode( 'UTF-8', $yaml_bytes, FB_CROAK );
    for my $cm_id ( keys %expected_comments ) {
        like(
            $yaml_text,
            qr/^[ \t]*# \Q$expected_comments{$cm_id}{cask}\E\n[ \t]*cask_management_id: \Q$cm_id\E$/m,
            "cask comment precedes cask_management_id $cm_id",
        );
        like(
            $yaml_text,
            qr/^[ \t]*# \Q$expected_comments{$cm_id}{destination}\E\n[ \t]*slot_group_id: \Q$expected{$cm_id}\E$/m,
            "destination comment precedes slot_group_id for cask $cm_id",
        );
    }

    my $imported = make_planner();
    $imported->load_casks();
    $imported->build_slots();
    lives_ok { $imported->import_plan($file) }
        'import_plan restores YAML assignment';

    my %actual;
    $casks  = $imported->_cask_entries;
    $groups = $imported->_slot_groups;
    $assign = $imported->_assignment;
    for my $ci ( 0 .. $#$casks ) {
        my $cm_id = $casks->[$ci]->cask_management->get_column('cask_management_id');
        $actual{$cm_id} = $assign->[$ci] == BeerFestDB::StillagePlanner::DECK_IDX
            ? 'deck'
            : $groups->[ $assign->[$ci] ]->id;
    }

    is_deeply( \%actual, \%expected, 'all cask destinations are preserved' );
    is_deeply(
        $imported->_used_width,
        $original->_used_width,
        'used slot widths are reconstructed',
    );

    unlink $file or die "Unable to remove temporary plan file '$file': $!";
};

# ── apply test ────────────────────────────────────────────────────────────────

subtest 'apply writes stillage_location_id, stillage_bay, bay_position_id' => sub {
    my $p = make_planner();
    $p->load_casks();
    $p->build_slots();
    $p->initialise();
    lives_ok { $p->apply() } 'apply lives';

    my $casks  = $p->_cask_entries;
    my $groups = $p->_slot_groups;
    my $assign = $p->_assignment;

    for my $ci ( 0 .. $#$casks ) {
        my $cm = $casks->[$ci]->cask_management;
        $cm->discard_changes;
        my $gi = $assign->[$ci];

        if ( $gi == BeerFestDB::StillagePlanner::DECK_IDX ) {
            is( $cm->cask_graveyard,       'deck', "deck cask $ci: cask_graveyard='deck'" );
            is( $cm->get_column('stillage_location_id'), undef,  "deck cask $ci: stillage_location_id is undef" );
            is( $cm->get_column('stillage_bay'),         undef,  "deck cask $ci: stillage_bay is undef" );
            is( $cm->get_column('bay_position_id'),      undef,  "deck cask $ci: bay_position_id is undef" );
        }
        else {
            my $g = $groups->[$gi];
            is( $cm->get_column('stillage_location_id'),
                $g->stillage_location->get_column('stillage_location_id'),
                "on-stillage cask $ci: correct stillage_location_id" );
            is( $cm->get_column('stillage_bay'), $g->bay_number,
                "on-stillage cask $ci: correct stillage_bay" );
            is( $cm->get_column('bay_position_id'),
                $g->bay_position->get_column('bay_position_id'),
                "on-stillage cask $ci: correct bay_position_id" );
            isnt( $cm->cask_graveyard, 'deck',
                "on-stillage cask $ci: not in graveyard" );
        }
    }

    # Verify x/y/z were NOT touched (should remain undef for our new casks)
    for my $ci ( 0 .. $#$casks ) {
        my $cm = $casks->[$ci]->cask_management;
        $cm->discard_changes;
        is( $cm->get_column('stillage_x_location'), undef,
            "cask $ci: stillage_x_location not set by apply" );
    }
};

# ── Finish ────────────────────────────────────────────────────────────────────


done_testing();
