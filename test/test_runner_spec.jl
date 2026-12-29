include(joinpath(@__DIR__, "..", "scripts", "run_julia_empire.jl"))

function _runner_spec_error(f)
    try
        f()
    catch err
        return err
    end
    return nothing
end

function test_gurobi_numeric_attribute_parsing()
    config = Dict{String, Any}(
        "solver_method" => 2,
        "solver_crossover" => 1,
        "solver_presolve" => 2,
        "solver_feasibilitytol" => 1e-8,
        "solver_barconvtol" => "1e-7",
    )
    options = _parse_args([
        "--gurobi-crossover=0",
        "--gurobi-presolve=1",
        "--gurobi-feasibility-tol=1e-9",
        "--gurobi-bar-conv-tol=1e-8",
    ])

    @test _optimizer_attributes("Gurobi", config, options) == (
        "Method" => 2,
        "Crossover" => 0,
        "Presolve" => 1,
        "FeasibilityTol" => 1e-9,
        "BarConvTol" => 1e-8,
    )
    @test_throws ArgumentError _optional_float("not-a-number", "FeasibilityTol")
    @test_throws ArgumentError _parse_args(["--gurobi-preslove=1"])

    return nothing
end

function test_resolve_julia_run_spec()
    full_hydrogen_config = YAML.load_file(
        joinpath(@__DIR__, "..", "config", "run_int_full_hydrogen.yaml"),
    )
    @test full_hydrogen_config["forecast_horizon_year"] == 2055
    @test full_hydrogen_config["number_of_scenarios"] == 5
    @test full_hydrogen_config["length_of_regular_season"] == 168
    @test full_hydrogen_config["natural_gas"] === true
    @test full_hydrogen_config["hydrogen"] === true
    full_hydrogen_attributes = _optimizer_attributes(
        "Gurobi",
        full_hydrogen_config,
        Dict(
            "gurobi-method" => "",
            "gurobi-crossover" => "",
            "gurobi-presolve" => "",
            "gurobi-feasibility-tol" => "",
            "gurobi-bar-conv-tol" => "",
        ),
    )
    @test full_hydrogen_attributes == (
        "Method" => 2,
        "Crossover" => 0,
        "Presolve" => 1,
        "NumericFocus" => 1,
        "BarHomogeneous" => 1,
        "FeasibilityTol" => 1.0e-9,
        "BarConvTol" => 1.0e-8,
    )

    full_industry_config = YAML.load_file(
        joinpath(@__DIR__, "..", "config", "run_int_full_industry.yaml"),
    )
    full_industry_attributes = _optimizer_attributes(
        "Gurobi",
        full_industry_config,
        Dict(
            "gurobi-method" => "",
            "gurobi-crossover" => "",
            "gurobi-presolve" => "",
            "gurobi-feasibility-tol" => "",
            "gurobi-bar-conv-tol" => "",
        ),
    )
    @test ("Seed" => 2) in full_industry_attributes

    mktempdir() do root
        model = Model(HiGHS.Optimizer)
        set_silent(model)
        @variable(model, quoted_name[1:2] >= 0)
        @constraint(model, quoted_name[1] + quoted_name[2] >= 3)
        @objective(model, Min, quoted_name[1] + 2 * quoted_name[2])
        optimize!(model)
        raw_solution_path = _write_raw_solution(model, joinpath(root, "raw_solution.csv"))
        raw_solution = read(raw_solution_path, String)
        @test startswith(raw_solution, "variable,value\n")
        @test occursin("\"quoted_name[1]\",", raw_solution)
        @test occursin("\"quoted_name[2]\",", raw_solution)
    end

    mktempdir() do root
        source = joinpath(root, "source")
        scenario_dir = joinpath(source, "ScenarioData")
        mkpath(scenario_dir)
        sampling_key = joinpath(scenario_dir, "sampling_key.csv")
        write(
            sampling_key,
            "Period,Scenario,Season,Year,Month,Hour\n1,1,winter,2020,1,4\n",
        )

        config_file = joinpath(root, "run.yaml")
        config =
            YAML.load_file(joinpath(pkgdir(OpenEMPIRE), "config", "testrun.yaml"))
        config["use_scenario_generation"] = false
        config["use_fixed_sample"] = false
        YAML.write_file(config_file, config)

        results_root = joinpath(root, "results")
        options = _parse_args([
            source,
            "--config=$config_file",
            "--results=$results_root",
            "--format=csv",
            "--solver=none",
            "--seed=17",
            "--no-optimize",
            "--fixed-sample",
        ])
        spec = _resolve_run_spec(options)

        @test spec isa JuliaRunSpec
        @test spec.dataset == source
        @test spec.original_data_folder == source
        @test spec.original_config_file == config_file
        @test spec.data_folder == joinpath(spec.result_dir, "Input", "csv")
        @test spec.config_file == joinpath(spec.result_dir, "Input", "config.yaml")
        @test spec.input_format == :csv
        @test spec.solver_name == "none"
        @test spec.optimizer === nothing
        @test spec.optimizer_attributes == ()
        @test spec.seed == 17
        @test spec.fixed_sample == "true"
        @test !spec.generate_only
        @test !spec.optimize
        @test !spec.out_of_sample
        @test isempty(spec.fixed_investment_dir)
        @test !spec.perf_enabled
        @test spec.manifest_path == joinpath(spec.result_dir, "run_manifest.yaml")
        @test read(joinpath(spec.data_folder, "ScenarioData", "sampling_key.csv"), String) ==
              read(sampling_key, String)

        staged_config = YAML.load_file(spec.config_file)
        @test staged_config["use_scenario_generation"] == true
        @test staged_config["use_fixed_sample"] == true
        source_config = YAML.load_file(config_file)
        @test source_config["use_scenario_generation"] == false
        @test source_config["use_fixed_sample"] == false

        manifest = _initial_manifest(spec)
        @test manifest["out_of_sample"]["enabled"] == false
        @test manifest["out_of_sample"]["staged_fixed_investment_dir"] === nothing
        @test manifest["input_staging"]["staged_data_folder"] == spec.data_folder

        invalid_options = _parse_args([
            source,
            "--config=$config_file",
            "--results=$(joinpath(root, "invalid-results"))",
            "--out-of-sample=true",
        ])
        err = _runner_spec_error(() -> _resolve_run_spec(invalid_options))
        @test err isa ArgumentError
        @test occursin("--fixed-investment-dir", sprint(showerror, err))

        generate_options = _parse_args([
            source,
            "--config=$config_file",
            "--results=$(joinpath(root, "generate-results"))",
            "--generate-only",
            "--out-of-sample=true",
            "--solver=none",
        ])
        generate_err = _runner_spec_error(
            () -> _resolve_run_spec(generate_options),
        )
        @test generate_err isa ArgumentError
        @test occursin("--generate-only", sprint(showerror, generate_err))
    end

    return nothing
end

function _write_runner_fixed_investment_files(output_dir)
    mkpath(output_dir)
    for filename in (
        "genInvCap.csv",
        "transmisionInvCap.csv",
        "storPWInvCap.csv",
        "storENInvCap.csv",
        "genInstalledCap.csv",
        "transmissionInstalledCap.csv",
        "storPWInstalledCap.csv",
        "storENInstalledCap.csv",
    )
        write(joinpath(output_dir, filename), "$filename\n")
    end
    return output_dir
end

function test_resolve_single_tree_oos_run_spec()
    mktempdir() do root
        source = joinpath(root, "source")
        source_scenario_dir = joinpath(source, "ScenarioData")
        mkpath(source_scenario_dir)
        write(joinpath(source_scenario_dir, "electricload.csv"), "source raw data\n")
        write(
            joinpath(source_scenario_dir, "sloadRaw.csv"),
            "stale generated data\n",
        )

        tree_root = joinpath(root, "oos_tree7")
        tree_scenario_dir = joinpath(tree_root, "ScenarioData")
        mkpath(tree_scenario_dir)
        for filename in _OOS_SCENARIO_FILENAMES
            write(joinpath(tree_scenario_dir, filename), "tree data: $filename\n")
        end
        write(
            joinpath(tree_scenario_dir, "sampling_key.csv"),
            "tree sampling key\n",
        )
        tree_files = Dict{String, Any}(
            filename => Dict(
                "sha256" => _sha256_file(
                    joinpath(tree_scenario_dir, filename),
                ),
            ) for filename in _OOS_TREE_FILENAMES
        )
        YAML.write_file(
            joinpath(tree_root, "metadata.yaml"),
            Dict(
                "tree" => "oos_tree7",
                "seed" => 7,
                "files" => tree_files,
            ),
        )

        fixed_result = joinpath(root, "investment_run")
        _write_runner_fixed_investment_files(joinpath(fixed_result, "output"))

        config_file = joinpath(root, "run.yaml")
        config =
            YAML.load_file(joinpath(pkgdir(OpenEMPIRE), "config", "testrun.yaml"))
        config["use_scenario_generation"] = true
        config["use_fixed_sample"] = true
        YAML.write_file(config_file, config)
        fixed_input = joinpath(fixed_result, "Input")
        mkpath(fixed_input)
        cp(config_file, joinpath(fixed_input, "config.yaml"))
        write(
            joinpath(fixed_result, "summary.txt"),
            "OpenEMPIRE.jl run summary\noptimize=true\ntermination_status=OPTIMAL\n",
        )
        options = _parse_args([
            source,
            "--config=$config_file",
            "--results=$(joinpath(root, "results"))",
            "--solver=none",
            "--no-optimize",
            "--out-of-sample=true",
            "--fixed-investment-dir=$fixed_result",
            "--scenario-data-root=$tree_root",
        ])

        spec = _resolve_run_spec(options)

        @test spec.out_of_sample
        @test spec.scenario_tree == "oos_tree7"
        @test _scenario_tree_identity(
            "/remote/stage/oos_tree1",
            Dict("tree" => "oos_tree1", "staged_from_tree" => "oos_tree7"),
        ) == "oos_tree7"
        @test spec.scenario_tree_metadata["seed"] == 7
        @test spec.scenario_tree_checksums_verified
        @test spec.scenario_tree_metadata_file ==
              joinpath(spec.result_dir, "Input", "oos_tree_metadata.yaml")
        @test isfile(spec.scenario_tree_metadata_file)
        @test spec.original_scenario_data_root == tree_root
        @test spec.original_fixed_investment_dir == fixed_result
        @test spec.fixed_investment_dir ==
              joinpath(spec.result_dir, "Input", "fixed_investments")
        @test length(readdir(spec.fixed_investment_dir)) == 10
        @test isfile(
            joinpath(
                spec.fixed_investment_dir,
                "fixed_investment_provenance.yaml",
            ),
        )
        @test isfile(joinpath(spec.fixed_investment_dir, "source_config.yaml"))

        staged_scenario_dir = joinpath(spec.data_folder, "ScenarioData")
        for filename in _OOS_SCENARIO_FILENAMES
            @test read(joinpath(staged_scenario_dir, filename), String) ==
                  "tree data: $filename\n"
        end
        @test read(joinpath(staged_scenario_dir, "sampling_key.csv"), String) ==
              "tree sampling key\n"
        @test !isfile(joinpath(staged_scenario_dir, "electricload.csv"))

        staged_config = YAML.load_file(spec.config_file)
        @test staged_config["use_scenario_generation"] == false
        @test staged_config["use_fixed_sample"] == false
        @test read(joinpath(source_scenario_dir, "sloadRaw.csv"), String) ==
              "stale generated data\n"
        @test YAML.load_file(config_file)["use_scenario_generation"] == true

        manifest = _initial_manifest(spec)
        @test manifest["out_of_sample"]["enabled"] == true
        @test manifest["out_of_sample"]["scenario_tree"] == "oos_tree7"
        @test manifest["out_of_sample"]["scenario_seed"] == 7
        @test manifest["out_of_sample"]["scenario_checksums_verified"] == true
        @test manifest["out_of_sample"]["scenario_metadata"]["tree"] == "oos_tree7"
        @test manifest["out_of_sample"]["base_investment_run"] == fixed_result
        @test manifest["out_of_sample"]["fixed_investment_compatibility"]["status"] ==
              "compatible"
        @test manifest["out_of_sample"]["fixed_investment_metadata"]["provenance"]["kind"] ==
              "reconstructed_legacy_run"
        @test manifest["out_of_sample"]["investments_fixed"] == false
        @test manifest["input_staging"]["scenario_data_source"] == tree_root
        @test manifest["sampling_key"]["sha256"] == _sha256_file(
            joinpath(staged_scenario_dir, "sampling_key.csv"),
        )

        tree_files["sloadRaw.csv"]["sha256"] = "incorrect"
        YAML.write_file(
            joinpath(tree_root, "metadata.yaml"),
            Dict("seed" => 7, "files" => tree_files),
        )
        @test_throws ArgumentError _scenario_tree_metadata(tree_root)
    end

    return nothing
end

function test_reject_incomplete_oos_runner_options()
    options = _parse_args(["--scenario-data-root=tree"])
    @test_throws ArgumentError _validate_out_of_sample_options(
        options,
        false,
        "auto",
    )

    options = _parse_args(["--out-of-sample=true", "--scenario-data-root=tree"])
    @test_throws ArgumentError _validate_out_of_sample_options(
        options,
        false,
        "auto",
    )

    options = _parse_args([
        "--out-of-sample=true",
        "--fixed-investment-dir=results",
        "--scenario-data-root=tree",
    ])
    @test_throws ArgumentError _validate_out_of_sample_options(
        options,
        true,
        "auto",
    )
    @test_throws ArgumentError _validate_out_of_sample_options(
        options,
        false,
        "true",
    )

    return nothing
end

function test_reject_mismatched_oos_tree_config()
    mktempdir() do root
        tree_dir = joinpath(root, "full-year-tree")
        mkpath(tree_dir)
        config = YAML.load_file(joinpath(pkgdir(OpenEMPIRE), "config", "testrun.yaml"))
        full_year_config = OpenEMPIRE._internalempire_full_year_config(config)
        metadata_config = Dict{String, Any}(
            key => full_year_config[key] for key in OpenEMPIRE._OOS_TREE_CONFIG_KEYS
            if haskey(full_year_config, key)
        )
        YAML.write_file(
            joinpath(tree_dir, "metadata.yaml"),
            Dict{String, Any}(
                "evaluation_mode" => "chronological_full_year",
                "config" => metadata_config,
                "chronology" => Dict{String, Any}(
                    "formulation" => "internalempire_24x365",
                    "tree_index" => 1,
                    "tree_count" => 24,
                    "source_hour_start" => 1,
                    "source_hour_end" => 365,
                    "source_hours" => 365,
                    "model_operational_hours" => 366,
                    "representative_periods" => 2,
                    "operational_scenarios" => 1,
                    "winter_hour_multiplicity" => 8759 / 365,
                    "dummy_peak" => true,
                    "dummy_peak_hours" => 1,
                    "dummy_peak_results_ignored" => true,
                    "storage_cycle_boundaries_per_strategic_period" => 2,
                ),
            ),
        )
        matching_config_file = joinpath(root, "matching.yaml")
        YAML.write_file(matching_config_file, full_year_config)
        @test _validate_oos_tree_execution_config(matching_config_file, tree_dir) === nothing

        mismatched_config = deepcopy(full_year_config)
        mismatched_config["length_of_regular_season"] = 8760
        mismatched_config_file = joinpath(root, "mismatched.yaml")
        YAML.write_file(mismatched_config_file, mismatched_config)
        @test_throws ArgumentError _validate_oos_tree_execution_config(
            mismatched_config_file,
            tree_dir,
        )

        legacy_tree = joinpath(root, "legacy-tree")
        mkpath(legacy_tree)
        YAML.write_file(joinpath(legacy_tree, "metadata.yaml"), Dict("seed" => 1))
        @test _validate_oos_tree_execution_config(matching_config_file, legacy_tree) === nothing
    end
end

function test_runner_solver_result_extraction()
    infeasible = Model(HiGHS.Optimizer)
    set_silent(infeasible)
    @variable(infeasible, x)
    @constraint(infeasible, x >= 1)
    @constraint(infeasible, x <= 0)
    @objective(infeasible, Min, x)
    optimize!(infeasible)

    components_called = Ref(false)
    infeasible_result = _extract_solver_result(infeasible) do
        components_called[] = true
        (test_component = 1.0,)
    end
    @test string(infeasible_result.termination) == "INFEASIBLE"
    @test string(infeasible_result.primal_status) == "NO_SOLUTION"
    @test infeasible_result.result_count >= 0
    @test !infeasible_result.has_values
    @test !infeasible_result.solved_and_feasible
    @test infeasible_result.objective === nothing
    @test infeasible_result.objective_components === nothing
    @test !components_called[]

    failure_message = _solver_failure_message(infeasible_result)
    @test occursin("termination=INFEASIBLE", failure_message)
    @test occursin(
        "result_count=$(infeasible_result.result_count)",
        failure_message,
    )
    manifest = Dict{String, Any}("timings" => Dict{String, Any}())
    succeeded, recorded_error = _finalize_run_manifest!(
        manifest,
        merge(infeasible_result, (; solve_seconds = 0.1)),
        true;
        summary_path = "/tmp/summary.txt",
        scenario_artifact = nothing,
        perf_enabled = false,
        wall_seconds = 1.23456,
        end_time = DateTime(2026, 7, 21, 13),
    )
    @test !succeeded
    @test recorded_error == failure_message
    @test manifest["status"] == "failed"
    @test manifest["error"] == failure_message
    @test manifest["end_time"] == "2026-07-21T13:00:00"
    @test manifest["timings"]["wall_seconds"] == 1.235
    @test manifest["solution"] == Dict{String, Any}(
        "termination_status" => "INFEASIBLE",
        "primal_status" => "NO_SOLUTION",
        "dual_status" => string(infeasible_result.dual_status),
        "result_count" => infeasible_result.result_count,
        "has_values" => false,
        "is_solved_and_feasible" => false,
        "solution_quality" => "none",
        "raw_status" => infeasible_result.raw_status,
        "objective_value" => nothing,
        "objective_components" => nothing,
    )
    mktempdir() do root
        manifest_file = joinpath(root, "run_manifest.yaml")
        _write_run_manifest(manifest_file, manifest)
        loaded = YAML.load_file(manifest_file)
        @test loaded["status"] == "failed"
        @test loaded["solution"]["termination_status"] == "INFEASIBLE"
        @test loaded["solution"]["objective_value"] === nothing
    end

    optimal = Model(HiGHS.Optimizer)
    set_silent(optimal)
    @variable(optimal, y >= 1)
    @objective(optimal, Min, y)
    optimize!(optimal)
    components_called[] = false
    optimal_result = _extract_solver_result(optimal) do
        components_called[] = true
        (test_component = value(y),)
    end
    @test string(optimal_result.termination) == "OPTIMAL"
    @test optimal_result.result_count == 1
    @test optimal_result.has_values
    @test optimal_result.solved_and_feasible
    @test optimal_result.quality == "optimal"
    @test _run_status_label(optimal_result, true) == "complete"
    @test optimal_result.objective ≈ 1.0
    @test optimal_result.objective_components.test_component ≈ 1.0
    @test components_called[]
    @test _solver_run_state(optimal_result, true) == (true, nothing)

    not_optimized = (
        termination = nothing,
        primal_status = nothing,
        dual_status = nothing,
        result_count = 0,
        has_values = false,
        solved_and_feasible = false,
        quality = "not_optimized",
        raw_status = nothing,
        objective = nothing,
        objective_components = nothing,
        solve_seconds = 0.0,
    )
    not_optimized_manifest =
        Dict{String, Any}("timings" => Dict{String, Any}())
    succeeded, recorded_error = _finalize_run_manifest!(
        not_optimized_manifest,
        not_optimized,
        false;
        summary_path = "/tmp/summary.txt",
        scenario_artifact = nothing,
        perf_enabled = false,
        wall_seconds = 0.1,
    )
    @test succeeded
    @test recorded_error === nothing
    @test not_optimized_manifest["status"] == "complete"
    @test not_optimized_manifest["solution"]["termination_status"] ==
          "not_optimized"
    @test not_optimized_manifest["solution"]["objective_value"] ==
          "not_optimized"

    test_runner_nonoptimal_solution_handling()
    return nothing
end

# A solve that stops short of its tolerances but leaves a feasible point (a stalled
# barrier without crossover) still writes results, flagged as not optimal.
function test_runner_nonoptimal_solution_handling()
    MOI = JuMP.MOI
    @test _solution_quality(nothing, nothing, false) == "not_optimized"
    @test _solution_quality(MOI.OPTIMAL, MOI.FEASIBLE_POINT, true) == "optimal"
    for termination in (MOI.LOCALLY_SOLVED, MOI.NUMERICAL_ERROR, MOI.ITERATION_LIMIT,
                        MOI.TIME_LIMIT, MOI.SLOW_PROGRESS)
        @test _solution_quality(termination, MOI.FEASIBLE_POINT, true) ==
              "feasible_not_optimal"
    end
    # No values, an unverified point, or a non-usable ending give no results.
    @test _solution_quality(MOI.NUMERICAL_ERROR, MOI.FEASIBLE_POINT, false) == "none"
    @test _solution_quality(MOI.NUMERICAL_ERROR, MOI.UNKNOWN_RESULT_STATUS, true) == "none"
    @test _solution_quality(MOI.TIME_LIMIT, MOI.NEARLY_FEASIBLE_POINT, true) == "none"
    @test _solution_quality(MOI.INFEASIBLE, MOI.FEASIBLE_POINT, true) == "none"
    @test _solution_quality(MOI.OPTIMAL, MOI.NO_SOLUTION, false) == "none"

    stalled = (
        termination = MOI.LOCALLY_SOLVED,
        primal_status = MOI.FEASIBLE_POINT,
        dual_status = MOI.FEASIBLE_POINT,
        result_count = 1,
        has_values = true,
        solved_and_feasible = true,
        quality = "feasible_not_optimal",
        raw_status = "Unable to satisfy optimality tolerances; a sub-optimal solution is available.",
        objective = 9.1147e13,
        objective_components = nothing,
        objective_bound = 9.1146e13,
        relative_gap = nothing,
        solver_diagnostics = Dict{String, Any}("BarIterCount" => 454, "ConstrVio" => 0.36),
        solve_seconds = 1.0,
    )
    @test _solver_run_state(stalled, true) == (true, nothing)
    @test _run_status_label(stalled, true) == "complete_not_optimal"
    manifest = Dict{String, Any}("timings" => Dict{String, Any}())
    succeeded, recorded_error = _finalize_run_manifest!(
        manifest,
        stalled,
        true;
        summary_path = "/tmp/summary.txt",
        scenario_artifact = nothing,
        perf_enabled = false,
        wall_seconds = 1.0,
    )
    @test succeeded
    @test recorded_error === nothing
    @test manifest["status"] == "complete_not_optimal"
    @test manifest["solution"]["solution_quality"] == "feasible_not_optimal"
    @test manifest["solution"]["raw_status"] == stalled.raw_status
    @test manifest["solution"]["objective_value"] == 9.1147e13

    no_point = merge(stalled, (;
        termination = MOI.NUMERICAL_ERROR,
        primal_status = MOI.UNKNOWN_RESULT_STATUS,
        quality = "none",
        objective = nothing,
    ))
    @test _run_status_label(no_point, true) == "failed"
    @test !first(_solver_run_state(no_point, true))

    mktempdir() do root
        marker = _write_nonoptimal_marker(root, stalled)
        @test basename(marker) == "SOLUTION_NOT_OPTIMAL.txt"
        text = read(marker, String)
        @test occursin("termination_status=LOCALLY_SOLVED", text)
        @test occursin("raw_status=Unable to satisfy optimality tolerances", text)
        @test occursin("objective_value=9.1147e13", text)
        @test occursin("relative_gap=unavailable", text)
        @test occursin("solver_diagnostic_BarIterCount=454", text)
    end
    return nothing
end
