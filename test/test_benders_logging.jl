using Distributed
using HiGHS
using JuMP
using Plasmo
using PlasmoBenders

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

@testset "Benders regularization objective cap" begin
    @test OpenEMPIRE._benders_regularization_rhs(10.0, 30.0, 0.5) ≈ 20.0
    @test OpenEMPIRE._benders_regularization_rhs(10.0, Inf, 0.5) == Inf
    @test OpenEMPIRE._benders_regularization_rhs(10.0, 8.0, 0.5) == 10.0
    @test OpenEMPIRE._benders_regularization_rhs(10.0, 30.0, 0.0) ≈ 10.0
    @test OpenEMPIRE._benders_regularization_rhs(10.0, 30.0, 1.0) ≈ 30.0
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

    first_pass =
        OpenEMPIRE._benders_regularize_master!(optimizer, root, lower_bound)
    @test isinf(first_pass.rhs)
    @test first_pass.alpha == 0.5
    @test PlasmoBenders.get_regularize_lbs(optimizer)[root] == lower_bound

    PlasmoBenders.get_regularize_best_ub(optimizer)[root] = lower_bound + 20
    PlasmoBenders._save_subproblem_objective!(optimizer, root)
    capped_pass =
        OpenEMPIRE._benders_regularize_master!(optimizer, root, lower_bound)
    @test capped_pass.rhs ≈ lower_bound + 10
    @test capped_pass.candidate_objective <= capped_pass.rhs + 1e-8
    @test JuMP.objective_sense(root) == JuMP.MOI.MIN_SENSE
    @test !haskey(root, :_reg_con)
    for subproblem in optimizer.solve_order[2:end]
        saved_primals = optimizer.primal_iters[subproblem][:, end]
        candidate_primals = PlasmoBenders._get_variable_values(
            root,
            optimizer.comp_vars[subproblem],
        )
        @test saved_primals ≈ candidate_primals
    end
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
            JuMP.optimize!(graph)

            rows, investment_cost, theta_value =
                OpenEMPIRE._benders_master_trajectory_snapshot(
                    graph,
                    Plasmo.RemoteVariableRef[],
                    Dict("wind-a" => "wind"),
                )
            generator_row = only(filter(row -> row.variable == "genInvCap", rows))

            @test length(rows) == 10
            @test generator_row.value ≈ 5.0
            @test generator_row.objective_coefficient ≈ 10.0
            @test generator_row.objective_contribution ≈ 50.0
            @test investment_cost ≈ 50.0
            @test theta_value == 0.0
end
