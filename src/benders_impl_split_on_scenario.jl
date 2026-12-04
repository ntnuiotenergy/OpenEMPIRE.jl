using JuMP
using Plasmo

function create_master_node_scenario!(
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
    )
end

function create_scenario_node!(
    node,
    sets,
    par,
    periods,
    sp,
    scenario_periods,
    discounter,
)

    N = nodes(sets)
    G = generators(sets)
    S = storages(sets)

    num_rp = length(scenario_periods)
    scenario_hours = unique([
        t for scenario in scenario_periods for t in scenario
    ])
    scenario_withprev = [
        withprev(scenario_periods[rp])
        for rp in 1:num_rp
    ]

    # =====================================================
    # OPERATIONAL VARIABLES
    # =====================================================

    @variable(
        node,
        genOperational[
            n in N,
            g in G,
            rp in 1:num_rp,
            t in scenario_hours
        ] >= 0;
        container = BendersIndexedVarArray
    )

    @variable(
        node,
        transmissionOperational[
            n in N,
            m in N,
            rp in 1:num_rp,
            t in scenario_hours
        ] >= 0;
        container = BendersIndexedVarArray
    )

    @variable(
        node,
        storCharge[
            n in N,
            s in S,
            rp in 1:num_rp,
            t in scenario_hours
        ] >= 0;
        container = BendersIndexedVarArray
    )

    @variable(
        node,
        storDischarge[
            n in N,
            s in S,
            rp in 1:num_rp,
            t in scenario_hours
        ] >= 0;
        container = BendersIndexedVarArray
    )

    @variable(
        node,
        storOperational[
            n in N,
            s in S,
            rp in 1:num_rp,
            t in scenario_hours
        ] >= 0;
        container = BendersIndexedVarArray
    )

    @variable(
        node,
        loadShed[
            n in N,
            rp in 1:num_rp,
            t in scenario_periods[rp]
        ] >= 0
    )

    @variable(
    node,
    nodeEmission[n in N]
)

    for (n, g) in node_generators(sets), rp in 1:num_rp, t in scenario_periods[rp]
        unsafe_insertvar!(genOperational, n, g, rp, t)
    end
    for (m, n) in arcs(sets), rp in 1:num_rp, t in scenario_periods[rp]
        unsafe_insertvar!(transmissionOperational, m, n, rp, t)
    end
    for (n, s) in node_storages(sets), rp in 1:num_rp, t in scenario_periods[rp]
        unsafe_insertvar!(storCharge, n, s, rp, t)
        unsafe_insertvar!(storDischarge, n, s, rp, t)
        unsafe_insertvar!(storOperational, n, s, rp, t)
    end

    # =====================================================
    # CONSTRAINT 1: FLOW BALANCE
    # =====================================================

    @constraint(
        node,
        flow_balance[
            n in N,
            rp in 1:num_rp,
            t in scenario_periods[rp]
        ],
        sum(
            node[:genOperational][n, g, rp, t]
            for g in generators(sets, n)
        )
        +
        sum(
            discharge_eff(par, s) *
            node[:storDischarge][n, s, rp, t]
            -
            node[:storCharge][n, s, rp, t]
            for s in storages(sets, n)
        )
        +
        sum(
            line_eff(par, m, n) *
            node[:transmissionOperational][m, n, rp, t]
            for m in incoming_arcs(sets, n)
        )
        -
        sum(
            node[:transmissionOperational][n, m, rp, t]
            for m in outgoing_arcs(sets, n)
        )
        +
        node[:loadShed][n, rp, t]
        ==
        load(par, n, t)
    )


    # =====================================================
    # CONSTRAINT 9: HYDRO LIMIT
    # =====================================================

    @constraint(
        node,
        gen_hydro_limit[
            n in N,
            g in generators(sets, n),
            rp in 1:num_rp;
            is_reg_hydro(sets, g)
        ],
        sum(
            node[:genOperational][n, g, rp, t]
            for t in scenario_periods[rp]
        )
        <=
        max_hydro_gen(
            par,
            n,
            scenario_periods[rp]
        )
    )


    # =====================================================
    # CONSTRAINT 3: GENERATOR AVAILABILITY
    # =====================================================

    @constraint(
        node,
        generator_availability[
            n in N,
            g in generators(sets, n),
            rp in 1:num_rp,
            t in scenario_periods[rp];
            gencap_avail(par, n, g, t) == 0
        ],
        node[:genOperational][n, g, rp, t] <= 0
    )


    # =====================================================
    # CONSTRAINT 5: STORAGE BALANCE
    #
    # IMPORTANT:
    # withprev() is applied separately to each RP.
    # =====================================================

    @constraint(
        node,
        storage_balance[
            n in N,
            s in storages(sets, n),
            rp in 1:num_rp,
            (prev, t) in scenario_withprev[rp];
            !isnothing(prev)
        ],
        bleed_eff(par, s) *
        node[:storOperational][n, s, rp, prev]
        +
        charge_eff(par, s) *
        node[:storCharge][n, s, rp, t]
        -
        node[:storDischarge][n, s, rp, t]
        ==
        node[:storOperational][n, s, rp, t]
    )


    # =====================================================
    # CONSTRAINT 4: RAMP-UP = 0
    # =====================================================

    @constraint(
        node,
        ramp_up_zero[
            n in N,
            g in generators(sets, n),
            rp in 1:num_rp,
            (prev, t) in scenario_withprev[rp];
            !isnothing(prev) &&
            is_thermal(sets, g) &&
            rampup_cap(par, g) == 0
        ],
        node[:genOperational][n, g, rp, t]
        <=
        node[:genOperational][n, g, rp, prev]
    )

    # Bioenergy availability
    if par.availableBioEnergy !== nothing
        @constraint(
            node,
            max_bio_availability,
            sum(
                multiple_strat(sp, t) *
                (occursin("cofiring", lowercase(g)) ? 0.1 : 1.0) *
                node[:genOperational][n, g, rp, t] *
                3.6 / par.genEfficiency[g][sp]
                for n in N
                for g in generators(sets, n)
                if occursin("bio", lowercase(g))
                for rp in 1:num_rp
                for t in scenario_periods[rp]
            ) <= available_bioenergy(par, sp)
        )
    end

    # Biomethane fuel limit
    if !isempty(par.genMaxBiomethaneAvailability)
        @constraint(
            node,
            gen_fuel_use_limit[
                n in N
            ],
            sum(
                multiple_strat(sp, t) *
                node[:genOperational][n, g, rp, t] *
                3.6 / par.genEfficiency[g][sp]
                for g in generators(sets, n)
                if occursin("biomethane", lowercase(g))
                for rp in 1:num_rp
                for t in scenario_periods[rp]
            ) <= 1e3 * max_biomethane_availability(par, n, sp)
        )
    end

    # CO2 emissions
    if par.CO2cap !== nothing
        @variable(node, nodeEmission[n in N])

        @constraint(
            node,
            node_emission[n in N],
            node[:nodeEmission][n] ==
                sum(
                    multiple_strat(sp, t) *
                    co2_content(par, g) *
                    (3.6 / par.genEfficiency[g][sp]) *
                    node[:genOperational][n, g, rp, t]
                    for g in generators(sets, n)
                    for rp in 1:num_rp
                    for t in scenario_periods[rp]
                )
        )

        @constraint(
            node,
            emission_cap,
            sum(
                node[:nodeEmission][n]
                for n in N
            ) <= 1e6 * co2_cap(par, sp)
        )
    end

    # Hydro node limit (constraint 10) --> Reformulated from the original to allow for decomposition of the problem into scenarios
    @constraint(
        node,
        gen_hydro_node_limit[
            n in N;
            !isnothing(max_hydro_node(par, n))
        ],
        sum(
            multiple_strat(sp, t) *
            node[:genOperational][n, g, rp, t]
            for g in generators(sets, n)
            if is_hydro(sets, g)
            for rp in 1:num_rp
            for t in scenario_periods[rp]
        ) <= max_hydro_node(par, n)
    )


    # =====================================================
    # OBJECTIVE
    # =====================================================

    @objective(
        node,
        Min,
        sum(
            objective_weight(
                t,
                discounter;
                type = "avg_year"
            )
            *
            (
                sum(
                    lost_load_cost(par, n, t) *
                    node[:loadShed][n, rp, t]
                    for n in N
                )
                +
                sum(
                    gen_marginal_cost(par, g, t) *
                    node[:genOperational][n, g, rp, t]
                    for n in N
                    for g in generators(sets, n)
                )
            )
            for rp in 1:num_rp
            for t in scenario_periods[rp]
        )
    )

end

function create_scenario_node!(
    node,
    sp,
    scenario_index,
    scenario_periods,
    cache::BendersSubproblemCache,
)
    return create_scenario_node!(
        node,
        cache.sets,
        cache.params[(sp, scenario_index)],
        nothing,
        sp,
        scenario_periods,
        cache.discounter,
    )
end

function _benders_linking_data(sets, par)
    node_ids = collect(nodes(sets))
    generators_by_node = Dict(
        node => collect(generators(sets, node))
        for node in node_ids
    )
    rampup_cap_by_generator = Dict{String, Float64}()
    for generator in thermal_generators(sets)
        rampup_cap_value = Float64(rampup_cap(par, generator))
        if rampup_cap_value > 0
            rampup_cap_by_generator[generator] = rampup_cap_value
        end
    end
    rampup_generators_by_node = Dict(
        node => [
            generator for generator in generators_by_node[node]
            if haskey(rampup_cap_by_generator, generator)
        ]
        for node in node_ids
    )

    storages_by_node = Dict(
        node => collect(storages(sets, node))
        for node in node_ids
    )
    storage_initial_by_id = Dict(
        storage => Float64(storage_init(par, storage))
        for storage in storages(sets)
    )
    charge_efficiency_by_id = Dict(
        storage => Float64(charge_eff(par, storage))
        for storage in storages(sets)
    )
    storage_disc_to_charge_ratio_by_id = Dict(
        storage => Float64(storage_disc_to_char_ratio(par, storage))
        for storage in storages(sets)
    )

    directional_arcs = collect(arcs(sets))
    master_capacity_arc_by_direction = Dict(
        (from_node, to_node) => is_bidir(from_node, to_node) ?
            (from_node, to_node) : (to_node, from_node)
        for (from_node, to_node) in directional_arcs
    )
    incoming_by_node = Dict(node => eltype(node_ids)[] for node in node_ids)
    outgoing_by_node = Dict(node => eltype(node_ids)[] for node in node_ids)
    for (from_node, to_node) in directional_arcs
        push!(incoming_by_node[to_node], from_node)
        push!(outgoing_by_node[from_node], to_node)
    end

    hubs = collect(offshore_energy_hubs(sets))
    incoming_by_hub = Dict(
        hub => incoming_by_node[hub]
        for hub in hubs
    )
    outgoing_by_hub = Dict(
        hub => outgoing_by_node[hub]
        for hub in hubs
    )

    return (
        ;
        node_ids,
        generators_by_node,
        rampup_generators_by_node,
        rampup_cap_by_generator,
        storages_by_node,
        storage_initial_by_id,
        charge_efficiency_by_id,
        storage_disc_to_charge_ratio_by_id,
        directional_arcs,
        master_capacity_arc_by_direction,
        hubs,
        incoming_by_hub,
        outgoing_by_hub,
    )
end

function create_linking_constraints_scenario!(
    graph,
    master,
    scenario_node,
    par,
    sp,
    scenario_periods,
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
            rp in 1:length(scenario_periods),
            t in scenario_periods[rp];
            gencap_avail(par, n, g, t) > 0
        ],
        scenario_node[:genOperational][n, g, rp, t]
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
            rp in 1:length(scenario_periods),
            (prev, t) in withprev(scenario_periods[rp]);
            !isnothing(prev)
        ],
        scenario_node[:genOperational][n, g, rp, t]
        <=
        scenario_node[:genOperational][n, g, rp, prev]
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
            rp in 1:length(scenario_periods),
            (prev, t) in withprev(scenario_periods[rp]);
            isnothing(prev)
        ],
        storage_initial_by_id[s] *
        master[:storENInstalledCap][n, s, sp]
        +
        charge_efficiency_by_id[s] *
        scenario_node[:storCharge][n, s, rp, t]
        -
        scenario_node[:storDischarge][n, s, rp, t]
        ==
        scenario_node[:storOperational][n, s, rp, t]
    )

    #Constraint 6
    @linkconstraint(
        graph,
        [
            n in N,
            s in storages_by_node[n],
            rp in 1:length(scenario_periods),
            t in scenario_periods[rp]
        ],
        scenario_node[:storOperational][n, s, rp, t]
        <=
        master[:storENInstalledCap][n, s, sp]
    )

    
    #Constraint 7
    @linkconstraint(
        graph,
        [
            n in N,
            s in storages_by_node[n],
            rp in 1:length(scenario_periods),
            t in scenario_periods[rp]
        ],
        scenario_node[:storCharge][n, s, rp, t]
        <=
        master[:storPWInstalledCap][n, s, sp]
    )

    #Constraint 8
    @linkconstraint(
        graph,
        [
            n in N,
            s in storages_by_node[n],
            rp in 1:length(scenario_periods),
            t in scenario_periods[rp]
        ],
        scenario_node[:storDischarge][n, s, rp, t]
        <=
        storage_disc_to_charge_ratio_by_id[s] *
        master[:storPWInstalledCap][n, s, sp]
    )

    #Constraint 11
    @linkconstraint(
        graph,
        [
            (m, n) in linking_data.directional_arcs,
            rp in 1:length(scenario_periods),
            t in scenario_periods[rp]
        ],
        scenario_node[:transmissionOperational][m, n, rp, t]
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
            rp in 1:length(scenario_periods)
        ],
        scenario_node[:storOperational][n, s, rp, last(scenario_periods[rp])]
        ==
        storage_initial_by_id[s] *
        master[:storENInstalledCap][n, s, sp]
    )

    # Offshore hub: incoming transmission
    @linkconstraint(
        graph,
        [
            hub in HUB,
            rp in 1:length(scenario_periods),
            t in scenario_periods[rp]
        ],
        sum(
            scenario_node[:transmissionOperational][m, hub, rp, t]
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
            rp in 1:length(scenario_periods),
            t in scenario_periods[rp]
        ],
        sum(
            scenario_node[:transmissionOperational][hub, n, rp, t]
            for n in linking_data.outgoing_by_hub[hub]
        )
        <=
        master[:offshoreConvInstalledCap][hub, sp]
    )

end

function create_benders_graph_scenario(sets, par, periods, discounter)

    graph = OptiGraph()

    SP = strat_periods(periods)

    # =====================================================
    # MASTER
    # =====================================================

    master_graph = OptiGraph()
    master = add_node(master_graph)

    set_name(master, :master)

    create_master_node_scenario!(
        master,
        sets,
        par,
        periods,
        discounter,
    )

    add_subgraph!(graph, master_graph)
    set_to_node_objectives(master_graph)

    linking_data = _benders_linking_data(sets, par)

    # =====================================================
    # STRATEGIC-PERIOD SUBPROBLEMS
    # =====================================================

    scenario_graphs = []
    scenario_nodes = []

    for (sp_index, sp) in enumerate(SP)
        println("SP: ", sp)

        for sc_index in 1:_opscenario_count(sp)

             println(
                "Creating scenario node: SP ",
                sp_index,
                ", scenario ",
                sc_index
            )

            # Get this scenario's representative periods
            scenario_periods = [
                opscenarios(rp)[sc_index]
                for rp in repr_periods(sp)
            ]

            # Create one graph for this SP/scenario pair
            scenario_graph = OptiGraph()

            scenario_node = add_node(scenario_graph)

            set_name(
                scenario_node,
                Symbol("scenario_$(sp_index)_$(sc_index)")
            )

            # Add operational variables + constraints
            create_scenario_node!(
                scenario_node,
                sets,
                par,
                periods,
                sp,
                scenario_periods,
                discounter
            )

            set_to_node_objectives(scenario_graph)

            # Add directly to main graph
            add_subgraph!(
                graph,
                scenario_graph
            )

            # Link directly to master
            create_linking_constraints_scenario!(
                graph,
                master,
                scenario_node,
                par,
                sp,
                scenario_periods,
                linking_data,
            )

            push!(scenario_graphs, scenario_graph)
            push!(
                scenario_nodes,
                (sp, sc_index, scenario_node)
            )
        end
    end

    return (
        graph,
        master_graph,
        master,
        scenario_graphs,
        scenario_nodes,
    )

end

function create_distributed_benders_graph_scenario(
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
    # STRATEGIC-PERIOD SUBPROBLEMS
    # =====================================================

    scenario_graphs = []
    scenario_nodes = []

    scenario_count = 0

    scenario_jobs = []

    for (sp_index, sp) in enumerate(SP)
        for sc_index in 1:_opscenario_count(sp)

            scenario_count += 1

            # Assign scenario graphs cyclically across workers
            worker_id = worker_ids[
                mod1(scenario_count, length(worker_ids))
            ]

            scenario_periods = [
                opscenarios(rp)[sc_index]
                for rp in repr_periods(sp)
            ]

            push!(
                scenario_jobs,
                (
                    scenario_count,
                    sp_index,
                    sp,
                    sc_index,
                    scenario_periods,
                    worker_id,
                ),
            )
        end
    end

    # Build at most one scenario at a time per worker. Plasmo's remote
    # operations are synchronous at the call site, so one async task per
    # worker allows independent workers to build concurrently without
    # concurrently mutating the shared graph on the main worker.
    built_scenarios = Vector{Any}(undef, scenario_count)

    worker_subproblems = Dict(
        worker_id => [
            (job[3], job[4], job[5])
            for job in scenario_jobs
            if job[6] == worker_id
        ]
        for worker_id in worker_ids
    )

    active_worker_ids = [
        worker_id for worker_id in worker_ids
        if !isempty(worker_subproblems[worker_id])
    ]
    worker_cache_start = time()
    _benders_initialization_log("scenario_worker_cache_setup", "start")
    shared_subproblem_sets = _benders_make_sets(sets)
    worker_caches = Dict(
        worker_id => _benders_make_scenario_cache(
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
        "scenario_worker_cache_setup",
        "complete";
        elapsed_seconds = time() - worker_cache_start,
        detail = "workers=$(length(active_worker_ids))",
    )

    master_build_task = @async begin
        master_build_start = time()
        _benders_initialization_log("scenario_master_build", "start")
        master_graph = RemoteOptiGraph(
            name = :master,
            worker = main_worker,
        )
        master = add_node(master_graph)
        set_name(master, :master)
        create_master_node_scenario!(
            master,
            sets,
            par,
            periods,
            discounter,
        )
        set_to_node_objectives(master_graph)
        _benders_initialization_log(
            "scenario_master_build",
            "complete";
            elapsed_seconds = time() - master_build_start,
        )
        return master_graph, master
    end

    @sync begin
        for worker_id in active_worker_ids
            @async begin
                worker_build_start = time()
                worker_scenario_count = count(
                    job -> job[6] == worker_id,
                    scenario_jobs,
                )
                _benders_initialization_log(
                    "scenario_model_build",
                    "start";
                    worker_id,
                    detail = "scenarios=$worker_scenario_count",
                )
                for (
                    scenario_count,
                    sp_index,
                    sp,
                    sc_index,
                    scenario_periods,
                    assigned_worker_id,
                ) in scenario_jobs
                    assigned_worker_id == worker_id || continue

                    scenario_id = "sp$(sp_index)_scenario$(sc_index)"
                    scenario_build_start = time()
                    _benders_initialization_log(
                        "scenario_model_build",
                        "scenario_start";
                        worker_id,
                        subproblem = scenario_id,
                    )
                    println(
                        "Creating scenario node: SP ",
                        sp_index,
                        ", scenario ",
                        sc_index,
                        " on worker ",
                        worker_id,
                    )

                    # Create scenario graph on assigned worker
                    scenario_graph = RemoteOptiGraph(
                        name = Symbol("scenario_graph_$(sp_index)_$(sc_index)"),
                        worker = worker_id,
                    )

                    scenario_node = add_node(scenario_graph)

                    set_name(
                        scenario_node,
                        Symbol("scenario_$(sp_index)_$(sc_index)")
                    )

                    # Add operational variables + constraints
                    create_scenario_node!(
                        scenario_node,
                        sp,
                        sc_index,
                        scenario_periods,
                        worker_caches[worker_id],
                    )

                    built_scenarios[scenario_count] = (
                        sp,
                        sc_index,
                        scenario_periods,
                        scenario_graph,
                        scenario_node,
                    )
                    _benders_initialization_log(
                        "scenario_model_build",
                        "scenario_complete";
                        worker_id,
                        subproblem = scenario_id,
                        elapsed_seconds = time() - scenario_build_start,
                    )
                end
                _benders_initialization_log(
                    "scenario_model_build",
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
        "scenario_graph_assembly",
        "start";
        detail = "scenarios=$(length(built_scenarios))",
    )
    add_subgraph(graph, master_graph)
    for (
        sp,
        sc_index,
        scenario_periods,
        scenario_graph,
        scenario_node,
    ) in built_scenarios
        scenario_id = "sp$(sp)_scenario$(sc_index)"
        attachment_start = time()
        _benders_initialization_log(
            "scenario_graph_attachment",
            "start";
            subproblem = scenario_id,
        )
        set_to_node_objectives(scenario_graph)
        add_subgraph(graph, scenario_graph)
        _benders_initialization_log(
            "scenario_graph_attachment",
            "complete";
            subproblem = scenario_id,
            elapsed_seconds = time() - attachment_start,
        )

        linking_start = time()
        _benders_initialization_log(
            "scenario_link_constraints",
            "start";
            subproblem = scenario_id,
        )
        create_linking_constraints_scenario!(
            graph,
            master,
            scenario_node,
            par,
            sp,
            scenario_periods,
            linking_data,
        )
        _benders_initialization_log(
            "scenario_link_constraints",
            "complete";
            subproblem = scenario_id,
            elapsed_seconds = time() - linking_start,
        )

        push!(scenario_graphs, scenario_graph)
        push!(scenario_nodes, (sp, sc_index, scenario_node))
    end
    _benders_initialization_log(
        "scenario_graph_assembly",
        "complete";
        elapsed_seconds = time() - graph_assembly_start,
    )
    empty!(scenario_jobs)
    empty!(built_scenarios)
    empty!(worker_caches)

    return (
        graph,
        master_graph,
        master,
        scenario_graphs,
        scenario_nodes,
    )
end