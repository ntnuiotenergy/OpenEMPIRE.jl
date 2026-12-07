using Distributed
using HiGHS
using JuMP
using OpenEMPIRE
using Plasmo
using PlasmoBenders
using Test
using TimeStruct

@testset "Scenario linking data cache" begin
    data_folder = joinpath(pkgdir(OpenEMPIRE), "data", "test")
    config_file = joinpath(pkgdir(OpenEMPIRE), "config", "testrun.yaml")
    periods, sets, params = OpenEMPIRE.prepare_model_inputs(
        config_file,
        data_folder;
        input_format = :csv,
    )

    linking_data = OpenEMPIRE._benders_linking_data(sets, params)
    @test linking_data.node_ids == collect(OpenEMPIRE.nodes(sets))
    for (node, generator) in OpenEMPIRE.node_generators(sets)
        expected_rampup =
            OpenEMPIRE.is_thermal(sets, generator) &&
            OpenEMPIRE.rampup_cap(params, generator) > 0
        @test (generator in linking_data.rampup_generators_by_node[node]) ==
              expected_rampup
    end

    discounter = Discounter(OpenEMPIRE.discount_rate(params), 1, periods)
    _, _, _, scenario_graphs, scenario_nodes =
        OpenEMPIRE.create_benders_graph_scenario(
            sets,
            params,
            periods,
            discounter,
        )
    expected_scenarios = sum(
        OpenEMPIRE._opscenario_count(sp)
        for sp in strat_periods(periods)
    )
    @test length(scenario_graphs) == expected_scenarios
    @test length(scenario_nodes) == expected_scenarios

    _, _, _, investment_graphs, investment_nodes =
        OpenEMPIRE.create_benders_graph_inv_per(
            sets,
            params,
            periods,
            discounter,
        )
    expected_investment_periods = length(collect(strat_periods(periods)))
    @test length(investment_graphs) == expected_investment_periods
    @test length(investment_nodes) == expected_investment_periods

    project_dir = dirname(Base.active_project())
    worker_ids = addprocs(2; exeflags = "--project=$project_dir")
    try
        @everywhere using OpenEMPIRE, JuMP, Plasmo, HiGHS
        distributed_graph, distributed_master_graph, _,
            distributed_subproblems, _ =
            OpenEMPIRE.create_distributed_benders_graph_inv_per(
                sets,
                params,
                periods,
                discounter,
                worker_ids,
                myid(),
            )
        @test length(distributed_subproblems) == expected_investment_periods

        distributed_optimizer =
            OpenEMPIRE.create_parallel_distributed_benders_algorithm(
                distributed_graph,
                distributed_master_graph;
                solver = optimizer_with_attributes(
                    HiGHS.Optimizer,
                    "output_flag" => false,
                ),
                max_iters = 10,
                tol = 1e-8,
                multicut = false,
                regularize = false,
                regularize_param = 0.5,
                warm_start = false,
            )
        @test length(distributed_optimizer.solve_order) ==
              expected_investment_periods + 1
    finally
        rmprocs(worker_ids)
    end
end

@testset "Benders live logging" begin
    model = JuMP.Model()
    nodes = ["node-a"]
    generators = ["wind-a"]
    periods = [2030]
    @variable(model, installed_capacity[nodes, generators, periods] >= 0)
    @test OpenEMPIRE._benders_container_key_tuple(
        first(keys(installed_capacity)),
    ) == ("node-a", "wind-a", 2030)

    log_dir = mktempdir()
    previous_log_dir = get(ENV, "OPENEMPIRE_LIVE_LOG_DIR", nothing)
    ENV["OPENEMPIRE_LIVE_LOG_DIR"] = log_dir

    try
        OpenEMPIRE.append_benders_live_rows!(
            "probe.csv",
            ("name", "value"),
            [("asset,quoted", 1.0)],
        )
        OpenEMPIRE.append_benders_live_rows!(
            "probe.csv",
            ("name", "value"),
            [("second", 2.0)],
        )

        probe_lines = readlines(joinpath(log_dir, "probe.csv"))
        @test length(probe_lines) == 3
        @test probe_lines[1] == "name,value"
        @test probe_lines[2] == "\"asset,quoted\",1.0"
        @test probe_lines[3] == "second,2.0"

        OpenEMPIRE.append_benders_live_rows!(
            "empty.csv",
            ("name", "value"),
            Any[],
        )
        @test readlines(joinpath(log_dir, "empty.csv")) == ["name,value"]

        trajectory_row = (
            variable = "genInvCap",
            decision_type = "investment",
            asset_type = "generator",
            capacity_type = "capacity",
            strategic_period = "2030",
            location = "node-a",
            technology = "wind",
            asset_id = "wind-a",
            value = 5.0,
            objective_coefficient = 10.0,
            objective_contribution = 50.0,
        )
        previous_values = Dict{NTuple{5, String}, Float64}()
        OpenEMPIRE.append_benders_master_trajectory!(
            1,
            [trajectory_row],
            previous_values,
        )
        OpenEMPIRE.append_benders_master_trajectory!(
            2,
            [merge(trajectory_row, (value = 8.0, objective_contribution = 80.0))],
            previous_values,
        )

        trajectory_lines = readlines(joinpath(log_dir, "master_trajectory.csv"))
        @test length(trajectory_lines) == 3
        @test occursin(",5.0,,,", trajectory_lines[2])
        @test occursin(",8.0,3.0,0.375,", trajectory_lines[3])
    finally
        if previous_log_dir === nothing
            delete!(ENV, "OPENEMPIRE_LIVE_LOG_DIR")
        else
            ENV["OPENEMPIRE_LIVE_LOG_DIR"] = previous_log_dir
        end
    end
end

@testset "Worker-parallel Benders setup" begin
    project_dir = dirname(Base.active_project())
    worker_ids = addprocs(2; exeflags = "--project=$project_dir")

    try
        @everywhere using OpenEMPIRE, JuMP, Plasmo, HiGHS

        graph = Plasmo.RemoteOptiGraph(
            name = :parallel_setup_graph,
            worker = myid(),
        )
        master_graph = Plasmo.RemoteOptiGraph(
            name = :parallel_setup_master,
            worker = myid(),
        )
        master = Plasmo.add_node(master_graph)
        @variable(master, installed_capacity >= 0)
        @objective(master, Min, installed_capacity)
        Plasmo.set_to_node_objectives(master_graph)
        Plasmo.add_subgraph(graph, master_graph)

        scenario_graphs = Plasmo.RemoteOptiGraph[]
        for scenario_index in 1:2
            worker_id = worker_ids[scenario_index]
            scenario_graph = Plasmo.RemoteOptiGraph(
                name = Symbol("parallel_setup_scenario_$(scenario_index)"),
                worker = worker_id,
            )
            scenario_node = Plasmo.add_node(scenario_graph)
            @variable(scenario_node, generation >= 0)
            @objective(scenario_node, Min, generation)
            Plasmo.set_to_node_objectives(scenario_graph)
            Plasmo.add_subgraph(graph, scenario_graph)
            @linkconstraint(
                graph,
                generation <= master[:installed_capacity],
            )
            push!(scenario_graphs, scenario_graph)
        end

        optimizer = OpenEMPIRE.create_parallel_distributed_benders_algorithm(
            graph,
            master_graph;
            solver = optimizer_with_attributes(
                HiGHS.Optimizer,
                "output_flag" => false,
            ),
            max_iters = 10,
            tol = 1e-8,
            multicut = false,
            regularize = false,
            regularize_param = 0.5,
            warm_start = false,
        )

        @test length(optimizer.solve_order) == 3
        @test optimizer.solve_order[1] == master_graph
        for scenario_graph in scenario_graphs
            @test length(optimizer.comp_vars[scenario_graph]) == 1
            @test length(optimizer.var_copy_map[scenario_graph]) == 1
        end
        PlasmoBenders.run_algorithm!(optimizer; output = false)
        @test optimizer.status == JuMP.MOI.OPTIMAL
    finally
        rmprocs(worker_ids)
    end
end

function _energy_adequacy_benders_fixture(multicut, regularize, enabled)
    periods = OpenEMPIRE.create_timestruct(
        1,
        1,
        2,
        1,
        0,
        0,
        2;
        operational_hours_per_year = 2,
    )
    sp = first(strat_periods(periods))
    representative_periods = collect(repr_periods(sp))
    function profile_for_scenarios(rp1_s1, rp1_s2, rp2_s1, rp2_s2)
        return StrategicProfile([
            RepresentativeProfile([
                ScenarioProfile([
                    OperationalProfile([rp1_s1]),
                    OperationalProfile([rp1_s2]),
                ]),
                ScenarioProfile([
                    OperationalProfile([rp2_s1]),
                    OperationalProfile([rp2_s2]),
                ]),
            ]),
        ])
    end
    scenario_times = [
        only(
            collect(
                opscenarios(
                    representative_periods[representative_period_index],
                )[scenario_index],
            ),
        )
        for scenario_index in 1:2,
        representative_period_index in 1:2
    ]
    sets = OpenEMPIRE.EmpireSets(
        Node = ["n"],
        Generator = ["g"],
        Technology = ["technology"],
        GeneratorsOfNode = [("n", "g")],
        GeneratorsOfTechnology = [("technology", "g")],
    )
    params = OpenEMPIRE.EmpireParams(
        sload = Dict("n" => profile_for_scenarios(10.0, 6.0, 8.0, 4.0)),
        genCapAvail = Dict(
            ("n", "g") => profile_for_scenarios(1.0, 0.8, 0.5, 1.0),
        ),
        genCapAvailType = Dict("g" => 1.0),
        nodeLostLoadCost = Dict(
            "n" => profile_for_scenarios(100.0, 120.0, 80.0, 50.0),
        ),
        genMargCost = Dict("g" => FixedProfile(0.0)),
    )
    discounter = Discounter(0.0, 1, periods)
    solver = optimizer_with_attributes(HiGHS.Optimizer, "output_flag" => false)

    graph = Plasmo.RemoteOptiGraph(
        name = :energy_adequacy_test,
        worker = myid(),
    )
    master_graph = Plasmo.RemoteOptiGraph(name = :master, worker = myid())
    master = Plasmo.add_node(master_graph)
    Plasmo.set_name(master, :master)
    @variable(
        master,
        genInstalledCap[
            node in ["n"],
            generator in ["g"],
            strategic_period in [sp]
        ] >= 0;
        container = OpenEMPIRE.BendersIndexedVarArray,
    )
    OpenEMPIRE.unsafe_insertvar!(genInstalledCap, "n", "g", sp)
    @objective(master, Min, 5.0 * genInstalledCap["n", "g", sp])
    Plasmo.set_to_node_objectives(master_graph)
    Plasmo.add_subgraph(graph, master_graph)

    scenario_nodes = Any[]
    for scenario_index in 1:2
        scenario_graph = Plasmo.RemoteOptiGraph(
            name = Symbol("scenario_$scenario_index"),
            worker = myid(),
        )
        node = Plasmo.add_node(scenario_graph)
        Plasmo.set_name(node, Symbol("scenario_$scenario_index"))
        @variable(node, generation[1:2] >= 0)
        @variable(node, loadShed[1:2] >= 0)
        child_times = scenario_times[scenario_index, :]
        for representative_period_index in 1:2
            time = child_times[representative_period_index]
            @constraint(
                node,
                generation[representative_period_index] +
                loadShed[representative_period_index] ==
                OpenEMPIRE.load(params, "n", time),
            )
        end
        @objective(
            node,
            Min,
            sum(
                OpenEMPIRE.objective_weight(
                    child_times[representative_period_index],
                    discounter;
                    type = "avg_year",
                ) *
                OpenEMPIRE.lost_load_cost(
                    params,
                    "n",
                    child_times[representative_period_index],
                ) *
                loadShed[representative_period_index]
                for representative_period_index in 1:2
            ),
        )
        Plasmo.set_to_node_objectives(scenario_graph)
        Plasmo.add_subgraph(graph, scenario_graph)
        for representative_period_index in 1:2
            time = child_times[representative_period_index]
            @linkconstraint(
                graph,
                generation[representative_period_index] <=
                OpenEMPIRE.gencap_avail(params, "n", "g", time) *
                master[:genInstalledCap]["n", "g", sp],
            )
        end
        push!(scenario_nodes, (sp, scenario_index, node))
    end

    optimizer = PlasmoBenders.BendersAlgorithm(
        graph,
        master_graph;
        solver = solver,
        max_iters = 100,
        tol = 1e-8,
        regularize = regularize,
        regularize_param = 0.5,
        warm_start = false,
        multicut = multicut,
    )
    energy_adequacy = enabled ?
        OpenEMPIRE.configure_benders_energy_adequacy!(
            optimizer,
            master,
            [
                (sp, scenario_index, child_index)
                for (child_index, (sp, scenario_index, _)) in
                    enumerate(scenario_nodes)
            ],
            sets,
            params,
            discounter,
        ) : nothing

    deterministic_equivalent = JuMP.Model(solver)
    @variable(deterministic_equivalent, capacity >= 0)
    @variable(deterministic_equivalent, direct_generation[1:2, 1:2] >= 0)
    @variable(deterministic_equivalent, direct_load_shed[1:2, 1:2] >= 0)
    for scenario_index in 1:2, representative_period_index in 1:2
        time = scenario_times[scenario_index, representative_period_index]
        @constraint(
            deterministic_equivalent,
            direct_generation[scenario_index, representative_period_index] +
            direct_load_shed[scenario_index, representative_period_index] ==
            OpenEMPIRE.load(params, "n", time),
        )
        @constraint(
            deterministic_equivalent,
            direct_generation[scenario_index, representative_period_index] <=
            OpenEMPIRE.gencap_avail(params, "n", "g", time) * capacity,
        )
    end
    @objective(
        deterministic_equivalent,
        Min,
        5.0 * capacity +
        sum(
            OpenEMPIRE.objective_weight(
                scenario_times[scenario_index, representative_period_index],
                discounter;
                type = "avg_year",
            ) *
            OpenEMPIRE.lost_load_cost(
                params,
                "n",
                scenario_times[scenario_index, representative_period_index],
            ) *
            direct_load_shed[scenario_index, representative_period_index]
            for scenario_index in 1:2,
            representative_period_index in 1:2
        ),
    )
    JuMP.optimize!(deterministic_equivalent)
    direct_objective = JuMP.objective_value(deterministic_equivalent)
    JuMP.fix(capacity, 0.0; force = true)
    JuMP.optimize!(deterministic_equivalent)
    zero_capacity_recourse = [
        sum(
            OpenEMPIRE.objective_weight(
                scenario_times[scenario_index, representative_period_index],
                discounter;
                type = "avg_year",
            ) *
            OpenEMPIRE.lost_load_cost(
                params,
                "n",
                scenario_times[scenario_index, representative_period_index],
            ) *
            JuMP.value(
                direct_load_shed[scenario_index, representative_period_index],
            )
            for representative_period_index in 1:2
        )
        for scenario_index in 1:2
    ]

    return (
        optimizer = optimizer,
        master = master,
        sp = sp,
        scenario_nodes = scenario_nodes,
        energy_adequacy = energy_adequacy,
        direct_objective = direct_objective,
        zero_capacity_recourse = zero_capacity_recourse,
        regularize = regularize,
        enabled = enabled,
    )
end

function _energy_adequacy_inv_period_fixture(multicut, regularize)
    periods = OpenEMPIRE.create_timestruct(
        1,
        1,
        2,
        1,
        0,
        0,
        2;
        operational_hours_per_year = 2,
    )
    sp = first(strat_periods(periods))
    representative_periods = collect(repr_periods(sp))
    function profile_for_scenarios(rp1_s1, rp1_s2, rp2_s1, rp2_s2)
        return StrategicProfile([
            RepresentativeProfile([
                ScenarioProfile([
                    OperationalProfile([rp1_s1]),
                    OperationalProfile([rp1_s2]),
                ]),
                ScenarioProfile([
                    OperationalProfile([rp2_s1]),
                    OperationalProfile([rp2_s2]),
                ]),
            ]),
        ])
    end
    scenario_times = [
        only(
            collect(
                opscenarios(
                    representative_periods[representative_period_index],
                )[scenario_index],
            ),
        )
        for scenario_index in 1:2,
        representative_period_index in 1:2
    ]
    sets = OpenEMPIRE.EmpireSets(
        Node = ["n"],
        Generator = ["g"],
        Technology = ["technology"],
        GeneratorsOfNode = [("n", "g")],
        GeneratorsOfTechnology = [("technology", "g")],
    )
    params = OpenEMPIRE.EmpireParams(
        sload = Dict("n" => profile_for_scenarios(10.0, 6.0, 8.0, 4.0)),
        genCapAvail = Dict(
            ("n", "g") => profile_for_scenarios(1.0, 0.8, 0.5, 1.0),
        ),
        genCapAvailType = Dict("g" => 1.0),
        nodeLostLoadCost = Dict(
            "n" => profile_for_scenarios(100.0, 120.0, 80.0, 50.0),
        ),
        genMargCost = Dict("g" => FixedProfile(0.0)),
    )
    discounter = Discounter(0.0, 1, periods)
    solver = optimizer_with_attributes(HiGHS.Optimizer, "output_flag" => false)

    graph = Plasmo.RemoteOptiGraph(
        name = :energy_adequacy_inv_period_test,
        worker = myid(),
    )
    master_graph = Plasmo.RemoteOptiGraph(name = :inv_period_master, worker = myid())
    master = Plasmo.add_node(master_graph)
    Plasmo.set_name(master, :master)
    @variable(
        master,
        genInstalledCap[
            node in ["n"],
            generator in ["g"],
            strategic_period in [sp]
        ] >= 0;
        container = OpenEMPIRE.BendersIndexedVarArray,
    )
    OpenEMPIRE.unsafe_insertvar!(genInstalledCap, "n", "g", sp)
    @objective(master, Min, 5.0 * genInstalledCap["n", "g", sp])
    Plasmo.set_to_node_objectives(master_graph)
    Plasmo.add_subgraph(graph, master_graph)

    subproblem_graph = Plasmo.RemoteOptiGraph(
        name = :inv_period_subproblem,
        worker = myid(),
    )
    subproblem_node = Plasmo.add_node(subproblem_graph)
    @variable(subproblem_node, generation[1:2, 1:2] >= 0)
    @variable(subproblem_node, load_shed[1:2, 1:2] >= 0)
    for scenario_index in 1:2, representative_period_index in 1:2
        time = scenario_times[scenario_index, representative_period_index]
        @constraint(
            subproblem_node,
            generation[scenario_index, representative_period_index] +
            load_shed[scenario_index, representative_period_index] ==
            OpenEMPIRE.load(params, "n", time),
        )
    end
    @objective(
        subproblem_node,
        Min,
        sum(
            OpenEMPIRE.objective_weight(
                scenario_times[scenario_index, representative_period_index],
                discounter;
                type = "avg_year",
            ) *
            OpenEMPIRE.lost_load_cost(
                params,
                "n",
                scenario_times[scenario_index, representative_period_index],
            ) *
            load_shed[scenario_index, representative_period_index]
            for scenario_index in 1:2,
            representative_period_index in 1:2
        ),
    )
    Plasmo.set_to_node_objectives(subproblem_graph)
    Plasmo.add_subgraph(graph, subproblem_graph)
    for scenario_index in 1:2, representative_period_index in 1:2
        time = scenario_times[scenario_index, representative_period_index]
        @linkconstraint(
            graph,
            generation[scenario_index, representative_period_index] <=
            OpenEMPIRE.gencap_avail(params, "n", "g", time) *
            master[:genInstalledCap]["n", "g", sp],
        )
    end

    optimizer = PlasmoBenders.BendersAlgorithm(
        graph,
        master_graph;
        solver = solver,
        max_iters = 100,
        tol = 1e-8,
        regularize = regularize,
        regularize_param = 0.5,
        warm_start = false,
        multicut = multicut,
    )
    energy_adequacy = OpenEMPIRE.configure_benders_energy_adequacy!(
        optimizer,
        master,
        [(sp, scenario_index, 1) for scenario_index in 1:2],
        sets,
        params,
        discounter,
    )

    deterministic_equivalent = JuMP.Model(solver)
    @variable(deterministic_equivalent, capacity >= 0)
    @variable(deterministic_equivalent, direct_generation[1:2, 1:2] >= 0)
    @variable(deterministic_equivalent, direct_load_shed[1:2, 1:2] >= 0)
    for scenario_index in 1:2, representative_period_index in 1:2
        time = scenario_times[scenario_index, representative_period_index]
        @constraint(
            deterministic_equivalent,
            direct_generation[scenario_index, representative_period_index] +
            direct_load_shed[scenario_index, representative_period_index] ==
            OpenEMPIRE.load(params, "n", time),
        )
        @constraint(
            deterministic_equivalent,
            direct_generation[scenario_index, representative_period_index] <=
            OpenEMPIRE.gencap_avail(params, "n", "g", time) * capacity,
        )
    end
    @objective(
        deterministic_equivalent,
        Min,
        5.0 * capacity +
        sum(
            OpenEMPIRE.objective_weight(
                scenario_times[scenario_index, representative_period_index],
                discounter;
                type = "avg_year",
            ) *
            OpenEMPIRE.lost_load_cost(
                params,
                "n",
                scenario_times[scenario_index, representative_period_index],
            ) *
            direct_load_shed[scenario_index, representative_period_index]
            for scenario_index in 1:2,
            representative_period_index in 1:2
        ),
    )
    JuMP.optimize!(deterministic_equivalent)
    direct_objective = JuMP.objective_value(deterministic_equivalent)
    JuMP.fix(capacity, 0.0; force = true)
    JuMP.optimize!(deterministic_equivalent)
    zero_capacity_recourse = JuMP.objective_value(deterministic_equivalent)

    return (
        optimizer = optimizer,
        master = master,
        sp = sp,
        energy_adequacy = energy_adequacy,
        direct_objective = direct_objective,
        zero_capacity_recourse = zero_capacity_recourse,
    )
end

@testset "Energy adequacy bounds preserve the deterministic equivalent" begin
    previous_log_dir = get(ENV, "OPENEMPIRE_LIVE_LOG_DIR", nothing)
    mktempdir() do log_dir
        ENV["OPENEMPIRE_LIVE_LOG_DIR"] = log_dir

        try
            for multicut in (false, true),
                regularize in (false, true),
                enabled in (false, true)
                fixture = _energy_adequacy_benders_fixture(
                    multicut,
                    regularize,
                    enabled,
                )
                optimizer = fixture.optimizer
                if enabled
                    data = fixture.energy_adequacy
                    @test length(data.auxiliary_variables) == 4
                    root = optimizer.solve_order[1]
                    capacity =
                        fixture.master[:genInstalledCap]["n", "g", fixture.sp]
                    theta_vars = optimizer.ext["theta_vars"][root]
                    child_bounds = zeros(length(theta_vars))
                    for record in data.records
                        child_bounds[record.theta_index] +=
                            record.minimum_weighted_cost * record.demand_energy
                    end

                    JuMP.fix(capacity, 0.0; force = true)
                    JuMP.optimize!(root)
                    @test all(
                        child_bounds[scenario_index] <=
                        fixture.zero_capacity_recourse[scenario_index] + 1e-6
                        for scenario_index in eachindex(child_bounds)
                    )
                    theta_values =
                        PlasmoBenders._get_variable_values(root, theta_vars)
                    if multicut
                        @test theta_values ≈ child_bounds atol = 1e-6
                    else
                        @test sum(theta_values) ≈ sum(child_bounds) atol = 1e-6
                    end
                    auxiliary_values = PlasmoBenders._get_variable_values(
                        root,
                        data.auxiliary_variables,
                    )
                    @test auxiliary_values ≈
                          [record.demand_energy for record in data.records] atol = 1e-6
                    JuMP.unfix(capacity)
                end

                PlasmoBenders.run_algorithm!(optimizer; output = false)
                @test optimizer.status == JuMP.MOI.OPTIMAL
                @test JuMP.objective_value(optimizer) ≈ fixture.direct_objective atol = 1e-6

                if enabled
                    data = fixture.energy_adequacy
                    root = optimizer.solve_order[1]
                    capacity =
                        fixture.master[:genInstalledCap]["n", "g", fixture.sp]
                    JuMP.fix(capacity, 5.0; force = true)
                    JuMP.fix(data.auxiliary_variables[1], 6.0; force = true)
                    JuMP.optimize!(root)
                    diagnostic_rows =
                        OpenEMPIRE.append_benders_energy_adequacy_diagnostics!(
                            optimizer,
                            999,
                            regularize,
                        )
                    first_row = first(diagnostic_rows)
                    @test first_row[8] ≈ 5.0
                    @test first_row[9] ≈ 5.0
                    @test first_row[10] ≈ 6.0
                    @test first_row[11] ≈ 1.0
                    @test first_row[13] ≈ first_row[12] * 5.0
                    @test first_row[14] ≈ first_row[12] * 6.0
                    @test first_row[15] == regularize
                else
                    @test !haskey(optimizer.ext, "energy_adequacy")
                end
            end

            diagnostic_lines =
                readlines(joinpath(log_dir, "energy_adequacy_diagnostics.csv"))
            @test length(diagnostic_lines) == 17
            @test diagnostic_lines[1] ==
                  join(OpenEMPIRE.BENDERS_ENERGY_ADEQUACY_DIAGNOSTIC_HEADER, ",")
        finally
            if previous_log_dir === nothing
                delete!(ENV, "OPENEMPIRE_LIVE_LOG_DIR")
            else
                ENV["OPENEMPIRE_LIVE_LOG_DIR"] = previous_log_dir
            end
        end
    end
end

@testset "Investment-period energy adequacy aggregates scenarios by theta" begin
    for multicut in (false, true), regularize in (false, true)
        fixture =
            _energy_adequacy_inv_period_fixture(multicut, regularize)
        optimizer = fixture.optimizer
        data = fixture.energy_adequacy
        root = optimizer.solve_order[1]
        capacity =
            fixture.master[:genInstalledCap]["n", "g", fixture.sp]

        @test length(optimizer.solve_order_dict[root]) == 1
        @test length(data.records) == 4
        @test all(record.theta_index == 1 for record in data.records)
        @test length(data.auxiliary_variables) == 4

        recourse_lower_bound = sum(
            record.minimum_weighted_cost * record.demand_energy
            for record in data.records;
            init = 0.0,
        )
        JuMP.fix(capacity, 0.0; force = true)
        JuMP.optimize!(root)
        theta_vars = optimizer.ext["theta_vars"][root]
        theta_values = PlasmoBenders._get_variable_values(root, theta_vars)
        @test recourse_lower_bound <= fixture.zero_capacity_recourse + 1e-6
        @test sum(theta_values) ≈ recourse_lower_bound atol = 1e-6
        JuMP.unfix(capacity)

        PlasmoBenders.run_algorithm!(optimizer; output = false)
        @test optimizer.status == JuMP.MOI.OPTIMAL
        @test JuMP.objective_value(optimizer) ≈
              fixture.direct_objective atol = 1e-6
    end
end

@testset "Benders regularization objective cap" begin
    @test OpenEMPIRE._benders_regularization_rhs(10.0, 30.0, 0.5) ≈ 20.0
    @test OpenEMPIRE._benders_regularization_rhs(10.0, Inf, 0.5) == Inf
    @test OpenEMPIRE._benders_regularization_rhs(10.0, 8.0, 0.5) == 10.0
    @test OpenEMPIRE._benders_regularization_rhs(10.0, 30.0, 0.0) ≈ 10.0
    @test OpenEMPIRE._benders_regularization_rhs(10.0, 30.0, 1.0) ≈ 30.0
end

@testset "Regularization accepts solved statuses with feasible primals" begin
    for status in (JuMP.MOI.OPTIMAL, JuMP.MOI.LOCALLY_SOLVED)
        @test OpenEMPIRE._benders_check_regularization_status(
            status,
            JuMP.MOI.FEASIBLE_POINT,
        ) === nothing
    end
    @test_throws ErrorException OpenEMPIRE._benders_check_regularization_status(
        JuMP.MOI.NUMERICAL_ERROR,
        JuMP.MOI.FEASIBLE_POINT,
    )
    @test_throws ErrorException OpenEMPIRE._benders_check_regularization_status(
        JuMP.MOI.LOCALLY_SOLVED,
        JuMP.MOI.NO_SOLUTION,
    )
end

@testset "Benders cost totals read master values from the regularized snapshot" begin
    model = JuMP.Model()
    @variable(model, investment >= 0)
    snapshot = (values = Dict(investment => 12.5),)

    @test OpenEMPIRE._benders_cost_value(
        investment,
        snapshot;
        context = "Master investment",
    ) == 12.5
    @test_throws ErrorException OpenEMPIRE._benders_cost_value(
        investment,
        (values = Dict(),);
        context = "Master investment",
    )
end

@testset "Regularized energy-adequacy diagnostics use the candidate snapshot" begin
    previous_log_dir = get(ENV, "OPENEMPIRE_LIVE_LOG_DIR", nothing)
    mktempdir() do log_dir
        ENV["OPENEMPIRE_LIVE_LOG_DIR"] = log_dir
        try
            fixture = _energy_adequacy_benders_fixture(false, true, true)
            optimizer = fixture.optimizer
            root = optimizer.solve_order[1]
            JuMP.optimize!(root)
            lower_bound = JuMP.objective_value(root)
            PlasmoBenders._save_subproblem_objective!(optimizer, root)
            PlasmoBenders.get_regularize_best_ub(optimizer)[root] =
                lower_bound + 20

            pass = OpenEMPIRE._benders_regularize_master!(
                optimizer,
                root,
                lower_bound,
            )
            data = fixture.energy_adequacy
            solution_snapshot =
                optimizer.ext["openempire_master_solution_snapshot"]
            adequacy_variables = vcat(
                data.capacity_variables,
                data.auxiliary_variables,
            )
            saved_values =
                [solution_snapshot.values[variable] for variable in adequacy_variables]
            @test pass.cap_removed
            @test length(saved_values) ==
                  length(adequacy_variables)

            rows = OpenEMPIRE.append_benders_energy_adequacy_diagnostics!(
                optimizer,
                1,
                true,
            )
            @test length(rows) == length(data.records)
            capacity_count = length(data.capacity_variables)
            for record in data.records
                maximum_generation_energy = sum(
                    term.coefficient * saved_values[term.variable_index]
                    for term in record.capacity_terms;
                    init = 0.0,
                )
                row = rows[record.index]
                @test row[8] ≈
                      record.demand_energy - maximum_generation_energy
                @test row[10] ≈
                      saved_values[capacity_count + record.index]
            end
        finally
            if previous_log_dir === nothing
                delete!(ENV, "OPENEMPIRE_LIVE_LOG_DIR")
            else
                ENV["OPENEMPIRE_LIVE_LOG_DIR"] = previous_log_dir
            end
        end
    end
end

@testset "Benders regularization master pass" begin
    solver = optimizer_with_attributes(HiGHS.Optimizer, "output_flag" => false)
    graph = Plasmo.OptiGraph()
    Plasmo.set_optimizer(graph, solver)
    @optinode(graph, nodes[1:3])
    @variable(nodes[1], investment >= 0)
    @objective(nodes[1], Min, investment)
    @variable(nodes[2], operation_a >= 0)
    @objective(nodes[2], Min, 10 * operation_a)
    @variable(nodes[3], operation_b >= 0)
    @objective(nodes[3], Min, 20 * operation_b)
    @linkconstraint(graph, nodes[1][:investment] + nodes[2][:operation_a] >= 5)
    @linkconstraint(graph, nodes[1][:investment] + nodes[3][:operation_b] >= 8)
    Plasmo.apply_partition!(graph, Plasmo.Partition(graph, [1, 2, 3]))
    Plasmo.set_optimizer(graph, HiGHS.Optimizer)
    Plasmo.set_to_node_objectives(graph)

    subgraphs = Plasmo.local_subgraphs(graph)
    for subgraph in subgraphs
        Plasmo.set_to_node_objectives(subgraph)
        Plasmo.set_optimizer(subgraph, solver)
    end
    optimizer = PlasmoBenders.BendersAlgorithm(
        graph,
        subgraphs[1];
        solver = HiGHS.Optimizer,
        regularize = true,
        regularize_param = 0.5,
        warm_start = false,
        multicut = false,
    )
    root = optimizer.solve_order[1]
    JuMP.optimize!(root)
    lower_bound = JuMP.objective_value(root)
    PlasmoBenders._save_subproblem_objective!(optimizer, root)

    original_objective = JuMP.objective_function(root)
    original_sense = JuMP.objective_sense(root)
    rows_before_regularization =
        OpenEMPIRE._benders_regularization_row_count(root)
    first_pass =
        OpenEMPIRE._benders_regularize_master!(optimizer, root, lower_bound)
    @test isinf(first_pass.rhs)
    @test first_pass.alpha == 0.5
    @test PlasmoBenders.get_regularize_lbs(optimizer)[root] == lower_bound
    @test first_pass.rows_before == rows_before_regularization
    @test first_pass.rows_with_cap == rows_before_regularization
    @test first_pass.rows_after == rows_before_regularization
    @test first_pass.cap_removed
    @test JuMP.objective_function(root) == original_objective
    @test JuMP.objective_sense(root) == original_sense
    @test !optimizer.ext["openempire_regularization_cap_active"]

    PlasmoBenders.get_regularize_best_ub(optimizer)[root] = lower_bound + 20
    PlasmoBenders._save_subproblem_objective!(optimizer, root)
    rows_before_capped_regularization =
        OpenEMPIRE._benders_regularization_row_count(root)
    capped_pass =
        OpenEMPIRE._benders_regularize_master!(optimizer, root, lower_bound)
    @test capped_pass.rhs ≈ lower_bound + 10
    @test capped_pass.candidate_objective <= capped_pass.rhs + 1e-8
    @test capped_pass.rows_before == rows_before_capped_regularization
    @test capped_pass.rows_with_cap == rows_before_capped_regularization + 1
    @test capped_pass.rows_after == rows_before_capped_regularization
    @test capped_pass.cap_removed
    @test JuMP.objective_function(root) == original_objective
    @test JuMP.objective_sense(root) == original_sense
    @test !optimizer.ext["openempire_regularization_cap_active"]
    @test !haskey(root, :_reg_con)
    for subproblem in optimizer.solve_order[2:end]
        saved_primals = optimizer.primal_iters[subproblem][:, end]
        candidate_primals = PlasmoBenders._get_variable_values(
            root,
            optimizer.comp_vars[subproblem],
        )
        @test saved_primals ≈ candidate_primals
    end

    @constraint(nodes[1], investment <= -1.0)
    rows_before_failed_pass =
        OpenEMPIRE._benders_regularization_row_count(root)
    @test_throws ErrorException OpenEMPIRE._benders_regularize_master!(
        optimizer,
        root,
        lower_bound,
    )
    @test JuMP.objective_sense(root) == original_sense
    @test JuMP.objective_function(root) == original_objective
    @test OpenEMPIRE._benders_regularization_row_count(root) ==
          rows_before_failed_pass
    @test !haskey(root, :_reg_con)
end

@testset "Aggregated Benders cuts add one master row" begin
    for multicut in (false, true)
        solver = optimizer_with_attributes(HiGHS.Optimizer, "output_flag" => false)
        graph = Plasmo.OptiGraph()
        Plasmo.set_optimizer(graph, solver)
        @optinode(graph, nodes[1:3])
        @variable(nodes[1], investment >= 0)
        @objective(nodes[1], Min, investment)
        @variable(nodes[2], operation_a >= 0)
        @objective(nodes[2], Min, 10 * operation_a)
        @variable(nodes[3], operation_b >= 0)
        @objective(nodes[3], Min, 20 * operation_b)
        @linkconstraint(graph, nodes[1][:investment] + nodes[2][:operation_a] >= 5)
        @linkconstraint(graph, nodes[1][:investment] + nodes[3][:operation_b] >= 8)
        Plasmo.apply_partition!(graph, Plasmo.Partition(graph, [1, 2, 3]))
        Plasmo.set_optimizer(graph, HiGHS.Optimizer)
        Plasmo.set_to_node_objectives(graph)

        subgraphs = Plasmo.local_subgraphs(graph)
        for subgraph in subgraphs
            Plasmo.set_to_node_objectives(subgraph)
            Plasmo.set_optimizer(subgraph, solver)
        end
        optimizer = PlasmoBenders.BendersAlgorithm(
            graph,
            subgraphs[1];
            solver = HiGHS.Optimizer,
            multicut = multicut,
        )

        for (index, child) in enumerate(optimizer.solve_order[2:end])
            n_complicating = length(optimizer.comp_vars[child])
            optimizer.primal_iters[child] = zeros(n_complicating, 1)
            optimizer.dual_iters[child] = ones(n_complicating, 1)
            optimizer.phis[child] = [Float64(index)]
        end

        root = optimizer.solve_order[1]
        rows_before = OpenEMPIRE._benders_regularization_row_count(root)
        OpenEMPIRE._add_openempire_benders_cuts!(optimizer)
        rows_added =
            OpenEMPIRE._benders_regularization_row_count(root) - rows_before

        @test rows_added == (multicut ? 2 : 1)
    end
end

@testset "Remote regularization cap cleanup" begin
    graph = Plasmo.RemoteOptiGraph(
        name = :remote_regularization_cleanup_test,
        worker = 1,
    )
    node = Plasmo.add_node(graph)
    second_node = Plasmo.add_node(graph)
    @variable(node, investment >= 0)
    @variable(second_node, auxiliary >= 0)
    @objective(graph, Min, investment + auxiliary)
    JuMP.set_optimizer(graph, HiGHS.Optimizer)
    baseline_rows = OpenEMPIRE._benders_regularization_row_count(graph)
    original_objective = JuMP.objective_function(graph)

    @linkconstraint(graph, _reg_con, original_objective <= 5.0)
    cap_constraint = graph[:_reg_con]
    zero_objective = 0.0 * investment
    OpenEMPIRE._benders_optimize_master!(
        graph;
        objective = zero_objective,
        sense = JuMP.MOI.MIN_SENSE,
    )
    @test JuMP.termination_status(graph) == JuMP.MOI.OPTIMAL

    OpenEMPIRE._benders_restore_regularization_state!(
        graph,
        original_objective,
        JuMP.MOI.MIN_SENSE,
        cap_constraint,
    )
    @test OpenEMPIRE._benders_regularization_row_count(graph) == baseline_rows
    @test JuMP.objective_sense(graph) == JuMP.MOI.MIN_SENSE
    @test JuMP.objective_function(graph) == original_objective
    @test !haskey(graph, :_reg_con)
end

@testset "Load shedding diagnostics" begin
    graph = Plasmo.RemoteOptiGraph(name = :shed_logging_test, worker = myid())
    remote_node = Plasmo.add_node(graph)
    nodes = ["node-a", "node-b"]
    number_of_times = Dict("node-a" => 1, "node-b" => 2)
    @variable(
        remote_node,
        loadShed[n in nodes, t in 1:number_of_times[n]] >= 0,
    )
    @constraint(remote_node, loadShed["node-a", 1] == 2)
    @constraint(remote_node, loadShed["node-b", 1] == 0)
    @constraint(remote_node, loadShed["node-b", 2] == 0)
    @objective(
        remote_node,
        Min,
        7 * loadShed["node-a", 1] +
        3 * loadShed["node-b", 1] +
        5 * loadShed["node-b", 2],
    )
    Plasmo.set_to_node_objectives(graph)
    lgraph = Plasmo.local_graph(graph.graph)
    node = first(Plasmo.all_nodes(lgraph))
    @test !haskey(node, :loadShed)
    @test node[:loadShed] isa JuMP.Containers.SparseAxisArray
    remote_variables = [
        node[:loadShed][index] for index in eachindex(node[:loadShed])
    ]
    direct_variables = [
        Plasmo._convert_proxy_to_local(
            lgraph,
            Plasmo._convert_remote_to_proxy(
                variable.node.remote_graph,
                variable,
            ),
        ) for variable in remote_variables
    ]
    JuMP.set_objective_sense(lgraph, JuMP.MOI.MIN_SENSE)
    JuMP.set_objective_function(
        lgraph,
        7 * direct_variables[1] +
        3 * direct_variables[2] +
        5 * direct_variables[3],
    )
    JuMP.set_optimizer(lgraph, HiGHS.Optimizer)
    JuMP.optimize!(lgraph)

    direct_values = JuMP.value.(direct_variables)
    objective = JuMP.objective_function(lgraph)
    direct_objective_contribution = sum(
        JuMP.coefficient(objective, variable) * value
        for (variable, value) in zip(direct_variables, direct_values);
        init = 0.0,
    )
    diagnostics = OpenEMPIRE._benders_load_shed_diagnostics(lgraph, node)

    @test diagnostics.variable_count == length(direct_variables) == 3
    @test diagnostics.sum ≈ sum(direct_values)
    @test diagnostics.peak ≈ maximum(direct_values)
    @test diagnostics.nonzero_variables == count(value -> value > 1e-8, direct_values)
    @test diagnostics.nonzero_variables == 1
    @test diagnostics.objective_contribution ≈ direct_objective_contribution ≈ 14.0
    @test diagnostics.retrieval_error == ""
    @test diagnostics.objective_error == ""

    failed_contribution, objective_error =
        OpenEMPIRE._benders_load_shed_objective_contribution(
            objective,
            remote_variables,
            direct_values,
        )
    @test ismissing(failed_contribution)
    @test occursin("RemoteVariableRef", objective_error)
    @test diagnostics.sum ≈ sum(direct_values)
    @test diagnostics.nonzero_variables == 1

    zero_graph = Plasmo.OptiGraph()
    zero_node = Plasmo.add_node(zero_graph)
    @variable(
        zero_node,
        loadShed[n in nodes, t in 1:number_of_times[n]] >= 0,
    )
    @objective(
        zero_node,
        Min,
        sum(
            loadShed[n, t]
            for n in nodes
            for t in 1:number_of_times[n]
        ),
    )
    Plasmo.set_to_node_objectives(zero_graph)
    JuMP.set_optimizer(zero_graph, HiGHS.Optimizer)
    JuMP.optimize!(zero_graph)
    zero_diagnostics =
        OpenEMPIRE._benders_load_shed_diagnostics(zero_graph, zero_node)
    @test zero_diagnostics.variable_count == 3
    @test zero_diagnostics.sum == 0.0
    @test zero_diagnostics.peak == 0.0
    @test zero_diagnostics.nonzero_variables == 0
    @test zero_diagnostics.objective_contribution == 0.0
    @test zero_diagnostics.retrieval_error == ""

    empty_graph = Plasmo.OptiGraph()
    empty_node = Plasmo.add_node(empty_graph)
    missing_diagnostics =
        OpenEMPIRE._benders_load_shed_diagnostics(empty_graph, empty_node)
    @test ismissing(missing_diagnostics.variable_count)
    @test ismissing(missing_diagnostics.sum)
    @test ismissing(missing_diagnostics.peak)
    @test ismissing(missing_diagnostics.nonzero_variables)
    @test ismissing(missing_diagnostics.objective_contribution)
    @test !isempty(missing_diagnostics.retrieval_error)
    @test !isempty(missing_diagnostics.objective_error)
end

@testset "Remote Benders master snapshot" begin
            graph = Plasmo.RemoteOptiGraph(name = :logging_test, worker = myid())
            master = Plasmo.add_node(graph)
            Plasmo.set_name(master, :master)

            nodes = ["node-a"]
            generators = ["wind-a"]
            storages = ["battery-a"]
            periods = [2030]
            hubs = ["hub-a"]

            @variable(
                master,
                genInvCap[nodes, generators, periods] >= 0;
                container = OpenEMPIRE.BendersIndexedVarArray,
            )
            @variable(
                master,
                genInstalledCap[nodes, generators, periods] >= 0;
                container = OpenEMPIRE.BendersIndexedVarArray,
            )
            @variable(
                master,
                transmissionInvCap[nodes, nodes, periods] >= 0;
                container = OpenEMPIRE.BendersIndexedVarArray,
            )
            @variable(
                master,
                transmissionInstalledCap[nodes, nodes, periods] >= 0;
                container = OpenEMPIRE.BendersIndexedVarArray,
            )
            @variable(
                master,
                offshoreConvInvCap[hubs, periods] >= 0;
                container = OpenEMPIRE.BendersIndexedVarArray,
            )
            @variable(
                master,
                offshoreConvInstalledCap[hubs, periods] >= 0;
                container = OpenEMPIRE.BendersIndexedVarArray,
            )
            @variable(
                master,
                storPWInvCap[nodes, storages, periods] >= 0;
                container = OpenEMPIRE.BendersIndexedVarArray,
            )
            @variable(
                master,
                storPWInstalledCap[nodes, storages, periods] >= 0;
                container = OpenEMPIRE.BendersIndexedVarArray,
            )
            @variable(
                master,
                storENInvCap[nodes, storages, periods] >= 0;
                container = OpenEMPIRE.BendersIndexedVarArray,
            )
            @variable(
                master,
                storENInstalledCap[nodes, storages, periods] >= 0;
                container = OpenEMPIRE.BendersIndexedVarArray,
            )

            OpenEMPIRE.unsafe_insertvar!(genInvCap, "node-a", "wind-a", 2030)
            OpenEMPIRE.unsafe_insertvar!(genInstalledCap, "node-a", "wind-a", 2030)
            OpenEMPIRE.unsafe_insertvar!(transmissionInvCap, "node-a", "node-a", 2030)
            OpenEMPIRE.unsafe_insertvar!(
                transmissionInstalledCap,
                "node-a",
                "node-a",
                2030,
            )
            OpenEMPIRE.unsafe_insertvar!(offshoreConvInvCap, "hub-a", 2030)
            OpenEMPIRE.unsafe_insertvar!(offshoreConvInstalledCap, "hub-a", 2030)
            OpenEMPIRE.unsafe_insertvar!(
                storPWInvCap,
                "node-a",
                "battery-a",
                2030,
            )
            OpenEMPIRE.unsafe_insertvar!(
                storPWInstalledCap,
                "node-a",
                "battery-a",
                2030,
            )
            OpenEMPIRE.unsafe_insertvar!(
                storENInvCap,
                "node-a",
                "battery-a",
                2030,
            )
            OpenEMPIRE.unsafe_insertvar!(
                storENInstalledCap,
                "node-a",
                "battery-a",
                2030,
            )

            @constraint(master, genInvCap["node-a", "wind-a", 2030] >= 5)
            @objective(master, Min, 10 * genInvCap["node-a", "wind-a", 2030])
            Plasmo.set_to_node_objectives(graph)
            JuMP.set_optimizer(graph, HiGHS.Optimizer)
            OpenEMPIRE._benders_optimize_master!(graph)

            solution_snapshot =
                OpenEMPIRE._benders_master_solution_snapshot(graph, 1)
            rows, investment_cost, theta_value =
                OpenEMPIRE._benders_master_trajectory_snapshot(
                    graph,
                    Plasmo.RemoteVariableRef[],
                    Dict("wind-a" => "wind");
                    solution_snapshot = solution_snapshot,
                    iteration = 1,
                )
            generator_row = only(filter(row -> row.variable == "genInvCap", rows))

            @test length(rows) == 10
            @test generator_row.value ≈ 5.0
            @test generator_row.objective_coefficient ≈ 10.0
            @test generator_row.objective_contribution ≈ 50.0
            @test investment_cost ≈ 50.0
            @test theta_value == 0.0
end
