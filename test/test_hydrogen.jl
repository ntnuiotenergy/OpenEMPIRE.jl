function test_hydrogen_csv_loading_and_validation()
    @test !OpenEMPIRE.hydrogen_enabled(Dict{String, Any}())
    @test OpenEMPIRE.hydrogen_enabled(Dict("hydrogen" => true))

    mktempdir() do root
        dataset = _write_toy_csv_dataset(root)
        sets, params = OpenEMPIRE.read_data(dataset; format = :csv)
        @test !OpenEMPIRE.has_hydrogen(sets)
        @test isempty(params.Hydrogen.electrolyzerCapitalCost)

        gas_gate_error = try
            OpenEMPIRE.read_data(dataset; format = :csv, hydrogen = true)
            nothing
        catch err
            err
        end
        @test gas_gate_error isa ArgumentError
        @test occursin("hydrogen=true requires natural_gas=true", sprint(showerror, gas_gate_error))

        stochastic_error = try
            OpenEMPIRE.read_data(
                dataset;
                format = :csv,
                natural_gas = true,
                hydrogen = true,
                gas_scenarios = 2,
            )
            nothing
        catch err
            err
        end
        @test stochastic_error isa ArgumentError
        @test occursin("number_of_gas_scenarios=1", sprint(showerror, stochastic_error))
    end

    dataset = joinpath(@__DIR__, "..", "data", "full_model_int")
    isdir(dataset) || return @test_skip "full_model_int dataset is unavailable"
    sets, params = OpenEMPIRE.read_data(
        dataset;
        format = :csv,
        natural_gas = true,
        hydrogen = true,
        weather_scenarios = 1,
        gas_scenarios = 1,
    )
    periods = OpenEMPIRE.create_timestruct(7, 5, 4, 168, 2, 24, 1)
    @test OpenEMPIRE.has_hydrogen(sets)
    @test length(sets.Hydrogen.ProductionNode) == 36
    @test sets.Hydrogen.Generator == Set([
        "HydrogenCCGT",
        "HydrogenOCGT",
        "Hydrogenfuelcell",
    ])
    @test all(from <= to for (from, to) in sets.Hydrogen.Corridor)
    @test params.Hydrogen.hydrogenMWhPerTon == 33.3
    @test params.Hydrogen.storageInitialFraction == 0.5
    @test params.Hydrogen.reformerElectricityUse[("SMR", 1)] == -2 / 3
    @test params.Hydrogen.terminalPrice[("Spain", "PipelineH2Import", 2)] ≈
          2738.8080477634116
    @test isempty(OpenEMPIRE.validate_hydrogen(params, sets, periods))
    reduced_periods = OpenEMPIRE.create_timestruct(2, 5, 1, 24, 2, 24, 1)
    @test isempty(OpenEMPIRE.validate_hydrogen(params, sets, reduced_periods))

    missing = pop!(params.Hydrogen.reformerEfficiency, ("SMR", 1))
    issues = OpenEMPIRE.validate_hydrogen(params, sets, periods)
    @test any(occursin("reformerEfficiency is missing 1 required key", issue) for issue in issues)
    params.Hydrogen.reformerEfficiency[("SMR", 1)] = missing

    missing_storage_cost = pop!(params.Hydrogen.storageCapitalCost, ("SaltCavern", 1))
    issues = OpenEMPIRE.validate_hydrogen(params, sets, periods)
    @test any(occursin("storageCapitalCost is missing 1 required key", issue) for issue in issues)
    params.Hydrogen.storageCapitalCost[("SaltCavern", 1)] = missing_storage_cost

    missing_storage_om = pop!(params.Hydrogen.storageFixedOMCost, ("SteelTank", 1))
    issues = OpenEMPIRE.validate_hydrogen(params, sets, periods)
    @test any(occursin("storageFixedOMCost is missing 1 required key", issue) for issue in issues)
    params.Hydrogen.storageFixedOMCost[("SteelTank", 1)] = missing_storage_om

    params.Hydrogen.reformerElectricityUse[("SMR_CCS", 1)] = -0.1
    issues = OpenEMPIRE.validate_hydrogen(params, sets, periods)
    @test any(occursin("may be negative only", issue) for issue in issues)
end

function test_hydrogen_sparse_variables()
    dataset = joinpath(@__DIR__, "..", "data", "full_model_int")
    isdir(dataset) || return @test_skip "full_model_int dataset is unavailable"
    sets, _ = OpenEMPIRE.read_data(
        dataset;
        format = :csv,
        natural_gas = true,
        hydrogen = true,
    )
    periods = OpenEMPIRE.create_timestruct(
        1, 5, 1, 2, 0, 0, 1; operational_hours_per_year = 2,
    )
    model = JuMP.Model()
    OpenEMPIRE.create_variables(
        model,
        sets,
        periods;
        natural_gas = true,
        hydrogen = true,
    )
    @test length(model[:electrolyzerCapBuilt]) == 36
    @test length(model[:reformerCapBuilt]) == 105
    @test length(model[:hydrogenPipelineFlow]) == 376
    @test length(model[:hydrogenStorageLevel]) == 98
    @test length(model[:co2PipelineFlow]) == 348
    @test length(model[:hydrogenStorageCompressionPower]) == 98
    @test !haskey(JuMP.object_dictionary(JuMP.Model()), :electrolyzerCapBuilt)
end

function test_hydrogen_full_model_smoke()
    dataset = joinpath(@__DIR__, "..", "data", "full_model_int")
    isdir(dataset) || return @test_skip "full_model_int dataset is unavailable"
    sets, params = OpenEMPIRE.read_data(
        dataset;
        format = :csv,
        natural_gas = true,
        hydrogen = true,
    )
    periods = OpenEMPIRE.create_timestruct(
        1, 5, 1, 1, 0, 0, 1; operational_hours_per_year = 1,
    )
    params.WACC = 0.05
    params.discountRate = 0.05
    OpenEMPIRE.preprocess_params(
        params,
        sets,
        periods;
        natural_gas = true,
        hydrogen = true,
    )
    for generator in sets.Hydrogen.Generator
        @test params.genMargCost[generator][first(strat_periods(periods))] ≈
              get(params.genVariableOMCost, generator, 0.0) +
              OpenEMPIRE.co2_price(params, first(strat_periods(periods))) *
              OpenEMPIRE.co2_content(params, generator) * 3.6 /
              params.genEfficiency[generator][first(strat_periods(periods))]
    end
    model = JuMP.Model(HiGHS.Optimizer)
    JuMP.set_silent(model)
    OpenEMPIRE.create_variables(
        model, sets, periods; natural_gas = true, hydrogen = true,
    )
    OpenEMPIRE.create_constraints(
        model, sets, params, periods; natural_gas = true, hydrogen = true,
    )
    OpenEMPIRE.create_objective(
        model,
        sets,
        params,
        periods,
        Discounter(0.05, 1, periods);
        natural_gas = true,
        hydrogen = true,
    )
    @test haskey(JuMP.object_dictionary(model), :hydrogen_flow_balance)
    @test haskey(JuMP.object_dictionary(model), :co2_flow_balance)
    repurposed_arc = first(sets.Hydrogen.RepurposableGasCorridor)
    pipeline_arc = minmax(repurposed_arc...)
    strategic_period = first(strat_periods(periods))
    repurpose_coefficient = JuMP.normalized_coefficient(
        model[:hydrogen_pipeline_installed][pipeline_arc, strategic_period],
        model[:hydrogenRepurposedGasPipelineCapInstalled][repurposed_arc..., strategic_period],
    )
    @test abs(repurpose_coefficient) ≈
          params.Hydrogen.repurposeEnergyFlowFactor *
          params.NaturalGas.mwhPerTon / params.Hydrogen.hydrogenMWhPerTon
    objective = JuMP.objective_function(model)
    @test length(objective.terms) > 2000
    operational_period = first(periods)
    @test JuMP.coefficient(
        objective,
        model[:hydrogenImportTon]["Spain", "PipelineH2Import", operational_period],
    ) > 0
    JuMP.optimize!(model)
    @test JuMP.termination_status(model) == JuMP.MOI.OPTIMAL
    @test isfinite(JuMP.objective_value(model))
    components = OpenEMPIRE.objective_component_values(
        model, sets, params, periods, Discounter(0.05, 1, periods),
    )
    @test sum(values(components)) ≈ JuMP.objective_value(model) atol = 1.0e-6
    @test keys(components) == (
        :generator_investment,
        :storage_investment,
        :transmission_investment,
        :offshore_converter_investment,
        :load_shedding,
        :generator_operation,
        :natural_gas_terminal_import,
        :natural_gas_transport_shedding,
        :hydrogen_investment,
        :hydrogen_terminal_import,
        :hydrogen_reformer_operation,
        :hydrogen_transport_shedding,
        :industry_investment,
        :industry_steel_operation,
        :industry_cement_operation,
        :industry_ammonia_operation,
        :industry_refinery_shedding,
    )
    mktempdir() do output_dir
        solution_dir = OpenEMPIRE.write_solution_tables(output_dir, model, sets, params, periods)
        @test read(
            joinpath(solution_dir, "hydrogenProduction.csv"),
            String,
        ) == read(joinpath(solution_dir, "results_hydrogen_production.csv"), String)
        @test isfile(joinpath(solution_dir, "hydrogenCO2OperationalDuals.csv"))
        @test length(CSV.File(joinpath(solution_dir, "hydrogenPipelineFlow.csv"))) == 188
        @test length(CSV.File(joinpath(solution_dir, "co2Operations.csv"))) ==
              length(sets.Hydrogen.CO2DirectionalLink) +
              length(sets.Hydrogen.CO2SequestrationNode)

        # Tables added to match InternalEMPIRE's output set. Each has one row per
        # (node, operational period) family, and each writes both the native name
        # and the Python-style alias.
        operational_periods = length(collect(periods))
        for (native, alias, rows) in (
            ("transportElectricity.csv", "results_transport_electricity_operations.csv",
             length(OpenEMPIRE.natural_gas_onshore_nodes(sets)) * operational_periods),
            ("naturalGasForHydrogen.csv", "results_natural_gas_hydrogen.csv",
             length(sets.Hydrogen.ProductionNode) * length(sets.Hydrogen.ReformerPlant) *
             operational_periods),
            ("hydrogenUse.csv", "results_hydrogen_use.csv",
             length(sets.Hydrogen.ProductionNode) * operational_periods),
        )
            @test length(CSV.File(joinpath(solution_dir, native))) == rows
            @test read(joinpath(solution_dir, native), String) ==
                  read(joinpath(solution_dir, alias), String)
        end

        # hydrogenUse aggregates quantities the module already reports separately;
        # production must agree with the electrolyser + reformer totals.
        use_rows = CSV.File(joinpath(solution_dir, "hydrogenUse.csv"))
        produced = sum(row.Produced_ton for row in use_rows)
        elyzer = sum(
            OpenEMPIRE._solution_value(model[:electrolyzerHydrogen][n, t])
            for n in sets.Hydrogen.ProductionNode, t in periods
        )
        reformed = sum(
            OpenEMPIRE._solution_value(model[:reformerHydrogenTon][n, p, t])
            for n in sets.Hydrogen.ProductionNode, p in sets.Hydrogen.ReformerPlant,
                t in periods
        )
        @test produced ≈ elyzer + reformed atol = 1e-6
        # The out-of-sample tail of this test is deliberately absent. It asserted the
        # 14 Hydrogen/CO2 fixed-investment alias files and round-tripped them through
        # fix_investments_from_results!, which relies on the Hydrogen additions to
        # out_of_sample.jl. Those are not part of this PR: the extended out-of-sample
        # stack is still in review as PRs #18-#29. Everything above covers the
        # Hydrogen module itself; the OOS integration belongs on a branch carrying
        # both.
    end
end

function test_hydrogen_malformed_cell_errors()
    cases = (
        ("Period,Value\n1,alphabetic\n", "expected a number"),
        ("Period,Value\n1,NaN\n", "value must be finite"),
        ("Period,Value\n1,-1\n", "value must be non-negative"),
        ("Period,Value\n1,\n", "empty value"),
        ("Period,Value\n1,1\n1,2\n", "Duplicate Hydrogen key"),
        ("Period,Wrong\n1,1\n", "has headers"),
    )
    mktempdir() do root
        path = joinpath(root, "values.csv")
        for (contents, expected) in cases
            _write_csv(path, contents)
            error = try
                OpenEMPIRE._read_sector_period_values(
                    path,
                    ("Period", "Value"),
                    "Hydrogen",
                )
                nothing
            catch err
                err
            end
            @test error isa ArgumentError
            @test occursin(expected, sprint(showerror, error))
            @test occursin(path, sprint(showerror, error))
        end
    end
end

function test_hydrogen_oos_full_year_integration()
    source_config = Dict{String, Any}(
        "forecast_horizon_year" => 2025,
        "leap_years_investment" => 5,
        "north_sea" => false,
        "natural_gas" => true,
        "hydrogen" => true,
        "use_emission_cap" => false,
        "discount_rate" => 0.05,
        "wacc" => 0.05,
        "load_change_module" => false,
    )
    fixed_metadata = Dict{String, Any}(
        "provenance" => Dict{String, Any}(
            "structural_config" => OpenEMPIRE._oos_structural_config(source_config),
        ),
    )
    compatible = OpenEMPIRE.validate_oos_fixed_investment_compatibility(
        fixed_metadata,
        source_config,
    )
    @test "hydrogen" in compatible["required_equal"]
    @test_throws ArgumentError OpenEMPIRE.validate_oos_fixed_investment_compatibility(
        fixed_metadata,
        merge(source_config, Dict("hydrogen" => false)),
    )

    mktempdir() do root
        summaries = NamedTuple[]
        for tree_index in 1:24
            run_dir = joinpath(root, "tree$tree_index")
            rows = [
                "Source,Node,Technology,Period,Scenario,WeatherScenario,GasScenario,Season,Hour,Hydrogen_ton_per_h",
            ]
            append!(
                rows,
                "Import,A,PipelineH2Import,1,1,1,1,winter,$hour,$tree_index"
                for hour in 1:365
            )
            push!(rows, "Import,A,PipelineH2Import,1,1,1,1,peak1,1,999999")
            output_dir = joinpath(run_dir, "output")
            mkpath(output_dir)
            write(joinpath(output_dir, "hydrogenProduction.csv"), join(rows, '\n') * "\n")
            push!(summaries, (
                Tree = "tree$tree_index",
                Seed = tree_index,
                RunDirectory = run_dir,
                FullYearTreeIndex = tree_index,
            ))
        end
        result = OpenEMPIRE._stream_internalempire_full_year_csv(
            summaries,
            "hydrogenProduction.csv",
            joinpath(root, "combined"),
        )
        @test result.rows == 8760
        @test result.dummy_peak_rows_ignored == 24
        rows = collect(CSV.File(result.path))
        @test Int(first(rows).HourFullYear) == 1
        @test Int(last(rows).HourFullYear) == 8760
        @test all(Float64(row.Hydrogen_ton_per_h) != 999999.0 for row in rows)
    end
end

function test_hydrogen_oos_capacity_validation()
    cases = (
        ("Node,Period,Value\nA,1,alphabetic\n", "nonnumeric value"),
        ("Node,Period,Value\nA,1,NaN\n", "non-finite value"),
        ("Node,Period,Value\nA,1,Inf\n", "non-finite value"),
        ("Node,Period,Value\nA,1,-1\n", "negative value"),
        ("Node,Period,Value\nA,1.5,1\n", "fractional integer value"),
        ("Node,Period,Value\nA,999999999999999999999,1\n", "overflowing integer value"),
        ("Node,Period,Value\nA,1,\n", "missing value"),
        ("Node,Period,Value\nA,1,1\nA,1,2\n", "duplicate key"),
    )
    mktempdir() do root
        path = joinpath(root, "hydrogen.csv")
        for (contents, expected) in cases
            write(path, contents)
            error = try
                OpenEMPIRE._read_oos_capacity_table(
                    root,
                    "hydrogen.csv",
                    ("Node", "Period"),
                    "Value",
                )
                nothing
            catch err
                err
            end
            @test error isa ArgumentError
            message = sprint(showerror, error)
            @test occursin("Malformed Hydrogen fixed-investment file $path", message)
            @test occursin(expected, lowercase(message))
            @test occursin("data row", message)
        end
        write(path, "Node,Period,Other\nA,1,1\n")
        error = try
            OpenEMPIRE._read_oos_capacity_table(
                root,
                "hydrogen.csv",
                ("Node", "Period"),
                "Value",
            )
            nothing
        catch err
            err
        end
        @test error isa ArgumentError
        @test occursin(path, sprint(showerror, error))
        @test occursin("missing column(s) Value", sprint(showerror, error))
        write(path, "Node,Period,Value\n")
        @test_throws ArgumentError OpenEMPIRE._read_oos_capacity_table(
            root,
            "hydrogen.csv",
            ("Node", "Period"),
            "Value",
        )
    end
end

# ---------------------------------------------------------------------------
# Hydrogen storage charge/discharge rates and compression electricity per storage type.
# ---------------------------------------------------------------------------

const _H2_STORAGE_FILES = Dict(
    :charge => ("StorageChargeRate.csv", "H2Storage,Charge_rate_(1/h)\n"),
    :discharge => ("StorageDischargeRate.csv", "H2Storage,Discharge_rate_(1/h)\n"),
    :compression => ("StorageCompressionPower.csv", "H2Storage,Compression_(MWh/ton)\n"),
)

# Values in data/full_model_int (Danish Energy Agency storage data, v0011).
const _H2_DEA_STORAGE = Dict(
    :charge => Dict("SaltCavern" => 0.0012, "SteelTank" => 0.05),
    :discharge => Dict("SaltCavern" => 0.0042, "SteelTank" => 1.0),
    :compression => Dict("SaltCavern" => 0.333, "SteelTank" => 4.0),
)

# Copy of data/test with hydrogen imports priced out. `tables` maps :charge, :discharge
# or :compression to Dict(storage => value) or to raw CSV text. `constant` sets the value
# of the superseded storage_compression_mwh_per_ton row of Constants.csv, or removes the
# row (:drop). `drop_storage` removes that storage type from every node.
function _hydrogen_storage_dataset(root; tables = Dict(), constant = :keep, drop_storage = nothing)
    mkpath(root)
    dataset = joinpath(root, "storage_dataset")
    cp(joinpath(pkgdir(OpenEMPIRE), "data", "test"), dataset)
    path = joinpath(dataset, "Hydrogen", "H2TerminalCapitalCost.csv")
    lines = readlines(path)
    rows = [lines[1]]
    for line in lines[2:end]
        fields = split(line, ",")
        fields[end] = "99999999"
        push!(rows, join(fields, ","))
    end
    write(path, join(rows, "\n") * "\n")
    constants_path = joinpath(dataset, "Hydrogen", "Constants.csv")
    key = "storage_compression_mwh_per_ton,"
    lines = readlines(constants_path)
    if constant === :drop
        filter!(line -> !startswith(line, key), lines)
    elseif constant isa Real
        lines = [startswith(line, key) ? "$(key)$(constant),MWh/tonne,test value" : line
                 for line in lines]
    end
    write(constants_path, join(lines, "\n") * "\n")
    if drop_storage !== nothing
        capacity_path = joinpath(dataset, "Hydrogen", "StorageMaxCapacity.csv")
        lines = filter(line -> split(line, ",")[2] != drop_storage, readlines(capacity_path))
        write(capacity_path, join(lines, "\n") * "\n")
    end
    for (kind, values) in tables
        filename, header = _H2_STORAGE_FILES[kind]
        contents = values isa AbstractString ? values :
                   header * join(("$storage,$value\n" for (storage, value) in values), "")
        write(joinpath(dataset, "Hydrogen", filename), contents)
    end
    return dataset
end

_h2_storage_read(dataset) = OpenEMPIRE.read_data(
    dataset; format = :csv, natural_gas = true, hydrogen = true,
)

# Two strategic periods of one 24-hour day. Electrolysers and reformers are switched
# off in the `outage` hours, so the constant hydrogen demand of those hours must come
# from storage: a small case in which storage is needed and the rate limits matter.
function _hydrogen_storage_model(dataset; outage = 13:24)
    sets, params = _h2_storage_read(dataset)
    periods = OpenEMPIRE.create_timestruct(2, 5, 1, 24, 0, 0, 1)
    params.WACC = 0.05
    params.discountRate = 0.05
    OpenEMPIRE.preprocess_params(params, sets, periods; natural_gas = true, hydrogen = true)
    model = JuMP.Model(HiGHS.Optimizer)
    JuMP.set_silent(model)
    OpenEMPIRE.create_variables(model, sets, periods; natural_gas = true, hydrogen = true)
    OpenEMPIRE.create_constraints(model, sets, params, periods; natural_gas = true, hydrogen = true)
    OpenEMPIRE.create_objective(
        model, sets, params, periods, Discounter(0.05, 1, periods);
        natural_gas = true, hydrogen = true,
    )
    hydrogen = OpenEMPIRE.hydrogen_sets(sets)
    for strategic_period in strat_periods(periods),
        (hour, operational_period) in enumerate(strategic_period)
        hour in outage || continue
        for node in hydrogen.ProductionNode
            JuMP.fix(model[:electrolyzerElectricity][node, operational_period], 0.0; force = true)
        end
        for node in hydrogen.ReformerLocation, plant in hydrogen.ReformerPlant
            JuMP.fix(model[:reformerHydrogenTon][node, plant, operational_period], 0.0; force = true)
        end
    end
    JuMP.optimize!(model)
    @test JuMP.termination_status(model) == JuMP.MOI.OPTIMAL
    return (; model, sets, params, periods, objective = JuMP.objective_value(model))
end

# Largest hourly charge and discharge as a fraction of installed tonnes, per storage pair
# and strategic period with installed capacity.
function _h2_storage_usage(run)
    usage = Dict{Tuple{String, String, Int}, NamedTuple}()
    for (index, strategic_period) in enumerate(strat_periods(run.periods)),
        (node, storage) in OpenEMPIRE.hydrogen_sets(run.sets).StoragesOfNode
        installed = JuMP.value(run.model[:hydrogenStorageCapInstalled][node, storage, strategic_period])
        installed > 1e-6 || continue
        charge = maximum(JuMP.value(run.model[:hydrogenStorageCharge][node, storage, t]) for t in strategic_period)
        discharge = maximum(JuMP.value(run.model[:hydrogenStorageDischarge][node, storage, t]) for t in strategic_period)
        usage[(node, storage, index)] = (; installed, charge = charge / installed, discharge = discharge / installed)
    end
    return usage
end

# Every hour: charge and discharge within rate x installed tonnes, so zero without
# installed capacity, and compression electricity = coefficient of the type x charge.
function _h2_test_storage_limits(run)
    hydrogen = run.params.Hydrogen
    for strategic_period in strat_periods(run.periods),
        (node, storage) in OpenEMPIRE.hydrogen_sets(run.sets).StoragesOfNode,
        t in strategic_period
        installed = JuMP.value(run.model[:hydrogenStorageCapInstalled][node, storage, strategic_period])
        charge = JuMP.value(run.model[:hydrogenStorageCharge][node, storage, t])
        discharge = JuMP.value(run.model[:hydrogenStorageDischarge][node, storage, t])
        @test charge <= hydrogen.storageChargeRate[storage] * installed + 1e-6
        @test discharge <= hydrogen.storageDischargeRate[storage] * installed + 1e-6
        if installed <= 1e-9
            @test max(charge, discharge) <= 1e-9
        end
        @test JuMP.value(run.model[:hydrogenStorageCompressionPower][node, storage, t]) ≈
              hydrogen.storageCompressionMWhPerTon[storage] * charge atol = 1e-6
    end
end

function test_hydrogen_storage_rate_inputs()
    data_root = joinpath(pkgdir(OpenEMPIRE), "data")
    sets, params = _h2_storage_read(joinpath(data_root, "test"))
    storages = Set(OpenEMPIRE.hydrogen_sets(sets).Storage)
    @test storages == Set(["SaltCavern", "SteelTank"])
    # data/test has none of the three files: rate 1.0 and compression 0.333.
    @test params.Hydrogen.storageChargeRate == Dict(s => 1.0 for s in storages)
    @test params.Hydrogen.storageDischargeRate == Dict(s => 1.0 for s in storages)
    @test params.Hydrogen.storageCompressionMWhPerTon == Dict(s => 0.333 for s in storages)
    periods = OpenEMPIRE.create_timestruct(3, 5, 1, 1, 0, 0, 1)
    @test isempty(OpenEMPIRE.validate_hydrogen(params, sets, periods))
    params.Hydrogen.storageChargeRate["SaltCavern"] = 0.0
    @test occursin(
        "Hydrogen.storageChargeRate[SaltCavern] must be positive",
        join(OpenEMPIRE.validate_hydrogen(params, sets, periods), "\n"),
    )

    # data/full_model_int has the three files.
    full_model = joinpath(data_root, "full_model_int")
    if isdir(full_model)
        _, full_params = _h2_storage_read(full_model)
        @test full_params.Hydrogen.storageChargeRate == _H2_DEA_STORAGE[:charge]
        @test full_params.Hydrogen.storageDischargeRate == _H2_DEA_STORAGE[:discharge]
        @test full_params.Hydrogen.storageCompressionMWhPerTon == _H2_DEA_STORAGE[:compression]
    end

    mktempdir() do root
        # Without StorageCompressionPower.csv, the superseded Constants.csv row still sets
        # the compression of every storage type (0.333 if the row is left out too). With
        # the file, the file is used.
        for (index, (constant, tables, expected)) in enumerate((
            (0.83, Dict(), Dict(s => 0.83 for s in storages)),
            (:drop, Dict(), Dict(s => 0.333 for s in storages)),
            (0.83, Dict(:compression => _H2_DEA_STORAGE[:compression]), _H2_DEA_STORAGE[:compression]),
        ))
            dataset = _hydrogen_storage_dataset(joinpath(root, "constant$index"); constant, tables)
            @test last(_h2_storage_read(dataset)).Hydrogen.storageCompressionMWhPerTon == expected
        end
        # Any other unknown constant is still rejected.
        unknown = _hydrogen_storage_dataset(joinpath(root, "unknown_constant"))
        open(joinpath(unknown, "Hydrogen", "Constants.csv"), "a") do io
            write(io, "mystery_constant,1.0,unit,test\n")
        end
        @test_throws ArgumentError _h2_storage_read(unknown)

        # Malformed files are rejected while reading, naming the file.
        for (index, (kind, contents, expected)) in enumerate((
            (:charge, "H2Storage,Charge_rate_(1/h)\nSaltCavern,0\nSteelTank,0.05\n", "value must be positive"),
            (:discharge, "H2Storage,Discharge_rate_(1/h)\nSaltCavern,0.0042\nSteelTank,0\n", "value must be positive"),
            (:compression, "H2Storage,Compression_(MWh/ton)\nSaltCavern,-0.1\nSteelTank,4\n", "must be non-negative"),
            (:charge, "H2Storage,Rate\nSaltCavern,0.1\nSteelTank,0.1\n", "has headers"),
        ))
            dataset = _hydrogen_storage_dataset(joinpath(root, "bad$index"); tables = Dict(kind => contents))
            err = try
                _h2_storage_read(dataset)
                nothing
            catch e
                e
            end
            @test err isa ArgumentError
            @test occursin(expected, sprint(showerror, err))
            @test occursin(first(_H2_STORAGE_FILES[kind]), sprint(showerror, err))
        end

        # Rates above one per hour and incomplete or unknown storage types fail validation.
        for (index, (tables, expected)) in enumerate((
            (Dict(:charge => Dict("SaltCavern" => 1.5, "SteelTank" => 0.05)),
             "Hydrogen.storageChargeRate[SaltCavern] must be at most 1.0"),
            (Dict(:discharge => Dict("SaltCavern" => 0.0042, "SteelTank" => 1.2)),
             "Hydrogen.storageDischargeRate[SteelTank] must be at most 1.0"),
            (Dict(:discharge => Dict("SaltCavern" => 0.0042)),
             "Hydrogen.storageDischargeRate does not exactly cover Storage"),
            (Dict(:compression => Dict("SaltCavern" => 0.333, "SteelTank" => 4.0, "Balloon" => 1.0)),
             "Hydrogen.storageCompressionMWhPerTon does not exactly cover Storage"),
        ))
            dataset = _hydrogen_storage_dataset(joinpath(root, "invalid$index"); tables)
            invalid_sets, invalid = _h2_storage_read(dataset)
            messages = join(OpenEMPIRE.validate_hydrogen(invalid, invalid_sets, periods), "\n")
            @test occursin(expected, messages)
        end
    end
end

function test_hydrogen_storage_rate_model()
    mktempdir() do root
        # Every operational period built by create_timestruct lasts one hour.
        periods = OpenEMPIRE.create_timestruct(2, 5, 1, 24, 0, 0, 1)
        @test all(duration(t) == 1 for t in periods)

        # 1. Without the new files (rate 1.0, compression 0.333) the optimum equals the
        #    formulation before this change, i.e. with the two rate constraints deleted.
        default = _hydrogen_storage_model(_hydrogen_storage_dataset(joinpath(root, "default")))
        _h2_test_storage_limits(default)
        default_usage = _h2_storage_usage(default)
        @test !isempty(default_usage)
        @test all(storage == "SaltCavern" for (_, storage, _) in keys(default_usage))
        for name in (:hydrogen_storage_charge_rate, :hydrogen_storage_discharge_rate)
            for constraint in default.model[name]
                JuMP.delete(default.model, constraint)
            end
            JuMP.unregister(default.model, name)
        end
        JuMP.optimize!(default.model)
        @test JuMP.termination_status(default.model) == JuMP.MOI.OPTIMAL
        @test JuMP.objective_value(default.model) ≈ default.objective rtol = 1e-9

        # 2. Each limit binding with the DEA rates. A long outage makes charging scarce,
        #    a short one discharging.
        for (label, drop_storage, outage, storage, flow, rate) in (
            ("cavern_charge", "SteelTank", 13:24, "SaltCavern", :charge, 0.0012),
            ("cavern_discharge", "SteelTank", 21:24, "SaltCavern", :discharge, 0.0042),
            ("tank_charge", "SaltCavern", 9:24, "SteelTank", :charge, 0.05),
        )
            run = _hydrogen_storage_model(
                _hydrogen_storage_dataset(joinpath(root, label); tables = _H2_DEA_STORAGE, drop_storage);
                outage,
            )
            _h2_test_storage_limits(run)
            usage = _h2_storage_usage(run)
            @test !isempty(usage)
            for ((_, used, _), u) in usage
                @test used == storage
                @test getfield(u, flow) ≈ rate rtol = 1e-6
            end
        end

        # 3. Both types with the DEA values: steel tanks replace caverns, the cost rises,
        #    and each type has its own compression coefficient.
        dea = _hydrogen_storage_model(_hydrogen_storage_dataset(joinpath(root, "dea"); tables = _H2_DEA_STORAGE))
        _h2_test_storage_limits(dea)
        dea_usage = _h2_storage_usage(dea)
        @test !isempty(dea_usage)
        @test all(storage == "SteelTank" for (_, storage, _) in keys(dea_usage))
        @test dea.objective > default.objective
        t = first(first(strat_periods(dea.periods)))
        for (node, storage) in OpenEMPIRE.hydrogen_sets(dea.sets).StoragesOfNode
            @test JuMP.normalized_coefficient(
                dea.model[:hydrogen_storage_compression][(node, storage), t],
                dea.model[:hydrogenStorageCharge][node, storage, t],
            ) == -_H2_DEA_STORAGE[:compression][storage]
        end

        # 4. The limit itself: fix the installed tonnes of one storage and maximise its
        #    charge or discharge in hour 12 of a day without outage. The maximum is
        #    rate x installed, so zero without capacity and twice as much for twice the size.
        lp = _hydrogen_storage_model(
            _hydrogen_storage_dataset(joinpath(root, "lp"); tables = _H2_DEA_STORAGE); outage = 1:0,
        )
        hydrogen = OpenEMPIRE.hydrogen_sets(lp.sets)
        sp = first(strat_periods(lp.periods))
        hour = collect(sp)[12]
        node = first(n for (n, s) in hydrogen.StoragesOfNode if s == "SaltCavern")
        @test (node, "SteelTank") in hydrogen.StoragesOfNode
        for storage in ("SaltCavern", "SteelTank"), installed in (0.0, 1.0, 2.0)
            JuMP.fix(lp.model[:hydrogenStorageCapInstalled][node, storage, sp], installed; force = true)
            for (variable, kind) in ((:hydrogenStorageCharge, :charge), (:hydrogenStorageDischarge, :discharge))
                JuMP.@objective(lp.model, Max, lp.model[variable][node, storage, hour])
                JuMP.optimize!(lp.model)
                @test JuMP.termination_status(lp.model) == JuMP.MOI.OPTIMAL
                @test JuMP.objective_value(lp.model) ≈ _H2_DEA_STORAGE[kind][storage] * installed atol = 1e-6
            end
        end

        # 5. With two-hour operational periods the limit is rate x 2 h x installed tonnes.
        two_hour = TwoLevel(2, 5, RepresentativePeriods(8760, [1.0], [SimpleTimes(12, 2)]); op_per_strat = 8760)
        sets, params = _h2_storage_read(_hydrogen_storage_dataset(joinpath(root, "two_hour"); tables = _H2_DEA_STORAGE))
        params.WACC = 0.05
        params.discountRate = 0.05
        OpenEMPIRE.preprocess_params(params, sets, two_hour; natural_gas = true, hydrogen = true)
        model = JuMP.Model()
        OpenEMPIRE.create_variables(model, sets, two_hour; natural_gas = true, hydrogen = true)
        OpenEMPIRE.create_constraints(model, sets, params, two_hour; natural_gas = true, hydrogen = true)
        sp = first(strat_periods(two_hour))
        t = first(sp)
        @test duration(t) == 2
        for (node, storage) in OpenEMPIRE.hydrogen_sets(sets).StoragesOfNode,
            (name, kind) in ((:hydrogen_storage_charge_rate, :charge), (:hydrogen_storage_discharge_rate, :discharge))
            @test JuMP.normalized_coefficient(
                model[name][(node, storage), sp, t], model[:hydrogenStorageCapInstalled][node, storage, sp],
            ) == -2 * _H2_DEA_STORAGE[kind][storage]
        end
    end
end
