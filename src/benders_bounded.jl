using Gurobi

const _BOUNDED_WORKER_FORWARD_CACHE = Dict{Int, Tuple{Any, Any}}()
const BENDERS_GUROBI_LOG_ITERATIONS = 50
const BENDERS_MASTER_THREAD_THRESHOLD_SECONDS = 10.0
const BENDERS_SUBPROBLEM_THREADS = 4
const BENDERS_MASTER_THREADS_INITIAL = 1
const BENDERS_MASTER_THREADS_AFTER_THRESHOLD = 4

function _benders_initialization_log(
    phase,
    event;
    worker_id = nothing,
    subproblem = nothing,
    elapsed_seconds = nothing,
    detail = nothing,
)
    timestamp = Dates.format(Dates.now(), dateformat"yyyy-mm-ddTHH:MM:SS.sss")
    fields = ["[$timestamp local] BENDERS_INIT", "phase=$phase", "event=$event"]
    worker_id === nothing || push!(fields, "worker=$worker_id")
    subproblem === nothing || push!(fields, "subproblem=$subproblem")
    elapsed_seconds === nothing ||
        push!(fields, "elapsed_seconds=$(round(elapsed_seconds; digits = 3))")
    detail === nothing || push!(fields, "detail=$detail")
    println(join(fields, " "))
    flush(stdout)
    return nothing
end

function benders_live_log_dir()
    configured = get(ENV, "OPENEMPIRE_LIVE_LOG_DIR", "")
    if !isempty(configured)
        dir = configured
    elseif isdir("/storage")
        dir = joinpath("/storage", "OpenEMPIRE", "benders_live")
    else
        dir = joinpath(pwd(), "benders_live")
    end
    mkpath(joinpath(dir, "gurobi", "master"))
    mkpath(joinpath(dir, "gurobi", "sp"))
    return dir
end

function setup_benders_live_logging(; implementation = "benders")
    dir = benders_live_log_dir()
    ENV["OPENEMPIRE_BENDERS_IMPLEMENTATION"] = implementation
    iterations_file = joinpath(dir, "iterations.csv")
    if !isfile(iterations_file)
        open(iterations_file, "w") do io
            println(
                io,
                "iteration,lower_bound,upper_bound,best_upper_bound,gap," *
                "root_seconds,worker_batch_seconds,worker_solver_seconds," *
                "worker_overhead_seconds,cut_seconds,total_seconds",
            )
        end
    end
    write_benders_live_status("RUNNING"; implementation = implementation)
    return dir
end

function write_benders_live_status(status; implementation = "benders", iteration = nothing)
    dir = benders_live_log_dir()
    implementation = get(
        ENV,
        "OPENEMPIRE_BENDERS_IMPLEMENTATION",
        implementation,
    )
    open(joinpath(dir, "status.txt"), "w") do io
        println(io, status)
        println(io, "implementation=$implementation")
        iteration === nothing || println(io, "iteration=$iteration")
        println(io, "updated=$(Dates.format(now(), dateformat"yyyy-mm-ddTHH:MM:SS"))")
    end
    return nothing
end

function append_benders_live_iteration!(;
    iteration,
    lower_bound,
    upper_bound,
    best_upper_bound,
    gap,
    root_seconds,
    worker_batch_seconds,
    worker_solver_seconds,
    worker_overhead_seconds,
    cut_seconds,
    total_seconds,
)
    dir = benders_live_log_dir()
    open(joinpath(dir, "iterations.csv"), "a") do io
        println(
            io,
            join((
                iteration,
                lower_bound,
                upper_bound,
                best_upper_bound,
                gap,
                root_seconds,
                worker_batch_seconds,
                worker_solver_seconds,
                worker_overhead_seconds,
                cut_seconds,
                total_seconds,
            ), ","),
        )
    end
    write_benders_live_status("RUNNING"; iteration = iteration)
    return nothing
end

function _benders_csv_field(value)
    text = string(value)
    if occursin(',', text) || occursin('"', text) ||
       occursin('\n', text) || occursin('\r', text)
        return "\"" * replace(text, "\"" => "\"\"") * "\""
    end
    return text
end

function append_benders_live_rows!(filename, header, rows)
    path = joinpath(benders_live_log_dir(), filename)
    open(path, "a") do io
        if filesize(path) == 0
            println(io, join(_benders_csv_field.(header), ","))
        end
        for row in rows
            println(io, join(_benders_csv_field.(row), ","))
        end
        flush(io)
    end
    return nothing
end

function _benders_container_key_tuple(key)
    index = hasproperty(key, :I) ? getproperty(key, :I) : key
    return index isa Tuple ? index : (index,)
end

function _benders_collect_master_variable_refs(
    master_node,
    generator_technology,
)
    specifications = (
        (:genInvCap, "investment", "generator", "capacity"),
        (:genInstalledCap, "installed_capacity", "generator", "capacity"),
        (:transmissionInvCap, "investment", "transmission", "line"),
        (:transmissionInstalledCap, "installed_capacity", "transmission", "line"),
        (:offshoreConvInvCap, "investment", "offshore_converter", "converter"),
        (:offshoreConvInstalledCap, "installed_capacity", "offshore_converter", "converter"),
        (:storPWInvCap, "investment", "storage", "power"),
        (:storPWInstalledCap, "installed_capacity", "storage", "power"),
        (:storENInvCap, "investment", "storage", "energy"),
        (:storENInstalledCap, "installed_capacity", "storage", "energy"),
    )
    objective = JuMP.objective_function(master_node)
    variables = Plasmo.RemoteVariableRef[]
    rows = NamedTuple[]

    for (container_name, decision_type, asset_type, capacity_type) in specifications
        container = master_node[container_name]
        for key in keys(container)
            indices = _benders_container_key_tuple(key)
            variable = container[key]
            coefficient = JuMP.coefficient(objective, variable)

            location, asset_id, technology = if asset_type == "generator"
                (string(indices[1]), string(indices[2]),
                 get(generator_technology, string(indices[2]), ""))
            elseif asset_type == "transmission"
                (string(indices[1]) * "->" * string(indices[2]),
                 string(indices[1]) * "->" * string(indices[2]), "")
            elseif asset_type == "storage"
                (string(indices[1]), string(indices[2]), string(indices[2]))
            else
                (string(indices[1]), string(indices[1]), "")
            end

            push!(
                rows,
                (
                    variable = string(container_name),
                    decision_type = decision_type,
                    asset_type = asset_type,
                    capacity_type = capacity_type,
                    strategic_period = string(last(indices)),
                    location = location,
                    technology = technology,
                    asset_id = asset_id,
                    objective_coefficient = coefficient,
                ),
            )
            push!(variables, variable)
        end
    end

    return variables, rows
end

function _benders_master_variable_values(root_object, variables, context)
    values = try
        PlasmoBenders._get_variable_values(root_object, variables)
    catch err
        if err isa Distributed.RemoteException
            throw(
                ErrorException(
                    "$context failed on the remote master: " *
                    sprint(showerror, err),
                ),
            )
        end
        rethrow()
    end
    values isa Distributed.RemoteException &&
        error(
            "$context returned a remote failure: " *
            sprint(showerror, values),
        )
    values isa AbstractVector ||
        error("$context returned values of type $(typeof(values))")
    length(values) == length(variables) ||
        error(
            "$context returned $(length(values)) values for " *
            "$(length(variables)) variables",
        )
    return values
end

function _benders_master_solution_snapshot(root_object, iteration)
    variables = JuMP.all_variables(root_object)
    values = _benders_master_variable_values(
        root_object,
        variables,
        "Master solution snapshot",
    )
    return (
        iteration = iteration,
        values = Dict{Any, Float64}(
            variable => value for (variable, value) in zip(variables, values)
        ),
    )
end

function _benders_snapshot_values(snapshot, variables, iteration, context)
    snapshot.iteration == iteration ||
        error("$context snapshot does not match iteration $iteration")
    values = Float64[]
    for variable in variables
        haskey(snapshot.values, variable) ||
            error("$context variable $variable is missing from the saved master solution")
        push!(values, snapshot.values[variable])
    end
    return values
end

function _benders_master_trajectory_snapshot(
    root_object,
    theta_vars,
    generator_technology;
    solution_snapshot = nothing,
    iteration = nothing,
    master_variables = nothing,
    master_rows = nothing,
)
    if master_variables === nothing && master_rows === nothing
        master_node = root_object[:master]
        variables, rows = _benders_collect_master_variable_refs(
            master_node,
            generator_technology,
        )
    elseif master_variables !== nothing && master_rows !== nothing
        variables = master_variables
        rows = copy(master_rows)
    else
        error("Master trajectory variables and metadata must be provided together")
    end
    isempty(variables) &&
        error("Master trajectory snapshot found no investment or capacity variables")

    all_variables = vcat(variables, theta_vars)
    values = if solution_snapshot === nothing
        _benders_master_variable_values(
            root_object,
            all_variables,
            "Master trajectory snapshot",
        )
    else
        iteration === nothing &&
            error("An iteration is required when using a saved master solution")
        _benders_snapshot_values(
            solution_snapshot,
            all_variables,
            iteration,
            "Master trajectory snapshot",
        )
    end
    variable_count = length(variables)

    investment_cost = 0.0
    for index in eachindex(rows)
        row = rows[index]
        value = values[index]
        contribution =
            row.decision_type == "investment" ?
            row.objective_coefficient * value : 0.0
        investment_cost += contribution
        rows[index] = merge(
            row,
            (value = value, objective_contribution = contribution),
        )
    end

    theta_value = sum(@view values[(variable_count + 1):end]; init = 0.0)
    return rows, investment_cost, theta_value
end

function append_benders_master_trajectory!(
    iteration,
    rows,
    previous_values,
)
    csv_rows = Any[]
    for row in rows
        key = (
            row.variable,
            row.strategic_period,
            row.location,
            row.technology,
            row.asset_id,
        )
        previous = get(previous_values, key, nothing)
        delta = previous === nothing ? "" : row.value - previous
        relative_delta = previous === nothing ? "" :
            abs(delta) / max(abs(previous), abs(row.value), 1.0)
        previous_values[key] = row.value
        push!(
            csv_rows,
            (
                iteration,
                row.variable,
                row.decision_type,
                row.asset_type,
                row.capacity_type,
                row.strategic_period,
                row.location,
                row.technology,
                row.asset_id,
                row.value,
                delta,
                relative_delta,
                row.objective_coefficient,
                row.objective_contribution,
            ),
        )
    end

    append_benders_live_rows!(
        "master_trajectory.csv",
        (
            "iteration",
            "variable",
            "decision_type",
            "asset_type",
            "capacity_type",
            "strategic_period",
            "location",
            "technology",
            "asset_id",
            "value",
            "delta",
            "relative_delta",
            "objective_coefficient",
            "objective_contribution",
        ),
        csv_rows,
    )
    return nothing
end

function benders_master_gurobi_log(iteration)
    dir = joinpath(benders_live_log_dir(), "gurobi", "master")
    mkpath(dir)
    return joinpath(dir, "iter_$(lpad(iteration, 6, '0')).log")
end

function benders_subproblem_gurobi_log(log_dir, subproblem_index, iteration)
    sp_dir = joinpath(
        log_dir,
        "gurobi",
        "sp",
        "SP_$(lpad(subproblem_index, 6, '0'))",
    )
    mkpath(sp_dir)
    return joinpath(sp_dir, "iter_$(lpad(iteration, 6, '0')).log")
end

function _benders_regularization_rhs(lower_bound, best_upper_bound, alpha)
    return max(
        lower_bound + alpha * (best_upper_bound - lower_bound),
        lower_bound,
    )
end

function _benders_regularization_row_count(root_object)
    return JuMP.num_constraints(
        root_object;
        count_variable_in_set_constraints = false,
    )
end

function _benders_optimize_master!(
    root_object;
    objective = nothing,
    sense = JuMP.MOI.MIN_SENSE,
)
    if root_object isa Plasmo.RemoteOptiGraph
        objective_proxy = objective === nothing ?
            nothing :
            Plasmo._convert_remote_to_proxy(root_object, objective)
        return Distributed.remotecall_fetch(
            root_object.worker,
            root_object.graph,
            objective_proxy,
            sense,
        ) do darray, proxied_objective, objective_sense
            local_graph = Plasmo.local_graph(darray)
            if proxied_objective !== nothing
                local_objective = Plasmo._convert_proxy_to_local(
                    local_graph,
                    proxied_objective,
                )
                JuMP.set_objective(
                    local_graph,
                    objective_sense,
                    local_objective,
                )
            end
            JuMP.optimize!(local_graph)
        end
    end

    if objective !== nothing
        JuMP.set_objective(root_object, sense, objective)
    end
    return JuMP.optimize!(root_object)
end

function _benders_restore_regularization_state!(
    root_object,
    original_objective,
    original_sense,
    cap_constraint,
)
    if root_object isa Plasmo.RemoteOptiGraph
        objective_proxy =
            Plasmo._convert_remote_to_proxy(root_object, original_objective)
        edge_proxy = cap_constraint === nothing ?
            nothing :
            Plasmo._convert_remote_to_proxy(
                root_object,
                JuMP.owner_model(cap_constraint),
            )
        constraint_proxy = cap_constraint === nothing ?
            nothing :
            Plasmo._convert_remote_to_proxy(root_object, cap_constraint)
        Distributed.remotecall_fetch(
            root_object.worker,
            root_object.graph,
            objective_proxy,
            original_sense,
            edge_proxy,
            constraint_proxy,
        ) do darray, objective, sense, edge, constraint
            local_graph = Plasmo.local_graph(darray)
            local_objective = Plasmo._convert_proxy_to_local(
                local_graph,
                objective,
            )
            cleanup_errors = Any[]
            try
                JuMP.set_objective(local_graph, sense, local_objective)
            catch err
                push!(cleanup_errors, err)
            end
            if constraint !== nothing
                try
                    local_edge =
                        Plasmo._convert_proxy_to_local(local_graph, edge)
                    local_constraint =
                        Plasmo._convert_proxy_to_local(local_graph, constraint)
                    JuMP.MOI.delete(local_edge, local_constraint)
                catch err
                    push!(cleanup_errors, err)
                end
            end
            isempty(cleanup_errors) || throw(CompositeException(cleanup_errors))
            nothing
        end
    else
        cleanup_errors = Any[]
        try
            JuMP.set_objective(root_object, original_sense, original_objective)
        catch err
            push!(cleanup_errors, err)
        end
        if cap_constraint !== nothing
            try
                JuMP.MOI.delete(
                    JuMP.owner_model(cap_constraint),
                    cap_constraint,
                )
            catch err
                push!(cleanup_errors, err)
            end
        end
        isempty(cleanup_errors) || throw(CompositeException(cleanup_errors))
    end

    if cap_constraint !== nothing
        delete!(JuMP.object_dictionary(root_object), :_reg_con)
        haskey(root_object, :_reg_con) &&
            error("Regularization cap reference remained in the master")
    end
    return nothing
end

function _benders_check_regularization_status(status, primal_status)
    status in (JuMP.MOI.OPTIMAL, JuMP.MOI.LOCALLY_SOLVED) ||
        error("Regularization master solve terminated with status $status")
    primal_status == JuMP.MOI.FEASIBLE_POINT ||
        error(
            "Regularization master solve terminated with status $status " *
            "but returned primal status $primal_status",
        )
    return nothing
end

function _benders_regularize_pass!(optimizer, root_object, rhs)
    haskey(root_object, :_reg_con) &&
        error("Regularization cap was present before the regularization pass")
    get(optimizer.ext, "openempire_regularization_cap_active", false) &&
        error("A regularization cap was still active before the master pass")

    next_objects = optimizer.solve_order_dict[root_object]
    original_objective =
        PlasmoBenders.get_regularize_objective_function(optimizer)[root_object]
    original_sense = JuMP.objective_sense(root_object)
    rows_before = _benders_regularization_row_count(root_object)
    cap_constraint = nothing
    rows_with_cap = rows_before
    optimizer.ext["openempire_regularization_cap_active"] = true

    candidate_objective = NaN
    try
        if rhs != Inf
            @linkconstraint(
                root_object,
                _reg_con,
                original_objective <= rhs,
            )
            cap_constraint = root_object[:_reg_con]
            rows_with_cap = _benders_regularization_row_count(root_object)
            rows_with_cap == rows_before + 1 ||
                error(
                    "Regularization cap added an unexpected number of master rows: " *
                    "before=$rows_before after=$rows_with_cap",
                )
        end

        variable_type = Plasmo.variable_type(optimizer.graph)
        zero_objective = JuMP.GenericAffExpr{Float64, variable_type}(0.0)

        solve_seconds = @elapsed _benders_optimize_master!(
            root_object;
            objective = zero_objective,
            sense = JuMP.MOI.MIN_SENSE,
        )
        optimizer.time_root_problem_solve += solve_seconds
        status = JuMP.termination_status(root_object)
        primal_status = JuMP.primal_status(root_object)
        _benders_check_regularization_status(status, primal_status)

        candidate_objective = JuMP.value(root_object, original_objective)
        objective_without_theta =
            candidate_objective - PlasmoBenders._theta_value(
                optimizer,
                root_object,
            )
        optimizer.subgraph_objectives[root_object] = objective_without_theta
        PlasmoBenders.get_regularize_ubs(optimizer)[root_object] =
            objective_without_theta
        for next_object in next_objects
            comp_vars = optimizer.comp_vars[next_object]
            current_primals =
                PlasmoBenders._get_variable_values(root_object, comp_vars)
            old_primals = optimizer.primal_iters[next_object]
            optimizer.primal_iters[next_object] =
                hcat(old_primals, current_primals)
        end

        if !optimizer.is_MIP && haskey(optimizer.parent_objects, root_object)
            next_duals = PlasmoBenders._get_next_duals(optimizer, root_object)
            dual_iters = optimizer.dual_iters[root_object]
            optimizer.dual_iters[root_object] = hcat(dual_iters, next_duals)
            push!(optimizer.phis[root_object], JuMP.objective_value(root_object))
        end

        optimizer.last_solutions[root_object] =
            PlasmoBenders._get_object_last_solutions(root_object)
        optimizer.ext["openempire_master_solution_snapshot"] =
            _benders_master_solution_snapshot(
                root_object,
                optimizer.current_iter + 1,
            )
    finally
        _benders_restore_regularization_state!(
            root_object,
            original_objective,
            original_sense,
            cap_constraint,
        )
        rows_after = _benders_regularization_row_count(root_object)
        rows_after == rows_before ||
            error(
                "Master row count did not return to its pre-regularization value: " *
                "before=$rows_before after=$rows_after",
            )
        haskey(root_object, :_reg_con) &&
            error("Regularization cap reference remained after cleanup")
        optimizer.ext["openempire_regularization_cap_active"] = false
    end

    return (
        candidate_objective = candidate_objective,
        rows_before = rows_before,
        rows_with_cap = rows_with_cap,
        rows_after = _benders_regularization_row_count(root_object),
        cap_removed = !haskey(root_object, :_reg_con),
    )
end

function _benders_regularize_master!(optimizer, root_object, lower_bound)
    PlasmoBenders.get_regularize_lbs(optimizer)[root_object] = lower_bound
    alpha = PlasmoBenders.get_regularize_param(optimizer)
    best_upper_bound =
        PlasmoBenders.get_regularize_best_ub(optimizer)[root_object]
    rhs = _benders_regularization_rhs(lower_bound, best_upper_bound, alpha)
    original_objective =
        PlasmoBenders.get_regularize_objective_function(optimizer)[root_object]

    pass_result = nothing
    regularization_seconds = @elapsed begin
        pass_result = _benders_regularize_pass!(optimizer, root_object, rhs)
    end
    candidate_objective = pass_result.candidate_objective
    return (
        alpha = alpha,
        rhs = rhs,
        candidate_objective = candidate_objective,
        regularization_seconds = regularization_seconds,
        rows_before = pass_result.rows_before,
        rows_with_cap = pass_result.rows_with_cap,
        rows_after = pass_result.rows_after,
        cap_removed = pass_result.cap_removed,
    )
end

function _add_openempire_benders_cuts!(optimizer)
    if PlasmoBenders.get_multicut(optimizer)
        return PlasmoBenders._add_Benders_cuts!(optimizer)
    end

    for last_object in optimizer.solve_order
        next_objects = optimizer.solve_order_dict[last_object]
        isempty(next_objects) && continue

        variable_type = Plasmo.variable_type(last_object)
        aggregate_rhs = JuMP.GenericAffExpr{Float64, variable_type}(0.0)
        for object in next_objects
            comp_vars = optimizer.comp_vars[object]
            phi = last(optimizer.phis[object])
            primals = optimizer.primal_iters[object][:, end]
            duals = optimizer.dual_iters[object][:, end]

            JuMP.add_to_expression!(aggregate_rhs, phi)
            for index in eachindex(comp_vars)
                JuMP.add_to_expression!(
                    aggregate_rhs,
                    duals[index] * (comp_vars[index] - primals[index]),
                )
            end
        end

        theta_vars = PlasmoBenders._get_theta(optimizer, last_object)
        theta_expression = sum(theta_vars)
        PlasmoBenders._add_cut_constraint!(
            optimizer,
            last_object,
            theta_expression,
            aggregate_rhs,
        )
    end

    return nothing
end

const BENDERS_ENERGY_ADEQUACY_DIAGNOSTIC_HEADER = (
    "iteration",
    "subproblem_index",
    "strategic_period",
    "scenario",
    "representative_period_index",
    "demand_energy_mwh",
    "maximum_generation_energy_mwh",
    "calculated_energy_deficit_mwh",
    "minimum_energy_shortage_mwh",
    "auxiliary_shortage_value_mwh",
    "auxiliary_excess_shortage_mwh",
    "minimum_weighted_cost_per_mwh",
    "weighted_recourse_lower_bound",
    "auxiliary_weighted_contribution",
    "regularization_enabled",
)

function configure_benders_energy_adequacy!(
    optimizer,
    master_node,
    scenario_subproblem_mapping,
    sets,
    par,
    discounter,
)
    root_object = optimizer.solve_order[1]
    child_objects = optimizer.solve_order_dict[root_object]
    theta_vars = optimizer.ext["theta_vars"][root_object]

    length(theta_vars) == length(child_objects) ||
        error("Energy-adequacy theta count does not match the Benders child count")
    isempty(scenario_subproblem_mapping) &&
        error("Energy-adequacy metadata contains no subproblem scenarios")

    theta_indices = Int[mapping[3] for mapping in scenario_subproblem_mapping]
    all(index -> 1 <= index <= length(child_objects), theta_indices) ||
        error("Energy-adequacy metadata references an invalid Benders child")
    sort!(unique(theta_indices)) == collect(eachindex(child_objects)) ||
        error("Energy-adequacy metadata does not cover every Benders child")

    variable_type = Plasmo.variable_type(root_object)
    capacity_variables = variable_type[]
    capacity_variable_indices = Dict{variable_type, Int}()
    records = NamedTuple[]

    for (sp, scenario_index, child_index) in scenario_subproblem_mapping
        representative_periods = collect(repr_periods(sp))
        for (representative_period_index, representative_period) in
            enumerate(representative_periods)
            scenario_count = length(opscenarios(representative_period))
            1 <= scenario_index <= scenario_count ||
                error(
                    "Energy-adequacy scenario index $scenario_index is invalid " *
                    "for representative period $representative_period_index",
                )
            scenario_times = collect(opscenarios(representative_period)[scenario_index])
            isempty(scenario_times) &&
                error("Energy-adequacy representative period has no operational times")

            demand_energy = sum(
                load(par, n, t)
                for n in nodes(sets)
                for t in scenario_times;
                init = 0.0,
            )
            isfinite(demand_energy) && demand_energy >= 0 ||
                error("Energy-adequacy demand must be finite and nonnegative")

            weighted_voll = [
                objective_weight(t, discounter; type = "avg_year") *
                lost_load_cost(par, n, t)
                for n in nodes(sets)
                for t in scenario_times
            ]
            isempty(weighted_voll) &&
                error("Energy-adequacy representative period has no load-cost weights")
            all(isfinite, weighted_voll) ||
                error("Energy-adequacy weighted load-shedding costs must be finite")
            minimum_weighted_cost = minimum(weighted_voll)
            minimum_weighted_cost >= 0 ||
                error("Energy-adequacy weighted load-shedding costs must be nonnegative")

            capacity_terms = NamedTuple[]
            for n in nodes(sets), g in generators(sets, n)
                marginal_costs = [
                    gen_marginal_cost(par, g, t) for t in scenario_times
                ]
                all(isfinite, marginal_costs) &&
                    all(cost -> cost >= 0, marginal_costs) ||
                    error(
                        "Energy-adequacy bounds require finite, nonnegative generation costs",
                    )
                coefficient = sum(
                    gencap_avail(par, n, g, t)
                    for t in scenario_times;
                    init = 0.0,
                )
                coefficient >= 0 ||
                    error("Energy-adequacy generation availability must be nonnegative")
                isfinite(coefficient) ||
                    error("Energy-adequacy generation availability must be finite")
                iszero(coefficient) && continue

                variable = master_node[:genInstalledCap][n, g, sp]
                variable_index = get(capacity_variable_indices, variable, 0)
                if variable_index == 0
                    push!(capacity_variables, variable)
                    variable_index = length(capacity_variables)
                    capacity_variable_indices[variable] = variable_index
                end
                push!(
                    capacity_terms,
                    (variable_index = variable_index, coefficient = coefficient),
                )
            end

            push!(
                records,
                (
                    index = length(records) + 1,
                    theta_index = child_index,
                    subproblem_index = child_index + 1,
                    strategic_period = string(sp),
                    scenario = string(scenario_index),
                    representative_period_index = representative_period_index,
                    demand_energy = demand_energy,
                    minimum_weighted_cost = minimum_weighted_cost,
                    capacity_terms = capacity_terms,
                ),
            )
        end
    end

    isempty(records) &&
        error("Energy-adequacy formulation found no scenario representative periods")

    auxiliary_variables = @variable(
        master_node,
        energy_adequacy_shortage[1:length(records)] >= 0,
    )
    for record in records
        generation_energy = sum(
            term.coefficient * capacity_variables[term.variable_index]
            for term in record.capacity_terms;
            init = 0.0,
        )
        @constraint(
            master_node,
            auxiliary_variables[record.index] >=
            record.demand_energy - generation_energy,
        )
        # A minimum shortage cannot exceed total demand; this also bounds the
        # auxiliary during the zero-objective regularization pass.
        @constraint(
            master_node,
            auxiliary_variables[record.index] <= record.demand_energy,
        )
    end

    if PlasmoBenders.get_multicut(optimizer)
        for child_index in eachindex(child_objects)
            recourse_lower_bound = sum(
                record.minimum_weighted_cost *
                auxiliary_variables[record.index]
                for record in records
                if record.theta_index == child_index;
                init = 0.0,
            )
            @linkconstraint(
                root_object,
                theta_vars[child_index] >= recourse_lower_bound,
            )
        end
    else
        recourse_lower_bound = sum(
            record.minimum_weighted_cost *
            auxiliary_variables[record.index]
            for record in records;
            init = 0.0,
        )
        @linkconstraint(
            root_object,
            sum(theta_vars) >= recourse_lower_bound,
        )
    end

    energy_adequacy = (
        records = records,
        capacity_variables = capacity_variables,
        auxiliary_variables = auxiliary_variables,
    )
    optimizer.ext["energy_adequacy"] = energy_adequacy
    append_benders_live_rows!(
        "energy_adequacy_diagnostics.csv",
        BENDERS_ENERGY_ADEQUACY_DIAGNOSTIC_HEADER,
        Any[],
    )
    return energy_adequacy
end

function append_benders_energy_adequacy_diagnostics!(
    optimizer,
    iteration,
    regularization_enabled,
)
    haskey(optimizer.ext, "energy_adequacy") || return nothing

    root_object = optimizer.solve_order[1]
    data = optimizer.ext["energy_adequacy"]
    all_variables = vcat(data.capacity_variables, data.auxiliary_variables)
    solution_snapshot = get(
        optimizer.ext,
        "openempire_master_solution_snapshot",
        nothing,
    )
    values = if regularization_enabled && solution_snapshot !== nothing
        _benders_snapshot_values(
            solution_snapshot,
            all_variables,
            iteration,
            "Energy-adequacy diagnostics",
        )
    else
        _benders_master_variable_values(
            root_object,
            all_variables,
            "Energy-adequacy diagnostics",
        )
    end

    capacity_count = length(data.capacity_variables)
    rows = Any[]
    for record in data.records
        maximum_generation_energy = sum(
            term.coefficient * values[term.variable_index]
            for term in record.capacity_terms;
            init = 0.0,
        )
        calculated_deficit =
            record.demand_energy - maximum_generation_energy
        minimum_shortage = max(calculated_deficit, 0.0)
        auxiliary_shortage =
            values[capacity_count + record.index]

        push!(
            rows,
            (
                iteration,
                record.subproblem_index,
                record.strategic_period,
                record.scenario,
                record.representative_period_index,
                record.demand_energy,
                maximum_generation_energy,
                calculated_deficit,
                minimum_shortage,
                auxiliary_shortage,
                auxiliary_shortage - minimum_shortage,
                record.minimum_weighted_cost,
                record.minimum_weighted_cost * minimum_shortage,
                record.minimum_weighted_cost * auxiliary_shortage,
                regularization_enabled,
            ),
        )
    end
    append_benders_live_rows!(
        "energy_adequacy_diagnostics.csv",
        BENDERS_ENERGY_ADEQUACY_DIAGNOSTIC_HEADER,
        rows,
    )
    return rows
end

function _benders_local_variable(lgraph, variable)
    if variable isa Plasmo.RemoteVariableRef
        proxy = Plasmo._convert_remote_to_proxy(
            variable.node.remote_graph,
            variable,
        )
        return Plasmo._convert_proxy_to_local(lgraph, proxy)
    elseif variable isa Plasmo.ProxyVariableRef
        return Plasmo._convert_proxy_to_local(lgraph, variable)
    end
    return variable
end

function _benders_load_shed_objective_contribution(objective, variables, values)
    try
        contribution = sum(
            JuMP.coefficient(objective, variable) * value
            for (variable, value) in zip(variables, values);
            init = 0.0,
        )
        return contribution, ""
    catch error
        return missing, sprint(showerror, error)
    end
end

function _benders_load_shed_diagnostics(lgraph, node)
    load_shed = try
        node[:loadShed]
    catch error
        return (
            variable_count = missing,
            sum = missing,
            peak = missing,
            nonzero_variables = missing,
            objective_contribution = missing,
            retrieval_error = sprint(showerror, error),
            objective_error = "not calculated because loadShed retrieval failed",
        )
    end

    remote_variables = try
        [load_shed[index] for index in eachindex(load_shed)]
    catch error
        return (
            variable_count = missing,
            sum = missing,
            peak = missing,
            nonzero_variables = missing,
            objective_contribution = missing,
            retrieval_error = sprint(showerror, error),
            objective_error = "not calculated because loadShed retrieval failed",
        )
    end

    variable_count = length(remote_variables)
    local_variables = try
        [_benders_local_variable(lgraph, variable) for variable in remote_variables]
    catch error
        return (
            variable_count = variable_count,
            sum = missing,
            peak = missing,
            nonzero_variables = missing,
            objective_contribution = missing,
            retrieval_error = sprint(showerror, error),
            objective_error = "not calculated because local variable conversion failed",
        )
    end

    values = try
        JuMP.value.(local_variables)
    catch error
        return (
            variable_count = variable_count,
            sum = missing,
            peak = missing,
            nonzero_variables = missing,
            objective_contribution = missing,
            retrieval_error = sprint(showerror, error),
            objective_error = "not calculated because loadShed values could not be retrieved",
        )
    end

    objective_contribution, objective_error =
        _benders_load_shed_objective_contribution(
            JuMP.objective_function(lgraph),
            local_variables,
            values,
        )

    return (
        variable_count = variable_count,
        sum = sum(values; init = 0.0),
        peak = isempty(values) ? 0.0 : maximum(values),
        nonzero_variables = count(value -> value > 1e-8, values),
        objective_contribution = objective_contribution,
        retrieval_error = "",
        objective_error = objective_error,
    )
end

function _bounded_worker_forward_state(job)
    state = get(_BOUNDED_WORKER_FORWARD_CACHE, job.index, nothing)
    if state === nothing
        job.darray === nothing &&
            error("Missing graph handle when initializing worker subproblem cache")
        job.var_copies === nothing &&
            error("Missing variable proxies when initializing worker subproblem cache")

        localization_start = time()
        _benders_initialization_log(
            "first_iteration_graph_localization",
            "start";
            worker_id = job.worker_id,
            subproblem = job.index,
        )
        lgraph = Plasmo.local_graph(job.darray)
        _benders_initialization_log(
            "first_iteration_graph_localization",
            "complete";
            worker_id = job.worker_id,
            subproblem = job.index,
            elapsed_seconds = time() - localization_start,
        )

        proxy_conversion_start = time()
        _benders_initialization_log(
            "first_iteration_proxy_conversion",
            "start";
            worker_id = job.worker_id,
            subproblem = job.index,
            detail = "variables=$(length(job.var_copies))",
        )
        lvar_copies = Plasmo._convert_proxy_to_local(
            lgraph,
            job.var_copies,
        )
        _benders_initialization_log(
            "first_iteration_proxy_conversion",
            "complete";
            worker_id = job.worker_id,
            subproblem = job.index,
            elapsed_seconds = time() - proxy_conversion_start,
        )
        state = (lgraph, lvar_copies)
        _BOUNDED_WORKER_FORWARD_CACHE[job.index] = state
    end
    return state
end

function _optimize_remote_graph_forward_batch(
    optimizer,
    objects;
    initialize_worker_cache = false,
    subproblem_metadata = Dict{Int, NamedTuple}(),
)
    isempty(objects) && return Any[]

    worker = first(objects).object.worker
    jobs = NamedTuple[]

    for job in objects
        object = job.object
        primal_iters = optimizer.primal_iters[object]
        last_primals = primal_iters[:, size(primal_iters, 2)]

        push!(
            jobs,
            initialize_worker_cache ?
            (
                index = job.index,
                iteration = optimizer.current_iter + 1,
                worker_id = worker,
                darray = job.darray,
                var_copies = job.var_copies,
                last_primals = last_primals,
                strategic_period = get(
                    subproblem_metadata,
                    job.index,
                    (strategic_period = "", scenario = ""),
                ).strategic_period,
                scenario = get(
                    subproblem_metadata,
                    job.index,
                    (strategic_period = "", scenario = ""),
                ).scenario,
            ) :
            (
                index = job.index,
                iteration = optimizer.current_iter + 1,
                worker_id = worker,
                last_primals = last_primals,
                strategic_period = get(
                    subproblem_metadata,
                    job.index,
                    (strategic_period = "", scenario = ""),
                ).strategic_period,
                scenario = get(
                    subproblem_metadata,
                    job.index,
                    (strategic_period = "", scenario = ""),
                ).scenario,
            ),
        )
    end

    add_slacks = PlasmoBenders.get_add_slacks(optimizer)
    feasibility_cuts = PlasmoBenders.get_feasibility_cuts(optimizer)
    is_MIP = PlasmoBenders.get_is_MIP(optimizer)
    live_log_dir = benders_live_log_dir()

    remote_fetch = getfield(Main.Distributed, :remotecall_fetch)
    return remote_fetch(
        worker,
        initialize_worker_cache,
        live_log_dir,
        jobs,
    ) do clear_cache, worker_log_dir, remote_jobs
        clear_cache && empty!(_BOUNDED_WORKER_FORWARD_CACHE)
        results = Any[]

        for job in remote_jobs
            lgraph, lvar_copies = _bounded_worker_forward_state(job)

            JuMP.set_optimizer_attribute(lgraph, "LogToConsole", 0)
            gurobi_log = if job.iteration <= BENDERS_GUROBI_LOG_ITERATIONS
                path = benders_subproblem_gurobi_log(
                    worker_log_dir,
                    job.index,
                    job.iteration,
                )
                JuMP.set_optimizer_attribute(lgraph, "LogFile", path)
                path
            else
                JuMP.set_optimizer_attribute(lgraph, "LogFile", "")
                nothing
            end
            JuMP.fix.(lvar_copies, job.last_primals, force = true)
            t_solve = @elapsed JuMP.optimize!(lgraph)
            if gurobi_log !== nothing
                open(joinpath(dirname(gurobi_log), "latest.txt"), "w") do io
                    println(io, gurobi_log)
                    flush(io)
                end
            end

            feasible = PlasmoBenders._check_termination_status(
                lgraph,
                job.index;
                add_slacks_bool = add_slacks,
                feasibility_cuts_bool = feasibility_cuts,
            )

            if feasibility_cuts && !feasible
                objective = JuMP.dual_objective_value(lgraph)
                duals = is_MIP ? nothing : Float64[
                    JuMP.dual(lgraph, JuMP.FixRef(var))
                    for var in lvar_copies
                ]
            elseif feasible
                objective = JuMP.value(
                    lgraph,
                    JuMP.objective_function(lgraph),
                )
                duals = is_MIP ? nothing : Float64[
                    JuMP.dual(lgraph, JuMP.FixRef(var))
                    for var in lvar_copies
                ]
            else
                error(
                    "Remote Benders subproblem $(job.index) terminated " *
                    "with status $(JuMP.termination_status(lgraph))",
                )
            end

            simplex_iterations = JuMP.MOI.get(
                JuMP.backend(lgraph),
                Gurobi.ModelAttribute("IterCount"),
            )
            work_units = JuMP.MOI.get(
                JuMP.backend(lgraph),
                Gurobi.ModelAttribute("Work"),
            )
            solver_runtime = JuMP.MOI.get(
                JuMP.backend(lgraph),
                Gurobi.ModelAttribute("Runtime"),
            )
            scenario_node = first(Plasmo.all_nodes(lgraph))
            shed_diagnostics =
                _benders_load_shed_diagnostics(lgraph, scenario_node)
            dual_l1 = is_MIP ? 0.0 : sum(abs, duals)
            dual_inf = is_MIP || isempty(duals) ? 0.0 : maximum(abs, duals)

            push!(
                results,
                (
                    job.index,
                    job.strategic_period,
                    job.scenario,
                    feasible,
                    objective,
                    duals,
                    t_solve,
                    simplex_iterations,
                    work_units,
                    solver_runtime,
                    shed_diagnostics.variable_count,
                    shed_diagnostics.sum,
                    shed_diagnostics.peak,
                    shed_diagnostics.nonzero_variables,
                    shed_diagnostics.objective_contribution,
                    shed_diagnostics.retrieval_error,
                    shed_diagnostics.objective_error,
                    dual_l1,
                    dual_inf,
                ),
            )
        end

        results
    end
end

function _benders_remote_graph_groups(graphs)
    groups = Dict{Int, Vector{Any}}()
    for graph in graphs
        push!(get!(groups, graph.worker, Any[]), graph)
    end
    return groups
end

function create_parallel_distributed_benders_algorithm(
    graph::Plasmo.RemoteOptiGraph,
    root_object::Plasmo.RemoteOptiGraph;
    solver,
    max_iters::Int,
    tol::Float64,
    multicut::Bool,
    regularize::Bool,
    regularize_param::Real,
    warm_start::Bool,
)
    root_object in Plasmo.local_subgraphs(graph) ||
        error("root_object is not defined in the graph")

    for (index, subgraph) in enumerate(Plasmo.local_subgraphs(graph))
        JuMP.objective_sense(subgraph) == JuMP.MOI.MIN_SENSE ||
            error("Benders subgraph $index must have a minimization objective")
    end

    println("Initializing BendersAlgorithm with worker-parallel setup...")
    flush(stdout)
    initialization_start = time()
    _benders_initialization_log("benders_constructor_internal", "start")

    optimizer_type = PlasmoBenders.BendersAlgorithm{
        typeof(graph),
        Plasmo.variable_type(graph),
    }
    optimizer = optimizer_type()
    optimizer.graph = graph
    optimizer.root_object = root_object
    optimizer.max_iters = max_iters
    optimizer.time_limit = Inf
    optimizer.tol = tol
    optimizer.M = 0.0
    optimizer.feasibility_map[root_object] = true

    optimizer.options.strengthened = false
    optimizer.options.multicut = multicut
    optimizer.options.feasibility_cuts = false
    optimizer.options.regularize = regularize
    optimizer.options.sequential_backward_pass = false
    optimizer.options.parallelize_benders = false
    optimizer.options.parallelize_forward = false
    optimizer.options.parallelize_backward = false
    optimizer.options.add_slacks = false
    optimizer.options.warm_start = warm_start && !regularize
    optimizer.options.relaxed_init_cuts = false
    optimizer.options.regularize_param = regularize_param

    regularize && !(0 <= regularize_param <= 1) &&
        error("regularize_param must be in [0, 1]")

    JuMP.set_optimizer(graph, solver)
    subgraphs = PlasmoBenders._get_objects(graph)
    worker_groups = _benders_remote_graph_groups(subgraphs)

    worker_is_mip = Dict{Int, Bool}()
    @sync for (worker_id, worker_subgraphs) in worker_groups
        @async begin
            worker_optimizer_setup_start = time()
            _benders_initialization_log(
                "benders_worker_optimizer_setup",
                "start";
                worker_id,
                detail = "subgraphs=$(length(worker_subgraphs))",
            )
            worker_mip = false
            for subgraph in worker_subgraphs
                JuMP.set_optimizer(subgraph, solver)
                JuMP.set_optimizer_attribute(
                    subgraph,
                    "Threads",
                    subgraph == root_object ?
                    BENDERS_MASTER_THREADS_INITIAL :
                    BENDERS_SUBPROBLEM_THREADS,
                )
                subgraph == root_object && continue
                worker_mip |= PlasmoBenders._check_is_MIP(subgraph)
            end
            worker_is_mip[worker_id] = worker_mip
            _benders_initialization_log(
                "benders_worker_optimizer_setup",
                "complete";
                worker_id,
                elapsed_seconds = time() - worker_optimizer_setup_start,
            )
        end
    end
    optimizer.is_MIP = any(values(worker_is_mip))

    node_type = Plasmo.node_type(graph)
    node_to_graph = Dict{node_type, typeof(graph)}()
    worker_node_maps = Dict{Int, Dict{node_type, typeof(graph)}}()
    @sync for (worker_id, worker_subgraphs) in worker_groups
        @async begin
            worker_node_map_start = time()
            worker_node_map = Dict{node_type, typeof(graph)}()
            for subgraph in worker_subgraphs, node in Plasmo.all_nodes(subgraph)
                worker_node_map[node] = subgraph
            end
            worker_node_maps[worker_id] = worker_node_map
            _benders_initialization_log(
                "benders_worker_node_mapping",
                "complete";
                worker_id,
                elapsed_seconds = time() - worker_node_map_start,
                detail = "nodes=$(length(worker_node_map))",
            )
        end
    end
    for worker_node_map in values(worker_node_maps)
        merge!(node_to_graph, worker_node_map)
    end

    edge_type = Plasmo.edge_type(graph)
    optimizer.ext["node_to_graph"] = node_to_graph
    optimizer.ext["theta_vars"] = Dict{typeof(graph), Vector{Plasmo.variable_type(graph)}}()
    optimizer.ext["is_overlapped"] = false
    optimizer.ext["incident_edges"] = Dict{typeof(graph), Vector{edge_type}}()
    optimizer.ext["incident_edges"][root_object] =
        Plasmo.incident_edges(optimizer, graph, root_object)

    root_setup_start = time()
    _benders_initialization_log("benders_root_setup", "start")
    push!(optimizer.solve_order, root_object)
    optimizer.subgraph_objectives[root_object] = 0.0
    PlasmoBenders._add_second_object!(optimizer, false)
    _benders_initialization_log(
        "benders_root_setup",
        "complete";
        elapsed_seconds = time() - root_setup_start,
    )

    solve_order_start = time()
    while !isempty(optimizer.ext["search_next"])
        frontier = copy(optimizer.ext["search_next"])
        frontier_groups = _benders_remote_graph_groups(frontier)

        worker_edges = Dict{Int, Dict{typeof(graph), Vector{edge_type}}}()
        @sync for (worker_id, worker_subgraphs) in frontier_groups
            @async begin
                edge_scan_start = time()
                edges_by_subgraph = Dict{typeof(graph), Vector{edge_type}}()
                for subgraph in worker_subgraphs
                    edges_by_subgraph[subgraph] =
                        Plasmo.incident_edges(optimizer, graph, subgraph)
                end
                worker_edges[worker_id] = edges_by_subgraph
                _benders_initialization_log(
                    "benders_worker_edge_discovery",
                    "complete";
                    worker_id,
                    elapsed_seconds = time() - edge_scan_start,
                    detail = "subgraphs=$(length(worker_subgraphs))",
                )
            end
        end
        for edges_by_subgraph in values(worker_edges), (subgraph, edges) in edges_by_subgraph
            optimizer.ext["incident_edges"][subgraph] = edges
        end

        @sync for (worker_id, worker_subgraphs) in frontier_groups
            @async begin
                for subgraph in worker_subgraphs
                    parent = optimizer.parent_objects[subgraph]
                    optimizer.subgraph_objectives[subgraph] = 0.0
                    copy_setup_start = time()
                    _benders_initialization_log(
                        "benders_complicating_variable_setup",
                        "start";
                        worker_id,
                        subproblem = findfirst(==(subgraph), subgraphs),
                    )
                    PlasmoBenders._add_complicating_variables!(
                        optimizer,
                        parent,
                        subgraph,
                        false,
                        optimizer.options.slack_penalty,
                    )
                    optimizer.feasibility_map[subgraph] = true
                    _benders_initialization_log(
                        "benders_complicating_variable_setup",
                        "complete";
                        worker_id,
                        subproblem = findfirst(==(subgraph), subgraphs),
                        elapsed_seconds = time() - copy_setup_start,
                        detail = "complicating_variables=$(length(optimizer.comp_vars[subgraph]))",
                    )
                end
            end
        end

        for subgraph in frontier
            PlasmoBenders._add_next_object!(
                optimizer,
                optimizer.parent_objects[subgraph],
                subgraph,
                false,
            )
        end
    end
    _benders_initialization_log(
        "benders_solve_order_setup",
        "complete";
        elapsed_seconds = time() - solve_order_start,
        detail = "subproblems=$(length(optimizer.solve_order) - 1)",
    )

    PlasmoBenders._check_two_stage_tree(optimizer)
    length(intersect(PlasmoBenders._get_objects(optimizer), optimizer.solve_order)) ==
        length(PlasmoBenders._get_objects(optimizer)) ||
        error("Benders solve order does not cover every graph subproblem")

    worker_variable_data = Dict{Int, Dict{typeof(graph), Any}}()
    @sync for (worker_id, worker_subgraphs) in worker_groups
        @async begin
            variable_indexing_start = time()
            subgraph_data = Dict{typeof(graph), Any}()
            for subgraph in worker_subgraphs
                variables = JuMP.all_variables(subgraph)
                binary = PlasmoBenders._get_binary_bool_vector(subgraph)
                integer = PlasmoBenders._get_integer_bool_vector(subgraph)
                subgraph_data[subgraph] = (variables, binary, integer)
            end
            worker_variable_data[worker_id] = subgraph_data
            _benders_initialization_log(
                "benders_worker_variable_indexing",
                "complete";
                worker_id,
                elapsed_seconds = time() - variable_indexing_start,
                detail = "subgraphs=$(length(subgraph_data))",
            )
        end
    end

    variable_data = Dict{typeof(graph), Any}()
    for subgraph_data in values(worker_variable_data)
        merge!(variable_data, subgraph_data)
    end
    for subgraph in optimizer.solve_order
        variables, binary, integer = variable_data[subgraph]
        variable_solution_map = Dict{Plasmo.variable_type(graph), Int}()
        binary_map = Dict{Plasmo.variable_type(graph), Float64}()
        integer_map = Dict{Plasmo.variable_type(graph), Float64}()
        for (index, variable) in enumerate(variables)
            variable_solution_map[variable] = index
            optimizer.var_to_graph_map[variable] = subgraph
            binary[index] && (binary_map[variable] = 0.0)
            integer[index] && (integer_map[variable] = 0.0)
        end
        optimizer.var_solution_map[subgraph] = variable_solution_map
        optimizer.binary_map[subgraph] = binary_map
        optimizer.integer_map[subgraph] = integer_map
        optimizer.last_solutions[subgraph] = zeros(length(variables))
    end

    if regularize
        PlasmoBenders._construct_regularize!(optimizer)
    end

    optimizer.time_init += time() - initialization_start
    println("BendersAlgorithm initialized with worker-parallel setup.")
    _benders_initialization_log(
        "benders_constructor_internal",
        "complete";
        elapsed_seconds = time() - initialization_start,
        detail = "recorded_time_init=$(round(optimizer.time_init; digits = 3))",
    )
    return optimizer
end

function run_benders_by_worker!(
    optimizer;
    output = true,
    run_gc = false,
    subproblem_metadata = Dict{Int, NamedTuple}(),
    generator_technology = Dict{String, String}(),
)
    optimizer.is_MIP &&
        error("run_benders_by_worker! currently supports linear Benders models only")

    bounded_timings = NamedTuple[]
    optimizer.ext["bounded_iteration_timings"] = bounded_timings
    optimizer.ext["bounded_subproblem_diagnostics"] = Any[]
    previous_values = Dict{NTuple{5, String}, Float64}()
    regularization_enabled = PlasmoBenders.get_regularize(optimizer)
    master_threads_increased = false
    regularization_alpha = regularization_enabled ?
        PlasmoBenders.get_regularize_param(optimizer) : missing

    worker_groups = Dict{Int, Vector{NamedTuple}}()
    for index in 2:length(optimizer.solve_order)
        object = optimizer.solve_order[index]
        comp_vars = optimizer.comp_vars[object]
        var_copy_map = optimizer.var_copy_map[object]
        var_copies = [var_copy_map[var] for var in comp_vars]
        proxy_copies = Plasmo._convert_remote_to_proxy(object, var_copies)

        push!(
            get!(worker_groups, object.worker, NamedTuple[]),
            (
                index = index,
                object = object,
                darray = object.graph,
                var_copies = proxy_copies,
            ),
        )
    end

    while optimizer.current_iter < optimizer.max_iters
        iteration_start = time()
        if optimizer.current_iter == 0
            _benders_initialization_log("first_benders_iteration", "start")
        end

        if regularization_enabled
            PlasmoBenders._init_regularize_bounds!(optimizer)
        end

        root_object = optimizer.solve_order[1]
        root_start = time()
        root_iteration = optimizer.current_iter + 1
        get(optimizer.ext, "openempire_regularization_cap_active", false) &&
            error("A regularization cap remained active before the ordinary master solve")
        haskey(root_object, :_reg_con) &&
            error("A regularization cap reference remained before the ordinary master solve")
        master_rows_before_solve =
            _benders_regularization_row_count(root_object)
        expected_master_rows =
            get(optimizer.ext, "openempire_expected_master_rows", nothing)
        if expected_master_rows !== nothing &&
           master_rows_before_solve != expected_master_rows
            error(
                "Master row count changed outside permanent cut generation: " *
                "expected=$expected_master_rows actual=$master_rows_before_solve",
            )
        end
        master_trajectory_variables, master_trajectory_rows =
            _benders_collect_master_variable_refs(
                root_object[:master],
                generator_technology,
            )
        JuMP.set_optimizer_attribute(
            root_object,
            "LogToConsole",
            0,
        )
        if root_iteration <= BENDERS_GUROBI_LOG_ITERATIONS
            path = benders_master_gurobi_log(root_iteration)
            JuMP.set_optimizer_attribute(root_object, "LogFile", path)
        else
            JuMP.set_optimizer_attribute(root_object, "LogFile", "")
        end
        _benders_optimize_master!(root_object)
        root_solve_time = time() - root_start
        optimizer.time_root_problem_solve += root_solve_time

        PlasmoBenders._check_termination_status(
            root_object,
            1;
            add_slacks_bool = PlasmoBenders.get_add_slacks(optimizer),
            feasibility_cuts_bool = PlasmoBenders.get_feasibility_cuts(optimizer),
        )

        root_objective = JuMP.objective_value(root_object)
        lower_bound = root_objective
        PlasmoBenders._save_subproblem_objective!(optimizer, root_object)
        regularization_rhs = missing
        regularization_seconds = 0.0
        regularized_master_objective = root_objective
        regularization_rows_before = missing
        regularization_rows_with_cap = missing
        regularization_rows_after = missing
        regularization_cap_removed = missing
        if regularization_enabled
            regularization = _benders_regularize_master!(
                optimizer,
                root_object,
                lower_bound,
            )
            regularization_rhs = regularization.rhs
            regularization_seconds = regularization.regularization_seconds
            regularized_master_objective = regularization.candidate_objective
            regularization_rows_before = regularization.rows_before
            regularization_rows_with_cap = regularization.rows_with_cap
            regularization_rows_after = regularization.rows_after
            regularization_cap_removed = regularization.cap_removed
        end

        append_benders_energy_adequacy_diagnostics!(
            optimizer,
            root_iteration,
            regularization_enabled,
        )

        master_solution_snapshot = if regularization_enabled
            snapshot = get(
                optimizer.ext,
                "openempire_master_solution_snapshot",
                nothing,
            )
            snapshot === nothing &&
                error("Regularized master solution snapshot was not captured")
            snapshot.iteration == root_iteration ||
                error("Saved master solution does not match the current iteration")
            snapshot
        else
            nothing
        end
        master_rows, investment_cost, theta_value =
            _benders_master_trajectory_snapshot(
                root_object,
                optimizer.ext["theta_vars"][root_object],
                generator_technology;
                solution_snapshot = master_solution_snapshot,
                iteration = root_iteration,
                master_variables = master_trajectory_variables,
                master_rows = master_trajectory_rows,
            )
        append_benders_master_trajectory!(
            root_iteration,
            master_rows,
            previous_values,
        )

        for object in optimizer.solve_order_dict[root_object]
            if !regularization_enabled
                comp_vars = optimizer.comp_vars[object]
                primals = PlasmoBenders._get_variable_values(root_object, comp_vars)
                optimizer.primal_iters[object] = reshape(copy(primals), :, 1)
            end
        end
        if !regularization_enabled
            optimizer.last_solutions[root_object] =
                PlasmoBenders._get_object_last_solutions(root_object)
        end

        worker_timings = Dict{Int, NamedTuple}()
        worker_batch_start = time()

        @sync for (worker_id, objects) in worker_groups
            @async begin
                worker_start = time()
                results = _optimize_remote_graph_forward_batch(
                    optimizer,
                    objects,
                    initialize_worker_cache = optimizer.current_iter == 0,
                    subproblem_metadata = subproblem_metadata,
                )
                worker_wall_seconds = time() - worker_start
                worker_solver_seconds = sum(result[7] for result in results)
                worker_timings[worker_id] = (
                    wall_seconds = worker_wall_seconds,
                    solver_seconds = worker_solver_seconds,
                    overhead_seconds = max(
                        worker_wall_seconds - worker_solver_seconds,
                        0.0,
                    ),
                )

                for (
                    index,
                    strategic_period,
                    scenario,
                    feasible,
                    objective,
                    duals,
                    solve_time,
                    simplex_iterations,
                    work_units,
                    solver_runtime,
                    shed_variable_count,
                    shed_sum,
                    shed_peak,
                    shed_nonzero,
                    shed_objective_contribution,
                    shed_retrieval_error,
                    shed_objective_error,
                    dual_l1,
                    dual_inf,
                ) in results
                    object = optimizer.solve_order[index]

                    optimizer.time_subproblem_solves += solve_time
                    optimizer.feasibility_map[object] = feasible
                    optimizer.subgraph_objectives[object] =
                        feasible ? objective : Inf

                    if regularization_enabled
                        optimizer.dual_iters[object] = hcat(
                            optimizer.dual_iters[object],
                            reshape(copy(duals), :, 1),
                        )
                        if feasible
                            PlasmoBenders.get_regularize_lbs(optimizer)[object] =
                                objective
                            PlasmoBenders.get_regularize_ubs(optimizer)[object] =
                                objective
                        else
                            PlasmoBenders.get_regularize_lbs(optimizer)[object] =
                                -Inf
                            PlasmoBenders.get_regularize_ubs(optimizer)[object] =
                                Inf
                        end
                    else
                        optimizer.dual_iters[object] = reshape(copy(duals), :, 1)
                    end
                    push!(optimizer.phis[object], objective)

                    push!(
                        get!(optimizer.ext, "bounded_subproblem_diagnostics", Any[]),
                        (
                            iteration = root_iteration,
                            subproblem_index = index,
                            strategic_period = strategic_period,
                            scenario = scenario,
                            feasible = feasible,
                            objective = objective,
                            solve_seconds = solve_time,
                            solver_runtime = solver_runtime,
                            simplex_iterations = simplex_iterations,
                            work_units = work_units,
                            load_shed_variable_count = shed_variable_count,
                            load_shed_sum = shed_sum,
                            load_shed_peak = shed_peak,
                            load_shed_nonzero_variables = shed_nonzero,
                            load_shed_objective_contribution =
                                shed_objective_contribution,
                            load_shed_retrieval_error = shed_retrieval_error,
                            load_shed_objective_error = shed_objective_error,
                            dual_l1 = dual_l1,
                            dual_inf = dual_inf,
                        ),
                    )
                end
            end
        end

        diagnostic_rows = Any[]
        for diagnostics in optimizer.ext["bounded_subproblem_diagnostics"]
            diagnostics.iteration == root_iteration || continue
            push!(
                diagnostic_rows,
                (
                    diagnostics.iteration,
                    diagnostics.subproblem_index,
                    diagnostics.strategic_period,
                    diagnostics.scenario,
                    diagnostics.feasible,
                    diagnostics.objective,
                    diagnostics.solve_seconds,
                    diagnostics.solver_runtime,
                    diagnostics.simplex_iterations,
                    diagnostics.work_units,
                    diagnostics.load_shed_variable_count,
                    diagnostics.load_shed_sum,
                    diagnostics.load_shed_peak,
                    diagnostics.load_shed_nonzero_variables,
                    diagnostics.load_shed_objective_contribution,
                    diagnostics.load_shed_retrieval_error,
                    diagnostics.load_shed_objective_error,
                    diagnostics.dual_l1,
                    diagnostics.dual_inf,
                ),
            )
        end
        append_benders_live_rows!(
            "subproblem_diagnostics.csv",
            (
                "iteration",
                "subproblem_index",
                "strategic_period",
                "scenario",
                "feasible",
                "objective",
                "solve_seconds",
                "solver_runtime",
                "simplex_iterations",
                "work_units",
                "load_shed_variable_count",
                "load_shed_sum",
                "load_shed_peak",
                "load_shed_nonzero_variables",
                "load_shed_objective_contribution",
                "load_shed_retrieval_error",
                "load_shed_objective_error",
                "dual_l1",
                "dual_inf",
            ),
            diagnostic_rows,
        )
        filter!(
            diagnostics -> diagnostics.iteration != root_iteration,
            optimizer.ext["bounded_subproblem_diagnostics"],
        )

        worker_batch_wall_seconds = time() - worker_batch_start
        worker_solver_seconds = sum(
            timing.solver_seconds for timing in values(worker_timings)
        )
        worker_overhead_seconds = max(
            worker_batch_wall_seconds - worker_solver_seconds,
            0.0,
        )

        upper_bound = sum(
            optimizer.subgraph_objectives[object]
            for object in optimizer.solve_order
        )
        if upper_bound < optimizer.best_upper_bound ||
           isempty(optimizer.upper_bounds)
            optimizer.best_upper_bound = upper_bound
        end

        rows_before_cut_generation =
            _benders_regularization_row_count(root_object)
        cut_start = time()
        _add_openempire_benders_cuts!(optimizer)
        cut_seconds = time() - cut_start
        rows_after_cut_generation =
            _benders_regularization_row_count(root_object)
        permanent_rows_added =
            rows_after_cut_generation - rows_before_cut_generation
        permanent_rows_added >= 0 ||
            error("Permanent cut generation unexpectedly removed master rows")
        optimizer.ext["openempire_expected_master_rows"] =
            rows_after_cut_generation

        push!(optimizer.lower_bounds, lower_bound)
        push!(optimizer.upper_bounds, upper_bound)
        iteration_seconds = time() - root_start
        push!(optimizer.time_iterations, iteration_seconds)
        optimizer.current_iter += 1
        if optimizer.current_iter == 1
            _benders_initialization_log(
                "first_benders_iteration",
                "complete";
                elapsed_seconds = time() - iteration_start,
            )
        end

        push!(
            bounded_timings,
            (
                iteration = optimizer.current_iter,
                total_seconds = iteration_seconds,
                root_seconds = root_solve_time,
                worker_batch_seconds = worker_batch_wall_seconds,
                worker_solver_seconds = worker_solver_seconds,
                worker_overhead_seconds = worker_overhead_seconds,
                cut_seconds = cut_seconds,
                regularization_seconds = regularization_seconds,
                workers = worker_timings,
            ),
        )

        gap = if optimizer.best_upper_bound != 0
            abs((optimizer.best_upper_bound - lower_bound) / optimizer.best_upper_bound)
        else
            abs(optimizer.best_upper_bound - lower_bound)
        end

        append_benders_live_iteration!(
            iteration = optimizer.current_iter,
            lower_bound = lower_bound,
            upper_bound = upper_bound,
            best_upper_bound = optimizer.best_upper_bound,
            gap = gap,
            root_seconds = root_solve_time,
            worker_batch_seconds = worker_batch_wall_seconds,
            worker_solver_seconds = worker_solver_seconds,
            worker_overhead_seconds = worker_overhead_seconds,
            cut_seconds = cut_seconds,
            total_seconds = iteration_seconds,
        )
        append_benders_live_rows!(
            "master_iteration_summary.csv",
            (
                "iteration",
                "master_objective",
                "investment_cost",
                "theta_sum",
                "master_variable_rows",
                "lower_bound",
                "upper_bound",
                "best_upper_bound",
                "regularization_enabled",
                "regularization_param",
                "regularization_cap_active",
                "regularization_rhs",
                "regularization_seconds",
                "regularized_master_objective",
                "master_rows_before_solve",
                "regularization_rows_before",
                "regularization_rows_with_cap",
                "regularization_rows_after",
                "regularization_cap_removed",
                "master_rows_before_cut_generation",
                "permanent_rows_added",
                "master_rows_after_cut_generation",
            ),
            [(
                optimizer.current_iter,
                root_objective,
                investment_cost,
                theta_value,
                length(master_rows),
                lower_bound,
                upper_bound,
                optimizer.best_upper_bound,
                regularization_enabled,
                regularization_alpha,
                regularization_enabled && isfinite(regularization_rhs),
                regularization_rhs,
                regularization_seconds,
                regularized_master_objective,
                master_rows_before_solve,
                regularization_rows_before,
                regularization_rows_with_cap,
                regularization_rows_after,
                regularization_cap_removed,
                rows_before_cut_generation,
                permanent_rows_added,
                rows_after_cut_generation,
            )],
        )

        if !master_threads_increased &&
           root_solve_time >= BENDERS_MASTER_THREAD_THRESHOLD_SECONDS
            JuMP.set_optimizer_attribute(
                root_object,
                "Threads",
                BENDERS_MASTER_THREADS_AFTER_THRESHOLD,
            )
            master_threads_increased = true
            @info "Increasing master Gurobi threads for subsequent iterations" iteration = optimizer.current_iter root_solve_seconds = root_solve_time threads = BENDERS_MASTER_THREADS_AFTER_THRESHOLD
        end

        if output
            regularization_output = regularization_enabled ?
                "REG=$(round(regularization_seconds; digits=3))s " : ""
            println(
                "Benders iteration=$(optimizer.current_iter) ",
                "MP=$(round(root_solve_time; digits=3))s ",
                "SP=$(round(worker_batch_wall_seconds; digits=3))s ",
                "LB=$(round(lower_bound; digits=6)) ",
                "UB=$(round(optimizer.best_upper_bound; digits=6)) ",
                "gap=$(round(gap; digits=8)) ",
                regularization_output,
                "cuts=$(round(cut_seconds; digits=3))s ",
                "total=$(round(iteration_seconds; digits=3))s",
            )
            flush(stdout)
        end

        run_gc && GC.gc()

        if gap < optimizer.tol
            optimizer.objective_value = optimizer.best_upper_bound
            optimizer.status = PlasmoBenders.MOI.OPTIMAL
            println("Optimal Solution Found!")
            return nothing
        end

        if sum(optimizer.time_iterations) > optimizer.time_limit
            optimizer.objective_value = upper_bound
            optimizer.status = PlasmoBenders.MOI.TIME_LIMIT
            return nothing
        end
    end

    optimizer.objective_value = optimizer.best_upper_bound
    optimizer.status = PlasmoBenders.MOI.ITERATION_LIMIT
    return nothing
end
