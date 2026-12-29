#!/usr/bin/env julia

using Dates
import Gurobi
using HiGHS
using JuMP
using OpenEMPIRE
using Random
using TimeStruct
using YAML

isdefined(@__MODULE__, :JObj) ||
    include(joinpath(@__DIR__, "runner_performance.jl"))
isdefined(@__MODULE__, :_write_run_manifest) ||
    include(joinpath(@__DIR__, "runner_manifest.jl"))
isdefined(@__MODULE__, :_stage_run_inputs) ||
    include(joinpath(@__DIR__, "runner_staging.jl"))

function _parse_args(args)
    options = Dict{String, String}(
        "dataset" => "test",
        "config" => joinpath("config", "testrun.yaml"),
        "format" => "csv",
        "solver" => "HiGHS",
        "seed" => "1",
        "results" => joinpath("results", "julia_runs"),
        "optimize" => "true",
        "generate-only" => "false",
        "fixed-sample" => "auto",
        "out-of-sample" => "false",
        "fixed-investment-dir" => "",
        "scenario-data-root" => "",
        "gurobi-method" => "",
        "gurobi-crossover" => "",
        "gurobi-presolve" => "",
        "gurobi-feasibility-tol" => "",
        "gurobi-bar-conv-tol" => "",
    )

    for arg in args
        if arg == "--no-optimize"
            options["optimize"] = "false"
        elseif arg == "--generate-only"
            options["generate-only"] = "true"
        elseif arg == "--fixed-sample"
            options["fixed-sample"] = "true"
        elseif startswith(arg, "--") && occursin("=", arg)
            key, value = split(arg[3:end], "="; limit = 2)
            haskey(options, key) || throw(ArgumentError("Unsupported argument: --$key"))
            options[key] = value
        elseif !startswith(arg, "--")
            options["dataset"] = arg
        else
            throw(ArgumentError("Unsupported argument: $arg"))
        end
    end

    return options
end

function _input_format(value)
    value == "csv" && return :csv
    value == "xlsx" && return :xlsx
    value == "auto" && return :auto
    throw(ArgumentError("Unsupported input format: $value. Expected csv, xlsx, or auto."))
end

function _optimizer(value)
    value == "HiGHS" && return HiGHS.Optimizer
    value == "Gurobi" && return Gurobi.Optimizer
    value == "none" && return nothing
    throw(ArgumentError(
        "Unsupported solver: $value. This runner currently supports HiGHS, Gurobi, or none.",
    ))
end

function _optional_int(value, key)
    (value === nothing || ismissing(value)) && return nothing
    value isa Integer && return Int(value)
    text = strip(string(value))
    isempty(text) && return nothing
    try
        return parse(Int, text)
    catch err
        throw(ArgumentError("Unsupported integer value for $key: $value"))
    end
end

function _optional_float(value, key)
    (value === nothing || ismissing(value)) && return nothing
    value isa Real && return Float64(value)
    text = strip(string(value))
    isempty(text) && return nothing
    try
        return parse(Float64, text)
    catch
        throw(ArgumentError("Unsupported floating-point value for $key: $value"))
    end
end

function _set_optimizer_attribute!(attributes, name, value, parser = _optional_int)
    parsed = parser(value, name)
    parsed === nothing && return attributes
    for index in eachindex(attributes)
        if first(attributes[index]) == name
            attributes[index] = name => parsed
            return attributes
        end
    end
    push!(attributes, name => parsed)
    return attributes
end

function _optimizer_attributes(value, config, options)
    if value == "Gurobi"
        attributes = Pair{String, Union{Int, Float64}}[]
        config_attribute_names = (
            "solver_method" => "Method",
            "solver_crossover" => "Crossover",
            "solver_presolve" => "Presolve",
            "solver_threads" => "Threads",
            "solver_scaleflag" => "ScaleFlag",
            "solver_numericfocus" => "NumericFocus",
            "solver_barhomogeneous" => "BarHomogeneous",
            "solver_seed" => "Seed",
        )
        for (config_key, gurobi_name) in config_attribute_names
            _set_optimizer_attribute!(attributes, gurobi_name, get(config, config_key, nothing))
        end
    float_config_attribute_names = (
        "solver_feasibilitytol" => "FeasibilityTol",
        "solver_barconvtol" => "BarConvTol",
    )
    for (config_key, gurobi_name) in float_config_attribute_names
            _set_optimizer_attribute!(
                attributes,
                gurobi_name,
                get(config, config_key, nothing),
                _optional_float,
            )
        end
        _set_optimizer_attribute!(attributes, "Method", options["gurobi-method"])
        _set_optimizer_attribute!(attributes, "Crossover", options["gurobi-crossover"])
        _set_optimizer_attribute!(attributes, "Presolve", options["gurobi-presolve"])
        _set_optimizer_attribute!(
            attributes,
            "FeasibilityTol",
            options["gurobi-feasibility-tol"],
            _optional_float,
        )
        _set_optimizer_attribute!(
            attributes,
            "BarConvTol",
            options["gurobi-bar-conv-tol"],
            _optional_float,
        )
        return Tuple(attributes)
    end
    return ()
end

function _optimizer_attribute_summary(attributes)
    isempty(attributes) && return "(none)"
    return join(("$name=$value" for (name, value) in attributes), ", ")
end

function _boolean_option(value, name)
    normalized = lowercase(value)
    normalized in ("true", "1", "yes") && return true
    normalized in ("false", "0", "no") && return false
    throw(ArgumentError("Unsupported $name value: $value. Expected true or false."))
end

function _config_bool(config, key, default)
    value = get(config, key, default)
    value isa Bool && return value
    return _boolean_option(string(value), key)
end

function _config_with_fixed_sample(config_file)
    config = YAML.load_file(config_file)
    config["use_scenario_generation"] = true
    config["use_fixed_sample"] = true

    YAML.write_file(config_file, config)
    return config_file
end

function _config_for_out_of_sample(config_file)
    config = YAML.load_file(config_file)
    config["use_scenario_generation"] = false
    config["use_fixed_sample"] = false

    YAML.write_file(config_file, config)
    return config_file
end

function _verify_scenario_tree_checksums(root::AbstractString, metadata)
    files = get(metadata, "files", nothing)
    files isa AbstractDict || return false

    scenario_dir = _scenario_data_dir(root)
    for filename in _OOS_TREE_FILENAMES
        file_metadata = get(files, filename, nothing)
        file_metadata isa AbstractDict || return false
        expected = get(file_metadata, "sha256", nothing)
        expected === nothing && return false
        actual = _sha256_file(joinpath(scenario_dir, filename))
        lowercase(string(expected)) == actual || throw(ArgumentError(
            "OOS scenario checksum mismatch for $filename in $root",
        ))
    end
    return true
end

function _load_scenario_tree_metadata(
    metadata_path::AbstractString,
    scenario_root::AbstractString,
)
    isempty(metadata_path) && return (
        path = "",
        data = Dict{String, Any}(),
        checksums_verified = false,
    )

    metadata = YAML.load_file(metadata_path)
    metadata isa AbstractDict || throw(ArgumentError(
        "OOS scenario metadata must be a mapping: $metadata_path",
    ))
    return (
        path = metadata_path,
        data = metadata,
        checksums_verified =
            _verify_scenario_tree_checksums(scenario_root, metadata),
    )
end

function _scenario_tree_metadata(root::AbstractString)
    metadata_path = joinpath(root, "metadata.yaml")
    return _load_scenario_tree_metadata(
        isfile(metadata_path) ? metadata_path : "",
        root,
    )
end

function _scenario_tree_identity(root::AbstractString, metadata)
    fallback = basename(normpath(root))
    for key in ("staged_from_tree", "tree")
        value = get(metadata, key, nothing)
        if value isa AbstractString && !isempty(strip(value))
            return String(strip(value))
        end
    end
    return fallback
end

function _validate_oos_tree_execution_config(
    config_file::AbstractString,
    scenario_root::AbstractString,
)
    metadata_file = joinpath(scenario_root, "metadata.yaml")
    isfile(metadata_file) || return nothing
    metadata = YAML.load_file(metadata_file)
    metadata isa AbstractDict || throw(ArgumentError(
        "OOS scenario metadata must be a mapping: $metadata_file",
    ))
    evaluation_mode = String(get(
        metadata,
        "evaluation_mode",
        OpenEMPIRE._OOS_REPRESENTATIVE_MODE,
    ))
    has_config = get(metadata, "config", nothing) isa AbstractDict
    if has_config || evaluation_mode != OpenEMPIRE._OOS_REPRESENTATIVE_MODE
        OpenEMPIRE._validate_oos_execution_config(config_file, scenario_root)
    end
    return nothing
end

function _validate_out_of_sample_options(
    options,
    generate_only::Bool,
    fixed_sample::String,
)
    out_of_sample = _boolean_option(options["out-of-sample"], "out-of-sample")
    fixed_investment_dir = String(strip(options["fixed-investment-dir"]))
    scenario_data_root = String(strip(options["scenario-data-root"]))

    if !out_of_sample
        isempty(fixed_investment_dir) || throw(ArgumentError(
            "--fixed-investment-dir requires --out-of-sample=true",
        ))
        isempty(scenario_data_root) || throw(ArgumentError(
            "--scenario-data-root requires --out-of-sample=true",
        ))
        return (; out_of_sample, fixed_investment_dir, scenario_data_root)
    end

    generate_only &&
        throw(ArgumentError("Out-of-sample evaluation cannot use --generate-only"))
    fixed_sample == "auto" || throw(ArgumentError(
        "Out-of-sample evaluation cannot be combined with --fixed-sample",
    ))
    isempty(fixed_investment_dir) && throw(ArgumentError(
        "--out-of-sample=true requires --fixed-investment-dir=...",
    ))
    isempty(scenario_data_root) && throw(ArgumentError(
        "--out-of-sample=true requires --scenario-data-root=...",
    ))

    _scenario_data_dir(scenario_data_root)
    _scenario_tree_metadata(scenario_data_root)
    _fixed_investment_source_files(fixed_investment_dir)
    return (; out_of_sample, fixed_investment_dir, scenario_data_root)
end

function _write_summary(path, lines)
    mkpath(dirname(path))
    open(path, "w") do io
        for line in lines
            println(io, line)
        end
    end
    return path
end

function _log_line(message)
    println(message)
    flush(stdout)
    return nothing
end

function _progress_logger()
    run_start = time()
    step = Ref(0)
    return function (message)
        step[] += 1
        elapsed = round(time() - run_start; digits = 1)
        _log_line("[progress $(step[]) | +$(elapsed)s | $(now())] $message")
    end
end

function _write_raw_solution(model::JuMP.Model, path::AbstractString)
    JuMP.has_values(model) ||
        throw(ArgumentError("Cannot write a raw solution before the model has values."))
    mkpath(dirname(path))
    open(path, "w") do io
        println(io, "variable,value")
        for variable in JuMP.all_variables(model)
            escaped_name = replace(JuMP.name(variable), '"' => "\"\"")
            println(io, '"', escaped_name, "\",", JuMP.value(variable))
        end
    end
    return path
end

function _solver_model_attribute(model::JuMP.Model, name::AbstractString)
    try
        return JuMP.MOI.get(JuMP.backend(model), Gurobi.ModelAttribute(String(name)))
    catch
        return nothing
    end
end

"""
    JuliaRunSpec

Fully resolved description of one runner invocation: CLI/config/env values are
folded into this once by [`_resolve_run_spec`](@ref) and the rest of the runner
only reads spec fields. `data_folder`/`config_file` point at the staged copies
under `result_dir/Input`; the `original_*` fields keep the source paths.
"""
Base.@kwdef struct JuliaRunSpec{O, A <: Tuple, C, M}
    dataset::String
    original_data_folder::String
    data_folder::String
    original_config_file::String
    config_file::String
    input_format::Symbol
    solver_name::String
    optimizer::O
    optimizer_attributes::A
    run_config::C
    seed::Int
    fixed_sample::String
    generate_only::Bool
    optimize::Bool
    out_of_sample::Bool
    scenario_tree::String
    scenario_tree_metadata::M
    scenario_tree_metadata_file::String
    scenario_tree_checksums_verified::Bool
    original_scenario_data_root::String
    original_fixed_investment_dir::String
    fixed_investment_dir::String
    result_dir::String
    manifest_path::String
    perf_enabled::Bool
end

"""
    _resolve_run_spec(options) -> JuliaRunSpec

Resolve parsed CLI options into a `JuliaRunSpec`. This validates the source
dataset/config, creates the timestamped result directory, stages the inputs
under `Input/`, applies the fixed-sample config rewrite to the staged config,
and loads the resolved run config.
"""
function _resolve_run_spec(options)
    dataset = options["dataset"]
    original_data_folder = _dataset_folder(dataset)
    original_config_file = options["config"]
    input_format = _input_format(options["format"])
    solver_name = options["solver"]
    seed = parse(Int, options["seed"])
    optimize = lowercase(options["optimize"]) in ("true", "1", "yes")
    generate_only = lowercase(options["generate-only"]) in ("true", "1", "yes")
    fixed_sample = lowercase(options["fixed-sample"])
    oos = _validate_out_of_sample_options(options, generate_only, fixed_sample)

    isdir(original_data_folder) || throw(ArgumentError("Dataset folder not found: $original_data_folder"))
    isfile(original_config_file) || throw(ArgumentError("Config file not found: $original_config_file"))
    if oos.out_of_sample
        _validate_oos_tree_execution_config(
            original_config_file,
            oos.scenario_data_root,
        )
    end

    timestamp = Dates.format(now(), dateformat"yyyymmdd_HHMMSS")
    result_dir = joinpath(options["results"], "$(timestamp)_$(_run_label(dataset))")
    mkpath(result_dir)
    (
        data_folder,
        config_file,
        staged_fixed_investment_dir,
        scenario_tree_metadata_file,
    ) = _stage_run_inputs(
        result_dir,
        original_data_folder,
        original_config_file;
        scenario_data_root = oos.scenario_data_root,
        fixed_investment_dir = oos.fixed_investment_dir,
    )
    scenario_metadata = if isempty(oos.scenario_data_root)
        (data = Dict{String, Any}(), checksums_verified = false)
    else
        _load_scenario_tree_metadata(
            scenario_tree_metadata_file,
            data_folder,
        )
    end

    if oos.out_of_sample
        config_file = _config_for_out_of_sample(config_file)
    elseif fixed_sample != "auto"
        if _boolean_option(fixed_sample, "fixed-sample")
            sampling_key = joinpath(data_folder, "ScenarioData", "sampling_key.csv")
            isfile(sampling_key) ||
                throw(ArgumentError("--fixed-sample requires sampling key: $sampling_key"))
            config_file = _config_with_fixed_sample(config_file)
        else
            throw(ArgumentError(
                "--fixed-sample=false is not supported by this runner. Use a config file with use_fixed_sample: False instead.",
            ))
        end
    end
    run_config = YAML.load_file(config_file)

    return JuliaRunSpec(;
        dataset,
        original_data_folder,
        data_folder,
        original_config_file,
        config_file,
        input_format,
        solver_name,
        optimizer = _optimizer(solver_name),
        optimizer_attributes = _optimizer_attributes(solver_name, run_config, options),
        run_config,
        seed,
        fixed_sample,
        generate_only,
        optimize,
        out_of_sample = oos.out_of_sample,
        scenario_tree = isempty(oos.scenario_data_root) ?
                        "" :
                        _scenario_tree_identity(
            oos.scenario_data_root,
            scenario_metadata.data,
        ),
        scenario_tree_metadata = scenario_metadata.data,
        scenario_tree_metadata_file,
        scenario_tree_checksums_verified = scenario_metadata.checksums_verified,
        original_scenario_data_root = oos.scenario_data_root,
        original_fixed_investment_dir = oos.fixed_investment_dir,
        fixed_investment_dir = staged_fixed_investment_dir,
        result_dir,
        manifest_path = joinpath(result_dir, "run_manifest.yaml"),
        perf_enabled = _perf_enabled(),
    )
end

function _oos_scenario_seed(spec::JuliaRunSpec)
    return get(spec.scenario_tree_metadata, "seed", nothing)
end

function _initial_manifest(spec::JuliaRunSpec)
    fixed_metadata =
        isempty(spec.fixed_investment_dir) ?
        nothing :
        OpenEMPIRE._oos_fixed_investment_metadata(spec.fixed_investment_dir)
    fixed_compatibility =
        fixed_metadata === nothing ?
        nothing :
        OpenEMPIRE.validate_oos_fixed_investment_compatibility(
            fixed_metadata,
            spec.run_config,
        )
    return Dict{String, Any}(
        "runtime" => "julia",
        "status" => "started",
        "start_time" => string(now()),
        "host" => gethostname(),
        "cpu_threads" => Sys.CPU_THREADS,
        "versions" => Dict{String, Any}(
            "julia" => string(VERSION),
            "jump" => _pkgversion_str(JuMP),
            "gurobi_jl" => _pkgversion_str(Gurobi),
        ),
        "git" => _git_info(),
        "dataset" => spec.dataset,
        "data_folder" => spec.data_folder,
        "original_data_folder" => spec.original_data_folder,
        "input_staging" => Dict{String, Any}(
            "mode" => "full_copy",
            "staged_data_folder" => spec.data_folder,
            "staged_config_file" => spec.config_file,
            "scenario_data_source" =>
                isempty(spec.original_scenario_data_root) ?
                nothing :
                spec.original_scenario_data_root,
            "staged_scenario_metadata_file" =>
                isempty(spec.scenario_tree_metadata_file) ?
                nothing :
                spec.scenario_tree_metadata_file,
            "fixed_investment_source" =>
                isempty(spec.original_fixed_investment_dir) ?
                nothing :
                spec.original_fixed_investment_dir,
        ),
        "config_file" => spec.config_file,
        "original_config_file" => spec.original_config_file,
        "config_sha256" => _sha256_file(spec.config_file),
        "original_config_sha256" => _sha256_file(spec.original_config_file),
        "input_format" => string(spec.input_format),
        "solver" => Dict{String, Any}(
            "name" => spec.solver_name,
            "attributes" => _optimizer_attributes_manifest(spec.optimizer_attributes),
        ),
        "seed" => spec.seed,
        "fixed_sample" => spec.fixed_sample,
        "investment_context" =>
            OpenEMPIRE._oos_structural_config(spec.run_config),
        "investment_result" => nothing,
        "sampling_key" => _sampling_key_info(spec.data_folder),
        "generate_only" => spec.generate_only,
        "optimize" => spec.optimize,
        "out_of_sample" => Dict{String, Any}(
            "enabled" => spec.out_of_sample,
            "scenario_tree" => isempty(spec.scenario_tree) ? nothing : spec.scenario_tree,
            "scenario_seed" => _oos_scenario_seed(spec),
            "scenario_checksums_verified" =>
                spec.scenario_tree_checksums_verified,
            "scenario_metadata" =>
                isempty(spec.scenario_tree_metadata) ?
                nothing :
                spec.scenario_tree_metadata,
            "base_investment_run" =>
                isempty(spec.original_fixed_investment_dir) ?
                nothing :
                spec.original_fixed_investment_dir,
            "fixed_investment_metadata" => fixed_metadata,
            "fixed_investment_compatibility" => fixed_compatibility,
            "investments_fixed" => false,
            "original_scenario_data_root" =>
                isempty(spec.original_scenario_data_root) ?
                nothing :
                spec.original_scenario_data_root,
            "original_fixed_investment_dir" =>
                isempty(spec.original_fixed_investment_dir) ?
                nothing :
                spec.original_fixed_investment_dir,
            "staged_fixed_investment_dir" =>
                isempty(spec.fixed_investment_dir) ? nothing : spec.fixed_investment_dir,
        ),
        "result_dir" => spec.result_dir,
        "timings" => Dict{String, Any}(),
        "model" => nothing,
        "solution" => nothing,
    )
end

function _print_run_header(spec::JuliaRunSpec)
    println("================================================")
    println("OpenEMPIRE.jl run")
    println("================================================")
    println("Dataset:      $(spec.dataset)")
    println("Data folder:  $(spec.data_folder)")
    println("Config file:  $(spec.config_file)")
    println("Input format: $(spec.input_format)")
    println("Solver:       $(spec.solver_name)")
    println("Solver attrs: $(_optimizer_attribute_summary(spec.optimizer_attributes))")
    println("Seed:         $(spec.seed)")
    println("Fixed sample: $(spec.fixed_sample)")
    println("OOS:          $(spec.out_of_sample)")
    if spec.out_of_sample
        println("OOS tree:     $(spec.scenario_tree)")
        println("OOS seed:     $(_oos_scenario_seed(spec))")
        println("Investments:  $(spec.fixed_investment_dir)")
    end
    println("Generate only: $(spec.generate_only)")
    println("Optimize:     $(spec.optimize)")
    println("Result dir:   $(spec.result_dir)")
    println("Start time:   $(now())")
    println("================================================")
    flush(stdout)
    return nothing
end

function _apply_out_of_sample!(spec::JuliaRunSpec, emp, sets, periods, progress)
    spec.out_of_sample || return false

    progress("Fixing investments from staged result tables")
    OpenEMPIRE.fix_investments_from_results!(
        emp,
        sets,
        periods,
        spec.fixed_investment_dir;
        fix_installed_capacities = true,
    )
    return true
end

function _archive_scenario_artifacts(spec::JuliaRunSpec)
    scenario_artifact = OpenEMPIRE.write_scenario_artifacts(
        spec.result_dir,
        spec.data_folder,
        spec.run_config;
        config_file = spec.config_file,
        dataset = spec.dataset,
        input_format = spec.input_format,
        seed = spec.seed,
    )
    if scenario_artifact !== nothing
        println("Scenario sampling key archived to: $scenario_artifact")
        flush(stdout)
    end
    return scenario_artifact
end

function _run_generate_only(spec::JuliaRunSpec, manifest, run_start, progress)
    progress("Generating scenario data only (no model build)")
    generate_start = time()
    OpenEMPIRE.generate_scenarios(
        spec.config_file,
        spec.data_folder;
        input_format = spec.input_format,
        scenario_rng = MersenneTwister(spec.seed),
        progress,
    )
    generate_seconds = time() - generate_start
    progress("Scenario generation finished in $(round(generate_seconds; digits = 2)) seconds")
    scenario_artifact = _archive_scenario_artifacts(spec)
    summary_path = _write_summary(
        joinpath(spec.result_dir, "summary.txt"),
        [
            "mode=generate-only",
            "dataset=$(spec.dataset)",
            "config=$(spec.config_file)",
            "seed=$(spec.seed)",
            "fixed_sample=$(spec.fixed_sample)",
            "scenario_data_folder=$(joinpath(spec.data_folder, "ScenarioData"))",
            "generate_seconds=$generate_seconds",
        ],
    )
    println("Summary written to: $summary_path")
    run_ended_at = now()
    manifest["status"] = "complete"
    manifest["end_time"] = string(run_ended_at)
    manifest["timings"]["generate_seconds"] = generate_seconds
    manifest["timings"]["wall_seconds"] = round(time() - run_start; digits = 3)
    manifest["sampling_key"] = _sampling_key_info(spec.data_folder)
    manifest["scenario_artifact"] = scenario_artifact
    _write_run_manifest(spec.manifest_path, manifest)
    println("Run manifest written to: $(spec.manifest_path)")
    println("End time: $run_ended_at")
    flush(stdout)
    progress("Run complete")
    return spec.result_dir
end

# Solver endings that can still leave a usable primal point. A barrier run without
# crossover that stalls short of its tolerances ends here: Gurobi.jl reports Gurobi's
# SUBOPTIMAL as LOCALLY_SOLVED and its NUMERIC as NUMERICAL_ERROR. For the latter and
# for the limits, Gurobi.jl reports a FEASIBLE_POINT only after checking the point
# against the solver's feasibility tolerance.
const _USABLE_NONOPTIMAL_TERMINATIONS = (
    JuMP.MOI.LOCALLY_SOLVED,
    JuMP.MOI.ALMOST_OPTIMAL,
    JuMP.MOI.ALMOST_LOCALLY_SOLVED,
    JuMP.MOI.NUMERICAL_ERROR,
    JuMP.MOI.SLOW_PROGRESS,
    JuMP.MOI.ITERATION_LIMIT,
    JuMP.MOI.TIME_LIMIT,
    JuMP.MOI.OTHER_LIMIT,
    JuMP.MOI.MEMORY_LIMIT,
    JuMP.MOI.INTERRUPTED,
)

# "optimal", "feasible_not_optimal" (results are written but flagged), "none" (no
# usable point), or "not_optimized".
function _solution_quality(termination, primal_status, has_values::Bool)
    termination === nothing && return "not_optimized"
    (has_values && primal_status == JuMP.MOI.FEASIBLE_POINT) || return "none"
    termination == JuMP.MOI.OPTIMAL && return "optimal"
    termination in _USABLE_NONOPTIMAL_TERMINATIONS && return "feasible_not_optimal"
    return "none"
end

_solution_usable(quality::AbstractString) =
    quality == "optimal" || quality == "feasible_not_optimal"

function _extract_solver_result(objective_components::F, emp) where {F}
    termination = JuMP.termination_status(emp)
    primal_status = JuMP.primal_status(emp)
    dual_status = JuMP.dual_status(emp)
    result_count = JuMP.result_count(emp)
    has_values = JuMP.has_values(emp)
    solved_and_feasible = JuMP.is_solved_and_feasible(emp)
    quality = _solution_quality(termination, primal_status, has_values)
    raw_status = try
        JuMP.raw_status(emp)
    catch
        nothing
    end
    objective = nothing
    components = nothing
    if _solution_usable(quality)
        objective = JuMP.objective_value(emp)
        components = objective_components()
    end
    objective_bound = try
        JuMP.objective_bound(emp)
    catch
        nothing
    end
    relative_gap = try
        JuMP.relative_gap(emp)
    catch
        nothing
    end
    solver_diagnostics = Dict{String, Any}()
    for attribute in ("BarIterCount", "ConstrVio", "DualVio", "ComplVio")
        attribute_value = _solver_model_attribute(emp, attribute)
        attribute_value === nothing || (solver_diagnostics[attribute] = attribute_value)
    end
    return (;
        termination,
        primal_status,
        dual_status,
        result_count,
        has_values,
        solved_and_feasible,
        quality,
        raw_status,
        objective,
        objective_components = components,
        objective_bound,
        relative_gap,
        solver_diagnostics,
    )
end

function _solver_result_manifest(solution, optimized::Bool)
    return Dict{String, Any}(
        "termination_status" =>
            optimized ? string(solution.termination) : "not_optimized",
        "primal_status" =>
            optimized ? string(solution.primal_status) : "not_optimized",
        "dual_status" =>
            optimized ? string(solution.dual_status) : "not_optimized",
        "result_count" => optimized ? solution.result_count : 0,
        "has_values" => optimized ? solution.has_values : false,
        "is_solved_and_feasible" =>
            optimized ? solution.solved_and_feasible : false,
        "solution_quality" => optimized ? solution.quality : "not_optimized",
        "raw_status" => optimized ? solution.raw_status : nothing,
        "objective_value" =>
            optimized ? solution.objective : "not_optimized",
        "objective_components" =>
            solution.objective_components === nothing ?
            nothing :
            Dict{String, Any}(
                string(name) => value for
                (name, value) in pairs(solution.objective_components)
            ),
    )
end

function _solver_failure_message(solution)
    return "Model optimization did not produce a feasible solution: " *
           "termination=$(solution.termination), " *
           "primal_status=$(solution.primal_status), " *
           "dual_status=$(solution.dual_status), " *
           "result_count=$(solution.result_count)"
end

function _solver_run_state(solution, optimized::Bool)
    succeeded = !optimized || _solution_usable(solution.quality)
    return succeeded, succeeded ? nothing : _solver_failure_message(solution)
end

# "complete" only for an optimal solve (or no solve); a run whose results were written
# from a non-optimal point is "complete_not_optimal", which out-of-sample aggregation
# does not accept.
function _run_status_label(solution, optimized::Bool)
    succeeded, _ = _solver_run_state(solution, optimized)
    succeeded || return "failed"
    optimized && solution.quality == "feasible_not_optimal" && return "complete_not_optimal"
    return "complete"
end

function _write_nonoptimal_marker(output_dir::AbstractString, solution)
    path = joinpath(output_dir, "SOLUTION_NOT_OPTIMAL.txt")
    lines = [
        "The solver stopped before meeting its optimality tolerances.",
        "These tables come from the last feasible point it returned.",
        "termination_status=$(solution.termination)",
        "raw_status=$(something(solution.raw_status, "unavailable"))",
        "primal_status=$(solution.primal_status)",
        "dual_status=$(solution.dual_status)",
        "objective_value=$(something(solution.objective, "unavailable"))",
        "objective_bound=$(something(solution.objective_bound, "unavailable"))",
        "relative_gap=$(something(solution.relative_gap, "unavailable"))",
    ]
    for (name, value) in sort!(collect(solution.solver_diagnostics); by = first)
        push!(lines, "solver_diagnostic_$name=$value")
    end
    write(path, join(lines, "\n") * "\n")
    return path
end

function _finalize_run_manifest!(
    manifest,
    solution,
    optimized::Bool;
    summary_path,
    scenario_artifact,
    perf_enabled::Bool,
    wall_seconds::Real,
    end_time = now(),
)
    succeeded, run_error = _solver_run_state(solution, optimized)
    manifest["solution"] = _solver_result_manifest(solution, optimized)
    manifest["status"] = _run_status_label(solution, optimized)
    manifest["error"] = run_error
    manifest["end_time"] = string(end_time)
    manifest["timings"]["wall_seconds"] = round(wall_seconds; digits = 3)
    manifest["summary_path"] = summary_path
    manifest["scenario_artifact"] = scenario_artifact
    manifest["perf_enabled"] = perf_enabled
    return succeeded, run_error
end

function _solve_model!(
    spec::JuliaRunSpec,
    manifest,
    perf_phases,
    emp,
    sets,
    params,
    periods,
    progress,
)
    solve_start = time()
    progress("Starting solver optimization")
    solve_stats = @timed JuMP.optimize!(emp)
    solve_seconds = time() - solve_start
    push!(
        perf_phases,
        _perf_phase(
            "solve",
            solve_seconds;
            alloc_bytes = solve_stats.bytes,
            gc_seconds = solve_stats.gctime,
        ),
    )
    manifest["timings"]["solve_seconds"] = solve_seconds
    progress("Solver optimization finished in $(round(solve_seconds; digits = 2)) seconds")
    solution = _extract_solver_result(emp) do
        progress("Computing objective component diagnostics")
        OpenEMPIRE.objective_component_values(
            emp,
            sets,
            params,
            periods,
            Discounter(OpenEMPIRE.discount_rate(params), 1, periods),
        )
    end
    println("Solve seconds: $(round(solve_seconds; digits = 2))")
    println("Termination status: $(solution.termination)")
    println("Raw solver status: $(something(solution.raw_status, "unavailable"))")
    println("Solution quality: $(solution.quality)")
    println("Primal status: $(solution.primal_status)")
    println("Dual status: $(solution.dual_status)")
    println("Result count: $(solution.result_count)")
    if solution.objective === nothing
        println("Objective value: unavailable (no feasible solution)")
    else
        println("Objective value: $(solution.objective)")
        println("Objective components:")
        for (name, value) in pairs(solution.objective_components)
            println("  $name: $value")
        end
    end
    println("Objective bound: $(solution.objective_bound)")
    println("Relative gap: $(solution.relative_gap)")
    for (name, value) in sort!(collect(solution.solver_diagnostics); by = first)
        println("Gurobi $name: $value")
    end
    flush(stdout)
    if _solution_usable(solution.quality)
        if solution.quality == "feasible_not_optimal"
            println(
                "WARNING: the solver did not reach its optimality tolerances " *
                "($(solution.termination)); writing the solution tables from its " *
                "last feasible point and flagging them as not optimal.",
            )
            flush(stdout)
        end
        progress("Writing solution CSV tables")
        results_stats =
            @timed OpenEMPIRE.write_solution_tables(
                spec.result_dir,
                emp,
                sets,
                params,
                periods,
            )
        output_dir = results_stats.value
        push!(
            perf_phases,
            _perf_phase(
                "results",
                results_stats.time;
                alloc_bytes = results_stats.bytes,
                gc_seconds = results_stats.gctime,
            ),
        )
        println("Solution CSVs written to: $output_dir")
        if solution.quality == "feasible_not_optimal"
            marker = _write_nonoptimal_marker(output_dir, solution)
            println("Non-optimal solution marker written to: $marker")
        end
        flush(stdout)
        progress("Solution CSV tables written to $output_dir")
        if _config_bool(spec.run_config, "write_raw_solution", false)
            raw_solution_path = joinpath(spec.result_dir, "raw_solution.csv")
            progress("Writing complete raw variable solution")
            _write_raw_solution(emp, raw_solution_path)
            println("Raw variable solution written to: $raw_solution_path")
            flush(stdout)
        end
    else
        println("Solution CSVs skipped because the solver returned no usable feasible point.")
        flush(stdout)
    end
    return merge(solution, (; solve_seconds))
end

function _write_perf_report(
    spec::JuliaRunSpec,
    emp,
    perf_phases,
    run_start,
    objective,
    termination,
)
    solver_threads = nothing
    for (k, v) in spec.optimizer_attributes
        k == "Threads" && (solver_threads = v)
    end
    perf = JObj([
        "runtime" => "julia",
        "host" => gethostname(),
        "cpu_threads" => Sys.CPU_THREADS,
        "solver_threads" => solver_threads === nothing ? nothing : Int(solver_threads),
        "datetime" => string(now()),
        "dataset" => spec.dataset,
        "config" => spec.config_file,
        "seed" => spec.seed,
        "versions" => JObj([
            "julia" => string(VERSION),
            "jump" => _pkgversion_str(JuMP),
            "gurobi_jl" => _pkgversion_str(Gurobi),
        ]),
        "solver" => spec.solver_name,
        "solver_attributes" => JObj(
            Pair{String, Any}[
                string(name) => string(value) for
                (name, value) in spec.optimizer_attributes
            ],
        ),
        "model" => JObj([
            "variables" => JuMP.num_variables(emp),
            "constraints" => JuMP.num_constraints(emp; count_variable_in_set_constraints = false),
        ]),
        "phases" => perf_phases,
        "totals" => JObj([
            "wall_seconds" => round(time() - run_start; digits = 3),
            "peak_rss_bytes" => Int(Sys.maxrss()),
            "peak_rss_source" => "Sys.maxrss",
        ]),
        "objective_value" => objective,
        "termination_status" => termination === nothing ? nothing : string(termination),
    ])
    perf_path = _write_perf_json(joinpath(spec.result_dir, "perf.json"), perf)
    println("Perf JSON written to: $perf_path")
    return perf_path
end

function _run_model(spec::JuliaRunSpec, manifest, run_start, progress)
    perf_phases = JObj[]
    include_investment_constraints = !spec.out_of_sample

    progress("Starting model build")
    build_stats = @timed OpenEMPIRE.create_model(
        spec.config_file,
        spec.data_folder;
        optimizer = spec.optimizer,
        optimizer_attributes = spec.optimizer_attributes,
        include_investment_constraints,
        input_format = spec.input_format,
        scenario_rng = MersenneTwister(spec.seed),
        progress,
    )
    emp, periods, sets, params = build_stats.value
    build_seconds = build_stats.time
    investments_fixed =
        _apply_out_of_sample!(spec, emp, sets, periods, progress)
    push!(
        perf_phases,
        _perf_phase(
            "build",
            build_seconds;
            alloc_bytes = build_stats.bytes,
            gc_seconds = build_stats.gctime,
        ),
    )
    println("Model build seconds: $(round(build_seconds; digits = 2))")
    println("Variables: $(JuMP.num_variables(emp))")
    println("Constraints: $(JuMP.num_constraints(emp; count_variable_in_set_constraints = false))")
    report_constraint_family_counts(emp)
    flush(stdout)
    progress("Model build finished in $(round(build_seconds; digits = 2)) seconds")
    manifest["timings"]["build_seconds"] = build_seconds
    manifest["model"] = Dict{String, Any}(
        "variables" => JuMP.num_variables(emp),
        "constraints" => JuMP.num_constraints(
            emp;
            count_variable_in_set_constraints = false,
        ),
        "investment_constraints_included" => include_investment_constraints,
    )
    manifest["out_of_sample"]["investments_fixed"] = investments_fixed
    _write_run_manifest(spec.manifest_path, manifest)
    scenario_artifact = _archive_scenario_artifacts(spec)
    manifest["sampling_key"] = _sampling_key_info(spec.data_folder)
    manifest["scenario_artifact"] = scenario_artifact
    _write_run_manifest(spec.manifest_path, manifest)

    solution = if spec.optimize
        _solve_model!(spec, manifest, perf_phases, emp, sets, params, periods, progress)
    else
        (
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
            objective_bound = nothing,
            relative_gap = nothing,
            solver_diagnostics = Dict{String, Any}(),
            solve_seconds = 0.0,
        )
    end
    termination = solution.termination
    objective = solution.objective
    objective_components = solution.objective_components
    run_succeeded, run_error = _solver_run_state(solution, spec.optimize)
    run_status = _run_status_label(solution, spec.optimize)
    if _solution_usable(solution.quality)
        capacity_metadata =
            OpenEMPIRE._oos_fixed_capacity_metadata(spec.result_dir)
        manifest["investment_result"] = Dict{String, Any}(
            "fixed_investments_sha256" => capacity_metadata["sha256"],
            "output_dir" => capacity_metadata["output_dir"],
            "files" => capacity_metadata["files"],
        )
    end

    component_lines = if objective_components === nothing
        component_value = spec.optimize ? "unavailable" : "not_optimized"
        ["objective_component_$name=$component_value" for name in (
            :generator_investment,
            :generator_fixed_om,
            :storage_investment,
            :transmission_investment,
            :offshore_converter_investment,
            :load_shedding,
            :generator_operation,
        )]
    else
        ["objective_component_$name=$value" for (name, value) in pairs(objective_components)]
    end
    solver_diagnostic_lines = [
        "solver_diagnostic_$name=$value" for
        (name, value) in sort!(collect(solution.solver_diagnostics); by = first)
    ]
    progress("Writing run summary")
    run_ended_at = now()
    fixed_metadata = manifest["out_of_sample"]["fixed_investment_metadata"]
    fixed_compatibility =
        manifest["out_of_sample"]["fixed_investment_compatibility"]
    fixed_sha256 =
        fixed_metadata === nothing ? "none" : fixed_metadata["sha256"]
    fixed_provenance =
        fixed_metadata === nothing ?
        "none" :
        fixed_metadata["provenance"]["kind"]
    fixed_compatibility_status =
        fixed_compatibility === nothing ?
        "not_applicable" :
        fixed_compatibility["status"]
    summary_path = _write_summary(
        joinpath(spec.result_dir, "summary.txt"),
        vcat([
            "OpenEMPIRE.jl run summary",
            "dataset=$(spec.dataset)",
            "data_folder=$(spec.data_folder)",
            "config_file=$(spec.config_file)",
            "input_format=$(spec.input_format)",
            "solver=$(spec.solver_name)",
            "solver_attributes=$(_optimizer_attribute_summary(spec.optimizer_attributes))",
            "seed=$(spec.seed)",
            "fixed_sample=$(spec.fixed_sample)",
            "out_of_sample=$(spec.out_of_sample)",
            "scenario_tree=$(spec.scenario_tree)",
            "scenario_seed=$(_oos_scenario_seed(spec))",
            "scenario_checksums_verified=$(spec.scenario_tree_checksums_verified)",
            "base_investment_run=$(spec.original_fixed_investment_dir)",
            "fixed_investment_dir=$(spec.fixed_investment_dir)",
            "fixed_investments_sha256=$fixed_sha256",
            "fixed_investment_provenance=$fixed_provenance",
            "fixed_investment_compatibility=$fixed_compatibility_status",
            "optimize=$(spec.optimize)",
            "variables=$(JuMP.num_variables(emp))",
            "constraints=$(JuMP.num_constraints(emp; count_variable_in_set_constraints = false))",
            "investment_constraints_included=$include_investment_constraints",
            "build_seconds=$build_seconds",
            "solve_seconds=$(solution.solve_seconds)",
            "termination_status=$(termination === nothing ? "not_optimized" : string(termination))",
            "raw_status=$(something(solution.raw_status, spec.optimize ? "unavailable" : "not_optimized"))",
            "solution_quality=$(solution.quality)",
            "primal_status=$(spec.optimize ? string(solution.primal_status) : "not_optimized")",
            "dual_status=$(spec.optimize ? string(solution.dual_status) : "not_optimized")",
            "result_count=$(solution.result_count)",
            "objective_value=$(objective === nothing ? (spec.optimize ? "unavailable" : "not_optimized") : string(objective))",
            "objective_bound=$(solution.objective_bound === nothing ? "unavailable" : string(solution.objective_bound))",
            "relative_gap=$(solution.relative_gap === nothing ? "unavailable" : string(solution.relative_gap))",
            "run_status=$run_status",
            "error=$(something(run_error, "none"))",
            "end_time=$run_ended_at",
        ], solver_diagnostic_lines, component_lines),
    )
    println("Summary written to: $summary_path")
    _finalize_run_manifest!(
        manifest,
        solution,
        spec.optimize;
        summary_path,
        scenario_artifact,
        perf_enabled = spec.perf_enabled,
        wall_seconds = time() - run_start,
        end_time = run_ended_at,
    )
    _write_run_manifest(spec.manifest_path, manifest)
    println("Run manifest written to: $(spec.manifest_path)")

    spec.perf_enabled &&
        _write_perf_report(spec, emp, perf_phases, run_start, objective, termination)

    println("End time: $(now())")
    flush(stdout)
    progress(
        run_status == "complete" ? "Run complete" :
        run_status == "complete_not_optimal" ? "Run complete (solution not optimal)" :
        "Run failed",
    )

    run_succeeded || error(run_error)

    return termination
end

function main(args = ARGS)
    options = _parse_args(args)
    spec = _resolve_run_spec(options)
    manifest = _initial_manifest(spec)
    _write_run_manifest(spec.manifest_path, manifest)

    _print_run_header(spec)

    progress = _progress_logger()
    progress("Runner initialized")
    run_start = time()

    spec.generate_only && return _run_generate_only(spec, manifest, run_start, progress)
    return _run_model(spec, manifest, run_start, progress)
end

if abspath(PROGRAM_FILE) == @__FILE__
    main()
end
