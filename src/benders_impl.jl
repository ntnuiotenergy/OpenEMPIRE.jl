using JuMP
using Plasmo

function create_master_node_inv_per!(
    master, 
    sets, #nodes, generators, storage, technologies, etc.
    par, #model parameters
    periods, #strategic + operational time structure
    discounter, #objective discounting
)

    N = nodes(sets)
    G = generators(sets)
    S = storages(sets)
    SP = strat_periods(periods)
    HUB = collect(offshore_energy_hubs(sets))

    #INVESTMENT VARIABLES
    @variable(master, genInvCap[N, G, SP] >= 0; container = BendersIndexedVarArray)
    @variable(master, transmissionInvCap[N, N, SP] >= 0; container = BendersIndexedVarArray)
    @variable(master, offshoreConvInvCap[HUB, SP] >= 0)
    @variable(master, storPWInvCap[N, S, SP] >= 0; container = BendersIndexedVarArray)
    @variable(master, storENInvCap[N, S, SP] >= 0; container = BendersIndexedVarArray)

    #INSTALLED CAPACITY VARIABLES
    @variable(master, genInstalledCap[N, G, SP] >= 0; container = BendersIndexedVarArray)
    @variable(master, transmissionInstalledCap[N, N, SP] >= 0; container = BendersIndexedVarArray)
    @variable(master, offshoreConvInstalledCap[HUB, SP] >= 0)
    @variable(master, storPWInstalledCap[N, S, SP] >= 0; container = BendersIndexedVarArray)
    @variable(master, storENInstalledCap[N, S, SP] >= 0; container = BendersIndexedVarArray)

    for (n, g) in node_generators(sets), sp in SP
        unsafe_insertvar!(genInvCap, n, g, sp)
        unsafe_insertvar!(genInstalledCap, n, g, sp)
    end
    for (m, n) in bidir_arcs(sets), sp in SP
        unsafe_insertvar!(transmissionInvCap, m, n, sp)
        unsafe_insertvar!(transmissionInstalledCap, m, n, sp)
    end
    for (n, s) in node_storages(sets), sp in SP
        unsafe_insertvar!(storPWInvCap, n, s, sp)
        unsafe_insertvar!(storENInvCap, n, s, sp)
        unsafe_insertvar!(storPWInstalledCap, n, s, sp)
        unsafe_insertvar!(storENInstalledCap, n, s, sp)
    end

    #INVESTMENT CONSTRIAINTS
    #Constraint 2 for generators
    @constraint(
        master,
        installed_cap_gen[
            n in N,
            g in generators(sets, n),
            sp in SP,
        ],
        sum(
            genInvCap[n, g, spp]
            for spp in SP
            if duration_aggr(spp, sp, SP) <=
            gen_lifetime(par, g) - duration_strat(sp)
        )
        +
        gencap_init(par, n, g, sp)
        ==
        genInstalledCap[n, g, sp]
    )

    #Constraint 2 for transmission
    @constraint(
        master,
        trans_track_cap[
            (m, n) in bidir_arcs(sets),
            sp in SP
        ],
        sum(
            transmissionInvCap[m, n, spp]
            for spp in SP
            if duration_aggr(spp, sp, SP) <=
            trans_lifetime(par, m, n) - duration_strat(sp)
        )
        +
        trans_cap_init(par, m, n, sp)
        ==
        transmissionInstalledCap[m, n, sp]
    )

    #Constraint 2 for storage energy capacity
    @constraint(
        master,
        storage_installed_cap_en[
            n in N,
            s in storages(sets, n),
            sp in SP
        ],
        sum(
            storENInvCap[n, s, spp]
            for spp in SP
            if duration_aggr(spp, sp, SP) <=
            lifetime_storage(par, s) - duration_strat(sp)
        )
        +
        stor_cap_init_en(par, n, s, sp)
        ==
        storENInstalledCap[n, s, sp]
    )

    #Constraint 2 for storage power capacity
    @constraint(
        master,
        storage_installed_cap_pow[
            n in N,
            s in storages(sets, n),
            sp in SP
        ],
        sum(
            storPWInvCap[n, s, spp]
            for spp in SP
            if duration_aggr(spp, sp, SP) <=
            lifetime_storage(par, s) - duration_strat(sp)
        )
        +
        stor_cap_init_pow(par, n, s, sp)
        ==
        storPWInstalledCap[n, s, sp]
    )

    #Constraint 2 for offshore converter capacity
    @constraint(
        master,
        offshore_conv_track_cap[
            hub in HUB,
            sp in SP
        ],
        sum(
            offshoreConvInvCap[hub, spp]
            for spp in SP
            if duration_aggr(spp, sp, SP) <=
            DEFAULT_OFFSHORE_CONV_LIFETIME - duration_strat(sp)
        )
        ==
        offshoreConvInstalledCap[hub, sp]
    )

    #Constraint 12 for generators
    @constraint(
        master,
        max_inv_tech[
            n in N,
            tc in techs(sets),
            sp in SP,
        ],
        sum(
            genInvCap[n, g, sp]
            for g in generators_tech(sets, n, tc)
        )
        <= max_build_cap(par, n, tc, sp)
    )

    #Constraint 12 for storage power capacity
    @constraint(
        master,
        storage_max_inv_pow[
            n in N, s in storages(sets, n),
            sp in SP;
            stor_pw_max_build_cap(par, n, s, sp) !== nothing,
        ],
        storPWInvCap[n, s, sp]
        <= stor_pw_max_build_cap(par, n, s, sp)
    )

    #Constraint 12 for storage energy capacity
    @constraint(
        master,
        storage_max_inv_en[
            n in N, s in storages(sets, n),
            sp in SP;
            stor_en_max_build_cap(par, n, s, sp) !== nothing,
        ],
        storENInvCap[n, s, sp]
        <= stor_en_max_build_cap(par, n, s, sp)
    )

    # Constraint 12 for transmission
    @constraint(
        master,
        trans_max_capacity[
            (m, n) in bidir_arcs(sets),
            sp in SP;
            !isnothing(trans_max_build_cap(par, m, n, sp))
        ],
        transmissionInvCap[m, n, sp]
        <=
        trans_max_build_cap(par, m, n, sp)
    )

    #Constraint 13 for generators
    @constraint(
        master,
        max_inst_tech[
            n in N,
            tc in techs(sets),
            sp in SP,
        ],
        sum(
            genInstalledCap[n, g, sp]
            for g in generators_tech(sets, n, tc)
        )
        <= max_inst_cap(par, n, tc, sp)
    )

    #Constraint 13 for storage power capacity
    @constraint(
        master,
        storage_max_inst_pow[
            n in N,
            s in storages(sets, n),
            sp in SP;
            stor_pw_max_inst_cap(par, n, s, sp) !== nothing,
        ],
        storPWInstalledCap[n, s, sp]
        <= stor_pw_max_inst_cap(par, n, s, sp)
    )

    #Constraint 13 for storage energy capacity
    @constraint(
        master,
        storage_max_inst_en[
            n in N,
            s in storages(sets, n),
            sp in SP;
            stor_en_max_inst_cap(par, n, s, sp) !== nothing,
        ],
        storENInstalledCap[n, s, sp]
        <= stor_en_max_inst_cap(par, n, s, sp)
    )

    # Constraint 13 for transmission
    @constraint(
        master,
        trans_installed_cap[
            (m, n) in bidir_arcs(sets),
            sp in SP;
            !isnothing(trans_max_inst_cap(par, m, n, sp))
        ],
        transmissionInstalledCap[m, n, sp]
        <=
        trans_max_inst_cap(par, m, n, sp)
    )
    
    #Constraint 14
    @constraint(
        master,
        storage_power_energy_relation[
            n in N,
            s in storages(sets, n),
            sp in SP;
            s in dependent_storages(sets)
        ],
        master[:storPWInstalledCap][n, s, sp]
        ==
        power_to_energy(par, s) *
        master[:storENInstalledCap][n, s, sp]
    )

    # Offshore wind-farm transmission capacity constraint
    @constraint(
        master,
        wind_farm_transmission_cap[
            (m, n) in arcs(sets),
            sp in SP;
            !isnothing(_offshore_endpoint(sets, m, n))
        ],
        master[:transmissionInstalledCap][
            _canonical_arc(m, n)...,
            sp
        ]
        <=
        sum(
            master[:genInstalledCap][
                _offshore_endpoint(sets, m, n),
                g,
                sp
            ]
            for g in generators(
                sets,
                _offshore_endpoint(sets, m, n)
            );
            init = 0
        )
    )

    @objective(
        master,
        Min,
        sum(
            objective_weight(sp, discounter) *
            (
                sum(
                    gen_invest_cost(par, g, sp) *
                    genInvCap[n, g, sp]
                    for n in N
                    for g in generators(sets, n)
                )
                +
                sum(
                    stor_pw_invest_cost(par, s, sp) *
                    storPWInvCap[n, s, sp]
                    +
                    stor_en_invest_cost(par, s, sp) *
                    storENInvCap[n, s, sp]
                    for n in N
                    for s in storages(sets, n)
                )
                +
                sum(
                    trans_invest_cost(par, m, n, sp) *
                    transmissionInvCap[m, n, sp]
                    for (m, n) in bidir_arcs(sets);
                    init = 0.0
                )
                +
                sum(
                    offshore_conv_invest_cost(par, sp) *
                    master[:offshoreConvInvCap][hub, sp]
                    for hub in HUB;
                    init = 0.0
                )
            )
            for sp in SP
        )
        #+
        #@sum(θ[sp] for sp in SP)
    )
end

function create_subproblem_node!(
    node,
    sets,
    par,
    periods,
    sp,
    discounter,
)

    N = nodes(sets)
    G = generators(sets)
    S = storages(sets)
    HUB = collect(offshore_energy_hubs(sets))
    representative_periods = repr_periods(sp)
    scenario_sets = [opscenarios(rp) for rp in representative_periods]
    sp_withprev = withprev(sp)

    #OPERATIONAL VARIABLES
    @variable(node, genOperational[N, G, t in sp] >= 0; container = BendersIndexedVarArray)
    @variable(node, transmissionOperational[N, N, t in sp] >= 0; container = BendersIndexedVarArray)
    @variable(node, storCharge[N, S, t in sp] >= 0; container = BendersIndexedVarArray)
    @variable(node, storDischarge[N, S, t in sp] >= 0; container = BendersIndexedVarArray)
    @variable(node, storOperational[N, S, t in sp] >= 0; container = BendersIndexedVarArray)
    @variable(node, loadShed[N, t in sp] >= 0)

    for (n, g) in node_generators(sets), t in sp
        unsafe_insertvar!(genOperational, n, g, t)
    end
    for (m, n) in arcs(sets), t in sp
        unsafe_insertvar!(transmissionOperational, m, n, t)
    end
    for (n, s) in node_storages(sets), t in sp
        unsafe_insertvar!(storCharge, n, s, t)
        unsafe_insertvar!(storDischarge, n, s, t)
        unsafe_insertvar!(storOperational, n, s, t)
    end

    #EMISSIONS
    @variable(node, emissions[N, sc in 1:_opscenario_count(sp)] >= 0)

    #CONSTRAINTS
    #Constraint 1 flow balance
    @constraint(
        node,
        flow_balance[
            n in N,
            t in sp
        ],
        sum(
            node[:genOperational][n, g, t]
            for g in generators(sets, n)
        )
        +
        sum(
            discharge_eff(par, s) * node[:storDischarge][n, s, t]
            -
            node[:storCharge][n, s, t]
            for s in storages(sets, n)
        )
        +
        # incoming transmission
        sum(
            line_eff(par, m, n) *
            node[:transmissionOperational][m, n, t]
            for m in incoming_arcs(sets, n)
        )
        -
        # outgoing transmission
        sum(
            node[:transmissionOperational][n, m, t]
            for m in outgoing_arcs(sets, n)
        )
        +
        node[:loadShed][n, t]
        ==
        load(par, n, t)
    )

    #Constraint 9
    @constraint(
        node,
        gen_hydro_limit[
            n in N,
            g in generators(sets, n),
            sc in opscenarios(sp);
            is_reg_hydro(sets, g)
        ],
        sum(
            node[:genOperational][n, g, t]
            for t in sc
        )
        <=
        max_hydro_gen(par, n, sc)
    )

    #Constraint 10
    #=@constraint(
        node,
        gen_hydro_node_limit[
            n in N;
            !isnothing(max_hydro_node(par, n))
        ],
        sum(
            multiple_strat(sp, t) *
            probability(t) *
            node[:genOperational][n, g, t]
            for g in generators(sets, n)
            if is_hydro(sets, g)
            for t in sp
        )
        <=
        max_hydro_node(par, n)
    )=#

    # Constraint 10: Hydropower limit per node, strategic period, and operational scenario
    @constraint(
        node,
        gen_hydro_node_limit[
            n in N,
            sc in 1:_opscenario_count(sp);
            !isnothing(max_hydro_node(par, n))
        ],
        sum(
            multiple_strat(sp, t) *
            node[:genOperational][n, g, t]
            for g in generators(sets, n)
            if is_hydro(sets, g)
            for scenarios in scenario_sets
            for (scenario_index, scenario) in enumerate(scenarios)
            if scenario_index == sc
            for t in scenario
        )
        <= max_hydro_node(par, n)
    )

    # Biomass availability constraint
    if par.availableBioEnergy !== nothing
        @constraint(
            node,
            max_bio_availability[
                sc in 1:_opscenario_count(sp)
            ],
            sum(
                multiple_strat(sp, t) *
                (occursin("cofiring", lowercase(g)) ? 0.1 : 1.0) *
                node[:genOperational][n, g, t] *
                3.6 / par.genEfficiency[g][sp]
                for n in N
                for g in generators(sets, n)
                if occursin("bio", lowercase(g))
                for scenarios in scenario_sets
                for (scenario_index, scenario) in enumerate(scenarios)
                if scenario_index == sc
                for t in scenario;
                init = 0.0
            ) <= available_bioenergy(par, sp)
        )
    end

    # Biomethane availability constraint
    if !isempty(par.genMaxBiomethaneAvailability)
        @constraint(
            node,
            gen_fuel_use_limit[
                n in N,
                sc in 1:_opscenario_count(sp)
            ],
            sum(
                multiple_strat(sp, t) *
                node[:genOperational][n, g, t] *
                3.6 / par.genEfficiency[g][sp]
                for g in generators(sets, n)
                if occursin("biomethane", lowercase(g))
                for scenarios in scenario_sets
                for (scenario_index, scenario) in enumerate(scenarios)
                if scenario_index == sc
                for t in scenario;
                init = 0.0
            ) <= 1e3 * max_biomethane_availability(par, n, sp)
        )
    end

    # Emissions
    if par.CO2cap !== nothing

        @constraint(
            node,
            node_emission[
                n in N,
                sc in 1:_opscenario_count(sp)
            ],
            node[:emissions][n, sc] ==
                sum(
                    multiple_strat(sp, t) *
                    co2_content(par, g) *
                    (3.6 / par.genEfficiency[g][sp]) *
                    node[:genOperational][n, g, t]
                    for g in generators(sets, n)
                    for scenarios in scenario_sets
                    for (scenario_index, scenario) in enumerate(scenarios)
                    if scenario_index == sc
                    for t in scenario;
                    init = 0.0
                )
        )

        @constraint(
            node,
            emission_cap[
                sc in 1:_opscenario_count(sp);
                co2_cap(par, sp) !== nothing
            ],
            sum(
                node[:emissions][n, sc]
                for n in N;
                init = 0.0
            ) <= 1e6 * co2_cap(par, sp)
        )
    end

    #Filtered constraint 3 - Not linking
    @constraint(
        node,
        [
            n in nodes(sets),
            g in generators(sets, n),
            t in sp;
            gencap_avail(par, n, g, t) == 0
        ],
        node[:genOperational][n, g, t] <= 0
    )

    #Filtered constraint 5 - Not linking
    @constraint(
        node,
        [
            n in N,
            s in storages(sets, n),
            (prev, t) in sp_withprev;
            !isnothing(prev)
        ],
        bleed_eff(par, s) *
        node[:storOperational][n, s, prev]
        +
        charge_eff(par, s) *
        node[:storCharge][n, s, t]
        -
        node[:storDischarge][n, s, t]
        ==
        node[:storOperational][n, s, t]
    )

    #Constraint 4 for when rampup_cap is 0
    @constraint(
        node,
        [
            n in nodes(sets),
            g in generators(sets, n),
            (prev, t) in sp_withprev;
            !isnothing(prev) &&
            is_thermal(sets, g) &&
            rampup_cap(par, g) == 0
        ],
        node[:genOperational][n, g, t]
        <=
        node[:genOperational][n, g, prev]
    )

    #OBJECTIVE FUNCTION
    @objective(
        node,
        Min,
        sum(
            objective_weight(t, discounter; type = "avg_year") *
            (
                sum(
                    lost_load_cost(par, n, t) *
                    node[:loadShed][n, t]
                    for n in N
                )
                +
                sum(
                    gen_marginal_cost(par, g, t) *
                    node[:genOperational][n, g, t]
                    for n in N
                    for g in generators(sets, n)
                )
            )
            for t in sp
        ) 
    )

end

function create_subproblem_node!(node, sp, cache::BendersSubproblemCache)
    return create_subproblem_node!(
        node,
        cache.sets,
        cache.params[sp],
        nothing,
        sp,
        cache.discounter,
    )
end

function create_linking_constraints_inv_per!(
    graph,
    master,
    node,
    par,
    sp,
    linking_data,
)

    N = linking_data.node_ids
    generators_by_node = linking_data.generators_by_node
    rampup_generators_by_node = linking_data.rampup_generators_by_node
    rampup_cap_by_generator = linking_data.rampup_cap_by_generator
    storages_by_node = linking_data.storages_by_node
    storage_initial_by_id = linking_data.storage_initial_by_id
    charge_efficiency_by_id = linking_data.charge_efficiency_by_id
    storage_disc_to_charge_ratio_by_id =
        linking_data.storage_disc_to_charge_ratio_by_id
    HUB = linking_data.hubs

    #Filtered constraint 3
    @linkconstraint(
        graph,
        [
            n in N,
            g in generators_by_node[n],
            t in sp;
            gencap_avail(par, n, g, t) > 0
        ],
        node[:genOperational][n, g, t]
        <=
        gencap_avail(par, n, g, t) *
        master[:genInstalledCap][n, g, sp]
    )


    #Constraint 4 (filtered for only existing rampup capacities)
    @linkconstraint(
        graph,
        [
            n in N,
            g in rampup_generators_by_node[n],
            (prev, t) in withprev(sp);
            !isnothing(prev)
        ],
        node[:genOperational][n, g, t]
        <=
        node[:genOperational][n, g, prev]
        +
        rampup_cap_by_generator[g] *
        master[:genInstalledCap][n, g, sp]
    )

    #constraint 5 --> linking constraint version
    @linkconstraint(
        graph,
        [
            n in N,
            s in storages_by_node[n],
            (prev, t) in withprev(sp);
            isnothing(prev)
        ],
        storage_initial_by_id[s] *
        master[:storENInstalledCap][n, s, sp]
        +
        charge_efficiency_by_id[s] *
        node[:storCharge][n, s, t]
        -
        node[:storDischarge][n, s, t]
        ==
        node[:storOperational][n, s, t]
    )

    #Constraint 6
    @linkconstraint(
        graph,
        [
            n in N,
            s in storages_by_node[n],
            t in sp
        ],
        node[:storOperational][n, s, t]
        <=
        master[:storENInstalledCap][n, s, sp]
    )

    
    #Constraint 7
    @linkconstraint(
        graph,
        [
            n in N,
            s in storages_by_node[n],
            t in sp
        ],
        node[:storCharge][n, s, t]
        <=
        master[:storPWInstalledCap][n, s, sp]
    )

    #Constraint 8
    @linkconstraint(
        graph,
        [
            n in N,
            s in storages_by_node[n],
            t in sp
        ],
        node[:storDischarge][n, s, t]
        <=
        storage_disc_to_charge_ratio_by_id[s] *
        master[:storPWInstalledCap][n, s, sp]
    )

    #Constraint 11
    @linkconstraint(
        graph,
        [
            (m, n) in linking_data.directional_arcs,
            t in sp
        ],
        node[:transmissionOperational][m, n, t]
        <=
        master[:transmissionInstalledCap][
            linking_data.master_capacity_arc_by_direction[(m, n)]...,
            sp,
        ]
    )

    #storage cyclic condition
    @linkconstraint(
        graph,
        [
            n in N,
            s in storages_by_node[n],
            sc in opscenarios(sp)
        ],
        node[:storOperational][n, s, last(sc)]
        ==
        storage_initial_by_id[s] *
        master[:storENInstalledCap][n, s, sp]
    )

    # Offshore hub: incoming transmission
    @linkconstraint(
        graph,
        [
            hub in HUB,
            t in sp
        ],
        sum(
            node[:transmissionOperational][m, hub, t]
            for m in linking_data.incoming_by_hub[hub]
        )
        <=
        master[:offshoreConvInstalledCap][hub, sp]
    )

    # Offshore hub: outgoing transmission
    @linkconstraint(
        graph,
        [
            hub in HUB,
            t in sp
        ],
        sum(
            node[:transmissionOperational][hub, n, t]
            for n in linking_data.outgoing_by_hub[hub]
        )
        <=
        master[:offshoreConvInstalledCap][hub, sp]
    )

end

function create_benders_graph_inv_per(sets, par, periods, discounter)

    #Overall graph
    graph = OptiGraph() #creates the empty graph

    SP = strat_periods(periods)

    #MASTER PROBLEM 
    master_graph = OptiGraph()
    master = add_node(master_graph)
    set_name(master, :master)

    create_master_node_inv_per!(
        master,
        sets,
        par,
        periods,
        discounter,
    )

    add_subgraph!(graph, master_graph)
    set_to_node_objectives(master_graph)

    linking_data = _benders_linking_data(sets, par)

    #SUBPROBLEMS
    subproblem_graphs = Dict()
    subproblem_nodes = Dict() #Save nodes so that function can return them 

    for sp in SP
        sp_graph = OptiGraph()
        node = add_node(sp_graph)
        set_name(node, :subproblem)

        subproblem_graphs[sp] = sp_graph
        subproblem_nodes[sp] = node

        create_subproblem_node!(
            node,
            sets,
            par,
            periods,
            sp,
            discounter,
        )

        add_subgraph!(graph, sp_graph)
        set_to_node_objectives(sp_graph)

        create_linking_constraints_inv_per!(
            graph,
            master,
            node,
            par,
            sp,
            linking_data,
        )
    end
    return graph, master_graph, master, subproblem_graphs, subproblem_nodes
end

function create_distributed_benders_graph_inv_per(
    sets,
    par,
    periods,
    discounter,
    worker_ids,
    main_worker,
)

    # Overall graph lives on the main process
    graph = RemoteOptiGraph(
        name = :overall,
        worker = main_worker,
    )

    SP = strat_periods(periods)

    # =====================================================
    # MASTER
    # =====================================================

    linking_data = _benders_linking_data(sets, par)

    # =====================================================
    # INVESTMENT-PERIOD SUBPROBLEMS
    # =====================================================

    subproblem_graphs = Dict()
    subproblem_nodes = Dict()

    # Build at most one subproblem at a time per worker. Plasmo's remote
    # operations are synchronous at the call site, so one async task per
    # worker allows independent workers to build concurrently without
    # concurrently mutating the shared graph on the main worker.
    built_subproblems = Vector{Any}(undef, length(SP))

    worker_subproblems = Dict(
        worker_id => [
            sp for (sp_index, sp) in enumerate(SP)
            if mod1(sp_index, length(worker_ids)) == findfirst(==(worker_id), worker_ids)
        ]
        for worker_id in worker_ids
    )

    active_worker_ids = [
        worker_id for worker_id in worker_ids
        if !isempty(worker_subproblems[worker_id])
    ]
    worker_cache_start = time()
    _benders_initialization_log("investment_worker_cache_setup", "start")
    shared_subproblem_sets = _benders_make_sets(sets)
    worker_caches = Dict(
        worker_id => _benders_make_inv_period_cache(
            sets,
            par,
            discounter,
            worker_subproblems[worker_id],
            subproblem_sets = shared_subproblem_sets,
        )
        for worker_id in active_worker_ids
    )
    empty!(worker_subproblems)
    _benders_initialization_log(
        "investment_worker_cache_setup",
        "complete";
        elapsed_seconds = time() - worker_cache_start,
        detail = "workers=$(length(active_worker_ids))",
    )

    master_build_task = @async begin
        master_build_start = time()
        _benders_initialization_log("investment_master_build", "start")
        master_graph = RemoteOptiGraph(
            name = :master,
            worker = main_worker,
        )
        master = add_node(master_graph)
        set_name(master, :master)
        create_master_node_inv_per!(
            master,
            sets,
            par,
            periods,
            discounter,
        )
        set_to_node_objectives(master_graph)
        _benders_initialization_log(
            "investment_master_build",
            "complete";
            elapsed_seconds = time() - master_build_start,
        )
        return master_graph, master
    end

    @sync begin
        for worker_id in active_worker_ids
            @async begin
                worker_build_start = time()
                worker_subproblem_count = count(
                    sp_index -> worker_ids[mod1(sp_index, length(worker_ids))] == worker_id,
                    eachindex(SP),
                )
                _benders_initialization_log(
                    "investment_subproblem_build",
                    "start";
                    worker_id,
                    detail = "subproblems=$worker_subproblem_count",
                )
                for (sp_index, sp) in enumerate(SP)
                    worker_ids[mod1(sp_index, length(worker_ids))] == worker_id ||
                        continue

                    subproblem_build_start = time()
                    subproblem_id = "sp$(sp_index)"
                    _benders_initialization_log(
                        "investment_subproblem_build",
                        "subproblem_start";
                        worker_id,
                        subproblem = subproblem_id,
                    )
                    println(
                        "Creating subproblem for strategic period ",
                        sp_index,
                        " (", sp, ") on worker ",
                        worker_id,
                    )

                    sp_graph = RemoteOptiGraph(
                        name = Symbol("subproblem_graph_$(sp_index)"),
                        worker = worker_id,
                    )

                    node = add_node(sp_graph)
                    set_name(node, :subproblem)

                    create_subproblem_node!(
                        node,
                        sp,
                        worker_caches[worker_id],
                    )

                    built_subproblems[sp_index] = (sp, sp_graph, node)
                    _benders_initialization_log(
                        "investment_subproblem_build",
                        "subproblem_complete";
                        worker_id,
                        subproblem = subproblem_id,
                        elapsed_seconds = time() - subproblem_build_start,
                    )
                end
                _benders_initialization_log(
                    "investment_subproblem_build",
                    "complete";
                    worker_id,
                    elapsed_seconds = time() - worker_build_start,
                )
            end
        end
    end

    master_graph, master = fetch(master_build_task)

    # The overall graph and its linking constraints are owned by the main
    # worker, so assemble them only after all independent builds complete.
    graph_assembly_start = time()
    _benders_initialization_log(
        "investment_graph_assembly",
        "start";
        detail = "subproblems=$(length(built_subproblems))",
    )
    add_subgraph(graph, master_graph)
    for (sp, sp_graph, node) in built_subproblems
        subproblem_id = string(sp)
        attachment_start = time()
        _benders_initialization_log(
            "investment_graph_attachment",
            "start";
            subproblem = subproblem_id,
        )
        add_subgraph(graph, sp_graph)
        set_to_node_objectives(sp_graph)
        _benders_initialization_log(
            "investment_graph_attachment",
            "complete";
            subproblem = subproblem_id,
            elapsed_seconds = time() - attachment_start,
        )

        linking_start = time()
        _benders_initialization_log(
            "investment_link_constraints",
            "start";
            subproblem = subproblem_id,
        )
        create_linking_constraints_inv_per!(
            graph,
            master,
            node,
            par,
            sp,
            linking_data,
        )
        _benders_initialization_log(
            "investment_link_constraints",
            "complete";
            subproblem = subproblem_id,
            elapsed_seconds = time() - linking_start,
        )

        subproblem_graphs[sp] = sp_graph
        subproblem_nodes[sp] = node
    end
    _benders_initialization_log(
        "investment_graph_assembly",
        "complete";
        elapsed_seconds = time() - graph_assembly_start,
    )
    empty!(built_subproblems)
    empty!(worker_caches)

    return (
        graph,
        master_graph,
        master,
        subproblem_graphs,
        subproblem_nodes,
    )
end
