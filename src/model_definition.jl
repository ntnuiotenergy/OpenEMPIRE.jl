"""
    create_timestruct(
        npers,
        years_period,
        nseasons,
        hours_season,
        npeaks,
        hours_peak,
        nscens = 1;
        operational_hours_per_year = 8760,
    )

Create EMPIRE's strategic and operational time structure.

`operational_hours_per_year` is the physical duration represented by each
strategic year. It defaults to 8760 for the existing representative-period
formulation. The InternalEMPIRE-equivalent full-year OOS formulation keeps the
default while solving each 365-hour chunk with one regular season and one
one-hour dummy peak. This gives each regular hour multiplicity
`(8760 - 1) / 365` and the dummy peak multiplicity one. A chronological fixture
can instead set the physical duration to the fixture length.
"""
function create_timestruct(
    npers,
    years_period,
    nseasons,
    hours_season,
    npeaks,
    hours_peak,
    nscens = 1;
    operational_hours_per_year = 8760,
)
    annual_hours = Int(operational_hours_per_year)
    annual_hours > 0 || throw(ArgumentError("operational_hours_per_year must be positive"))
    nseasons > 0 || throw(ArgumentError("nseasons must be positive"))
    hours_season > 0 || throw(ArgumentError("hours_season must be positive"))
    npeaks >= 0 || throw(ArgumentError("npeaks must be non-negative"))
    hours_peak >= 0 || throw(ArgumentError("hours_peak must be non-negative"))
    nscens > 0 || throw(ArgumentError("nscens must be positive"))

    # Create a representative period for each season and peak day
    # Use OperationalScenarios for multiple scenarios with equal probability
    if nscens > 1
        seasons = [OperationalScenarios([SimpleTimes(hours_season, 1) for sc in 1:nscens]) for _ in 1:nseasons]
        peaks = [OperationalScenarios([SimpleTimes(hours_peak, 1) for sc in 1:nscens]) for _ in 1:npeaks]
    else
        seasons = [SimpleTimes(hours_season, 1) for _ in 1:nseasons]
        peaks = [SimpleTimes(hours_peak, 1) for _ in 1:npeaks]
    end

    peak_hours = hours_peak * npeaks
    peak_hours <= annual_hours || throw(ArgumentError(
        "Modeled peak hours ($peak_hours) exceed operational_hours_per_year ($annual_hours)",
    ))

    # Give each season an equal share of each year outside peak periods
    seasons_share = [(annual_hours - peak_hours) / (annual_hours * nseasons) for _ in seasons]

    # Count each modeled peak hour once per year.
    peaks_share = [hours_peak / annual_hours for _ in peaks]

    # Create representative periods for each year
    repr_periods = RepresentativePeriods(
        annual_hours,
        vcat(seasons_share, peaks_share),
        vcat(seasons, peaks),
    )

    # Return a two level structure with yearly resolution
    return TwoLevel(npers, years_period, repr_periods; op_per_strat = annual_hours)
end

_report_progress(::Nothing, message) = nothing

function _report_progress(progress, message)
    progress(message)
    return nothing
end

function create_variables(
    emp::JuMP.AbstractModel,
    sets,
    periods::TimeStruct.TimeStructure;
    natural_gas::Bool = false,
    hydrogen::Bool = false,
    gas_transport_demand::Bool = natural_gas,
    industry::Bool = false,
    progress = nothing,
)

    # Index sets
    N = nodes(sets)
    G = generators(sets)
    S = storages(sets)

    T = periods
    SP = strat_periods(periods)

    @info "Declaring variables"
    _report_progress(progress, "Declaring JuMP variables")
    # Investments in new generator capacity and tracking installed capacity
    @variable(emp, genInvCap[N, G, SP] >= 0; container = IndexedVarArray)
    @variable(emp, genInstalledCap[N, G, SP] >= 0; container = IndexedVarArray)

    # Investments in new transmission capacity and tracking installed capacity
    @variable(emp, transmissionInvCap[N, N, SP] >= 0; container = IndexedVarArray)
    @variable(emp, transmissionInstalledCap[N, N, SP] >= 0; container = IndexedVarArray)

    # Investment in offshore energy-hub converter capacity and tracking installed capacity.
    # Hubs generate nothing, so what limits the power they can route is the converter
    # equipment on the platform, which has to be built and paid for.
    HUB = collect(offshore_energy_hubs(sets))
    @variable(emp, offshoreConvInvCap[HUB, SP] >= 0; container = IndexedVarArray)
    @variable(emp, offshoreConvInstalledCap[HUB, SP] >= 0; container = IndexedVarArray)

    # Investment in new storage capacity and tracking installed capacity
    @variable(emp, storPWInvCap[N, S, SP] >= 0; container = IndexedVarArray)
    @variable(emp, storPWInstalledCap[N, S, SP] >= 0; container = IndexedVarArray)
    @variable(emp, storENInvCap[N, S, SP] >= 0; container = IndexedVarArray)
    @variable(emp, storENInstalledCap[N, S, SP] >= 0; container = IndexedVarArray)

    # Operational variables, generation, storage charge/discharge and load shedding
    @variable(emp, genOperational[N, G, T] >= 0; container = IndexedVarArray)
    @variable(emp, transmissionOperational[N, N, T] >= 0; container = IndexedVarArray)
    @variable(emp, storCharge[N, S, T] >= 0; container = IndexedVarArray)
    @variable(emp, storDischarge[N, S, T] >= 0; container = IndexedVarArray)
    @variable(emp, storOperational[N, S, T] >= 0; container = IndexedVarArray)
    @variable(emp, loadShed[N, T] >= 0; container = IndexedVarArray)

    # Insert sparse variables
    @info "Inserting variables into sparse arrays - strategic variables"
    _report_progress(progress, "Indexing strategic variables")
    for (n, g) in node_generators(sets), sp in SP
        unsafe_insertvar!(genInvCap, n, g, sp)
        unsafe_insertvar!(genInstalledCap, n, g, sp)
    end
    for (n, m) in bidir_arcs(sets), sp in SP
        unsafe_insertvar!(transmissionInvCap, n, m, sp)
        unsafe_insertvar!(transmissionInstalledCap, n, m, sp)
    end
    for n in HUB, sp in SP
        unsafe_insertvar!(offshoreConvInvCap, n, sp)
        unsafe_insertvar!(offshoreConvInstalledCap, n, sp)
    end
    for (n, s) in node_storages(sets), sp in SP
        unsafe_insertvar!(storPWInvCap, n, s, sp)
        unsafe_insertvar!(storENInvCap, n, s, sp)
        unsafe_insertvar!(storPWInstalledCap, n, s, sp)
        unsafe_insertvar!(storENInstalledCap, n, s, sp)
    end
    @info "Inserting variables into sparse arrays - operational variables"
    @info "Total time periods: $(length(T))"
    @info "Generator operational variables: $(length(node_generators(sets)) * length(T))"
    _report_progress(
        progress,
        "Indexing operational variables ($(length(T)) time steps, $(length(node_generators(sets)) * length(T)) generator entries)",
    )
    for (n, g) in node_generators(sets), t in T
        unsafe_insertvar!(genOperational, n, g, t)
    end
    @info "Transmission operational variables: $(length(arcs(sets)) * length(T))"
    _report_progress(progress, "Indexing transmission operational variables ($(length(arcs(sets)) * length(T)) entries)")
    for (n, m) in arcs(sets), t in T
        unsafe_insertvar!(transmissionOperational, n, m, t)
    end
    @info "Storage operational variables: $(length(node_storages(sets)) * length(T))"
    _report_progress(progress, "Indexing storage operational variables ($(length(node_storages(sets)) * length(T)) entries)")
    for (n, s) in node_storages(sets), t in T
        unsafe_insertvar!(storCharge, n, s, t)
        unsafe_insertvar!(storDischarge, n, s, t)
        unsafe_insertvar!(storOperational, n, s, t)
    end
    @info "Load shedding variables: $(length(N) * length(T))"
    _report_progress(progress, "Indexing load-shedding variables ($(length(N) * length(T)) entries)")
    for n in N, t in T
        unsafe_insertvar!(loadShed, n, t)
    end
    natural_gas && create_natural_gas_variables!(
        emp, sets, periods; transport_demand = gas_transport_demand,
    )
    hydrogen && create_hydrogen_variables!(emp, sets, periods)
    industry && create_industry_variables!(emp, sets, periods)
    return
end

function create_objective(
    emp::JuMP.AbstractModel,
    sets,
    par,
    periods::TimeStructure,
    discounter::Discounter;
    natural_gas::Bool = false,
    hydrogen::Bool = false,
    industry::Bool = false,
    progress = nothing,
)
    @info "Creating objective function"
    _report_progress(progress, "Creating objective function")

    components = objective_component_expressions(emp, sets, par, periods, discounter)

    return @objective(emp, Min, sum(values(components)))
end

# `include_investment_constraints` gates the investment-linking constraints. The
# controlled parity fixtures pin every investment variable to zero and set installed
# capacity exogenously; the linking constraints make that infeasible. Defaults to
# true, so ordinary model building is unchanged.
# Create all constraints in the model
function create_constraints(
    emp::JuMP.AbstractModel,
    sets,
    par,
    periods::TimeStructure;
    offshore_transmission_cap::Bool = true,
    include_investment_constraints::Bool = true,
    natural_gas::Bool = false,
    hydrogen::Bool = false,
    # InternalEMPIRE declares natural-gas transport demand in its Hydrogen block.
    gas_transport_demand::Bool = natural_gas,
    industry::Bool = false,
    progress = nothing,
)
    @info "Creating constraints"
    _report_progress(progress, "Creating constraints")

    N = nodes(sets)
    G = generators(sets)
    T = periods

    genOp = emp[:genOperational]
    storCharge = emp[:storCharge]
    storDischarge = emp[:storDischarge]
    trOp = emp[:transmissionOperational]
    shed = emp[:loadShed]
    if hydrogen || industry
        _sector_period_context(emp, periods, par.NaturalGas.gasScenarioCount)
    end
    if hydrogen
        _hydrogen_electricity_context!(emp, sets, par)
    end

    @info "Flow balance constraints: $((length(N)) * length(T))"
    _report_progress(progress, "Creating flow-balance constraints ($(length(N) * length(T)) constraints)")
    @constraint(
        emp,
        flow_balance[n in N, t in T],
        sum(genOp[n, g, t] for g in G) + sum(discharge_eff(par, s) * storDischarge[n, s, t] - storCharge[n, s, t] for s in storages(sets, n)) +
            sum(line_eff(par, m, n) * trOp[m, n, t] for (m, n, t) in SparseVariables.select(trOp, :, n, t)) - sum(trOp[n, :, t]) +
            shed[n, t] -
            (
                natural_gas ?
                natural_gas_pipeline_electricity_demand(emp, sets, par, n, t) :
                0.0
            ) -
            (hydrogen ? hydrogen_electricity_demand(emp, sets, par, n, t) : 0.0) -
            (industry ? industry_electricity_demand(emp, sets, par, n, t) : 0.0) ==
            load(par, n, t)
    )

    if !include_investment_constraints
        @info "Omitting investment-only constraints for fixed-capacity evaluation"
        _report_progress(progress, "Omitting investment-only constraints")
    end

    create_generator_constraints(
        emp,
        sets,
        par,
        periods;
        include_investment_constraints,
        progress,
    )
    create_storage_constraints(
        emp,
        sets,
        par,
        periods;
        include_investment_constraints,
        progress,
    )
    create_transmission_constraints(
        emp,
        sets,
        par,
        periods;
        offshore_transmission_cap,
        include_investment_constraints,
        progress,
    )
    create_emission_constraints(emp, sets, par, periods; hydrogen, industry, progress)
    natural_gas && create_natural_gas_constraints!(
        emp, sets, par, periods; transport_demand = gas_transport_demand,
    )
    hydrogen && create_hydrogen_constraints!(
        emp,
        sets,
        par,
        periods;
        include_investment_constraints,
    )
    industry && create_industry_constraints!(
        emp, sets, par, periods; include_investment_constraints,
    )
    return nothing

end

# Calculate the total duration of all strategic periods from spp to sp (inclusive)
# Return Inf if spp < sp
"""
    offshore_conv_investment_expr(emp, sets, par, sp)

Annuitised investment cost of offshore energy-hub converter capacity built in `sp`.

Zero when the dataset has no hubs. If it has hubs but ships no converter costs the
capacity would be unpriced rather than unavailable, so that case warns instead of
silently building free converters.
"""
function offshore_conv_investment_expr(emp::JuMP.AbstractModel, sets, par, sp)
    hubs = offshore_energy_hubs(sets)
    isempty(hubs) && return zero(JuMP.AffExpr)
    cost = offshore_conv_invest_cost(par, sp)
    if cost === nothing
        @warn(
            "Offshore energy hubs are present but the dataset has no " *
            "Transmission/OffshoreConverterCapitalCost.csv, so converter capacity is " *
            "free. Add the cost table, or remove the hubs from Sets/OffshoreEnergyHub.csv.",
            maxlog = 1,
        )
        return zero(JuMP.AffExpr)
    end
    convInv = emp[:offshoreConvInvCap]
    return sum(cost * convInv[n, sp] for n in hubs; init = zero(JuMP.AffExpr))
end

function duration_aggr(sp, spp, strat_periods)
    spp < sp && return Inf
    return sum(duration_strat(p) for p in strat_periods if p >= sp && p < spp; init = 0)
end

function create_generator_constraints(
    emp::JuMP.AbstractModel,
    sets,
    par,
    periods::TimeStructure;
    include_investment_constraints::Bool = true,
    progress = nothing,
)
    @info "Creating generator constraints"
    _report_progress(progress, "Creating generator constraints")
    N = nodes(sets)
    SP = strat_periods(periods)

    genOp = emp[:genOperational]
    genCap = emp[:genInstalledCap]
    genInv = emp[:genInvCap]

    # Generation capacity constraints
    @info " - capacity constraints: $(length(node_generators(sets)) * length(periods))"
    _report_progress(progress, "Creating generator capacity constraints ($(length(node_generators(sets)) * length(periods)) constraints)")
    @constraint(
        emp,
        gen_max_prod[n in N, g in generators(sets, n), sp in SP, t in sp],
        genOp[n, g, t] <= gencap_avail(par, n, g, t) * genCap[n, g, sp]
    )

    # Ramping Constraints (thermal generators only)
    @info " - ramping constraints (thermal generators only)"
    _report_progress(progress, "Creating generator ramping constraints")
    @constraint(
        emp,
        gen_ramping[n in N, g in generators(sets, n), sp in SP, (prev, t) in withprev(sp); !isnothing(prev) && is_thermal(sets, g)],
        genOp[n, g, t] <= genOp[n, g, prev] + rampup_cap(par, g) * genCap[n, g, sp]
    )

    # Generation limit for hydropower plants
    @info " - generation limit constraints for regulated hydropower for each operational scenario"
    _report_progress(progress, "Creating regulated hydropower scenario constraints")
    @constraint(
        emp,
        gen_hydro_limit[n in N, g in generators(sets, n), sc in opscenarios(periods); is_reg_hydro(sets, g)],
        sum(genOp[n, g, t] for t in sc) <= max_hydro_gen(par, n, sc)
    )
    
    #------------- changed hydropower limit constraints to be per node and strategic period, instead of per generator and operational scenario  ------------------
    
    @info " - generation limit constraints for hydropower for each node and strategic period"
    _report_progress(progress, "Creating node hydropower limit constraints")
    @constraint(
    emp,
    gen_hydro_node_limit[n in N, sp in SP, sc in 1:_opscenario_count(sp); !isnothing(max_hydro_node(par, n))],
    sum( multiple_strat(sp, t) * genOp[n, g, t] for g in generators(sets, n) if is_hydro(sets, g) for rp in repr_periods(sp) for (scenario_index, scenario) in enumerate(opscenarios(rp)) if scenario_index == sc for t in scenario; init = 0.0) <= max_hydro_node(par, n)
    )

    #-------------------------------------------------------------------------------------------------------------------------------------------------------------

    create_bioenergy_constraints(emp, sets, par, periods; progress)

    include_investment_constraints || return nothing

    # Tracking installed capacity from investments across strategic periods that are within
    # the technology lifetime
    @info " - installed capacity constraints: $(length(node_generators(sets)) * length(SP))"
    _report_progress(progress, "Creating generator installed-capacity tracking constraints ($(length(node_generators(sets)) * length(SP)) constraints)")
    @constraint(
        emp,
        installed_cap_gen[n in N, g in generators(sets, n), sp in SP],
        # An investment in period spp stays installed for lifetime/leap_years periods and retires
        # once `lifetime` years have elapsed. Python (empire.py lifetime_rule_gen) keeps it while
        # i - j <= lifetime/LeapYears - 1, i.e. while elapsed years <= lifetime - leap_years.
        # `duration_aggr` is the elapsed years (spp start -> sp start), so the cutoff must subtract
        # one strategic period; using `<= lifetime` alone over-extends every asset by one period.
        sum(genInv[n, g, spp] for spp in SP if duration_aggr(spp, sp, SP) <= gen_lifetime(par, g) - duration_strat(sp)) +
            gencap_init(par, n, g, sp) == genCap[n, g, sp]
    )

    # Constraints on maximum capacity that can be built and installed for each technology
    @info " - maximum investment constraints: $(length(N) * length(techs(sets)) * length(SP))"
    _report_progress(progress, "Creating generator maximum-investment constraints ($(length(N) * length(techs(sets)) * length(SP)) constraints)")
    @constraint(
        emp,
        max_inv_tech[n in N, tc in techs(sets), sp in SP],
        sum(genInv[n, g, sp] for g in generators_tech(sets, n, tc)) <= max_build_cap(par, n, tc, sp)
    )

    # Constraints on maximum installed capacity for each technology
    @info " - maximum installed capacity constraints: $(length(N) * length(techs(sets)) * length(SP))"
    _report_progress(progress, "Creating generator maximum-installed-capacity constraints ($(length(N) * length(techs(sets)) * length(SP)) constraints)")
    return @constraint(
        emp,
        max_inst_tech[n in N, tc in techs(sets), sp in SP],
        sum(genCap[n, g, sp] for g in generators_tech(sets, n, tc)) <= max_inst_cap(par, n, tc, sp)
    )
end

"""
    create_bioenergy_constraints(emp, sets, par, periods; progress=nothing)

Add InternalEMPIRE's scenario-wise biomass and node-wise biomethane availability
limits. The biomass table is in GJ and the biomethane table in TJ, matching the
units of the source workbook and Pyomo formulation.
"""
function create_bioenergy_constraints(
        emp::JuMP.AbstractModel,
        sets,
        par,
        periods::TimeStructure;
        progress = nothing,
    )
    par.availableBioEnergy === nothing &&
        isempty(par.genMaxBiomethaneAvailability) && return nothing

    _report_progress(progress, "Creating biomass and biomethane availability constraints")
    N = nodes(sets)
    SP = strat_periods(periods)
    genOp = emp[:genOperational]

    if par.availableBioEnergy !== nothing
        @constraint(
            emp,
            max_bio_availability[sp in SP, sc in 1:_opscenario_count(sp)],
            sum(
                multiple_strat(sp, t) *
                (occursin("cofiring", lowercase(g)) ? 0.1 : 1.0) *
                genOp[n, g, t] * 3.6 / par.genEfficiency[g][sp]
                for n in N
                for g in generators(sets, n) if occursin("bio", lowercase(g))
                for rp in repr_periods(sp)
                for (scenario_index, scenario) in enumerate(opscenarios(rp))
                if scenario_index == sc
                for t in scenario;
                init = 0.0
            ) <= available_bioenergy(par, sp)
        )
    end

    if !isempty(par.genMaxBiomethaneAvailability)
        @constraint(
            emp,
            gen_fuel_use_limit[n in N, sp in SP, sc in 1:_opscenario_count(sp)],
            sum(
                multiple_strat(sp, t) * genOp[n, g, t] * 3.6 / par.genEfficiency[g][sp]
                for g in generators(sets, n) if occursin("biomethane", lowercase(g))
                for rp in repr_periods(sp)
                for (scenario_index, scenario) in enumerate(opscenarios(rp))
                if scenario_index == sc
                for t in scenario;
                init = 0.0
            ) <= 1e3 * max_biomethane_availability(par, n, sp)
        )
    end

    return nothing
end

function create_storage_constraints(
    emp::JuMP.AbstractModel,
    sets,
    par,
    periods::TimeStructure;
    include_investment_constraints::Bool = true,
    progress = nothing,
)
    @info "Creating storage constraints"
    _report_progress(progress, "Creating storage constraints")
    N = nodes(sets)
    SP = strat_periods(periods)

    storOp = emp[:storOperational]
    storCharge = emp[:storCharge]
    storDischarge = emp[:storDischarge]
    storCapEn = emp[:storENInstalledCap]
    storCapInvEn = emp[:storENInvCap]
    storCapPow = emp[:storPWInstalledCap]
    storCapInvPow = emp[:storPWInvCap]

    # Storage energy balance constraints
    @info " - energy balance constraints: $(length(node_storages(sets)) * length(periods))"
    _report_progress(progress, "Creating storage energy-balance constraints ($(length(node_storages(sets)) * length(periods)) constraints)")
    @constraint(
        emp,
        storage_bal[n in N, s in storages(sets, n), sp in SP, (prev, t) in withprev(sp)],
        (isnothing(prev) ? storage_init(par, s) * storCapEn[n, s, sp] : bleed_eff(par, s) * storOp[n, s, prev]) +
            charge_eff(par, s) * storCharge[n, s, t] - storDischarge[n, s, t] == storOp[n, s, t]
    )

    # Cyclic condition for storage at the end of each operational scenario
    @info " - cyclic condition constraints"
    _report_progress(progress, "Creating storage cyclic-condition constraints")
    @constraint(
        emp,
        storage_cyclic[n in N, s in storages(sets, n), sp in SP, sc in opscenarios(sp)],
        storOp[n, s, last(sc)] == storage_init(par, s) * storCapEn[n, s, sp]
    )

    # Storage operational and power capacity constraints
    @info " - operational capacity constraints energy: $(length(node_storages(sets)) * length(periods))"
    _report_progress(progress, "Creating storage energy-capacity constraints ($(length(node_storages(sets)) * length(periods)) constraints)")
    @constraint(
        emp,
        storage_op_cap_en[n in N, s in storages(sets, n), sp in SP, t in sp],
        storOp[n, s, t] <= storCapEn[n, s, sp]
    )
    @info " - operational capacity constraints power: $(length(node_storages(sets)) * length(periods))"
    _report_progress(progress, "Creating storage power-capacity constraints ($(length(node_storages(sets)) * length(periods)) constraints)")
    @constraint(
        emp,
        storage_op_cap_pow[n in N, s in storages(sets, n), sp in SP, t in sp],
        storCharge[n, s, t] <= storCapPow[n, s, sp]
    )
    @constraint(
        emp,
        storage_op_cap_pow_dis[n in N, s in storages(sets, n), sp in SP, t in sp],
        storDischarge[n, s, t] <= storage_disc_to_char_ratio(par, s) * storCapPow[n, s, sp]
    )

    include_investment_constraints || return nothing

    @info " - investment constraints"
    _report_progress(progress, "Creating storage installed-capacity tracking constraints")
    # Tracking installed capacity from investments
    @constraint(
        emp,
        storage_installed_cap_en[n in N, s in storages(sets, n), sp in SP],
        sum(storCapInvEn[n, s, spp] for spp in SP if duration_aggr(spp, sp, SP) <= lifetime_storage(par, s) - duration_strat(sp)) +
            stor_cap_init_en(par, n, s, sp) == storCapEn[n, s, sp]
    )
    @constraint(
        emp,
        storage_installed_cap_pow[n in N, s in storages(sets, n), sp in SP],
        sum(storCapInvPow[n, s, spp] for spp in SP if duration_aggr(spp, sp, SP) <= lifetime_storage(par, s) - duration_strat(sp)) +
            stor_cap_init_pow(par, n, s, sp) == storCapPow[n, s, sp]
    )

    @info " - maximum storage investment constraints: $(2 * length(node_storages(sets)) * length(SP))"
    _report_progress(progress, "Creating storage maximum-investment constraints ($(2 * length(node_storages(sets)) * length(SP)) potential constraints)")
    @constraint(
        emp,
        storage_max_inv_pow[n in N, s in storages(sets, n), sp in SP; stor_pw_max_build_cap(par, n, s, sp) !== nothing],
        storCapInvPow[n, s, sp] <= stor_pw_max_build_cap(par, n, s, sp)
    )
    @constraint(
        emp,
        storage_max_inv_en[n in N, s in storages(sets, n), sp in SP; stor_en_max_build_cap(par, n, s, sp) !== nothing],
        storCapInvEn[n, s, sp] <= stor_en_max_build_cap(par, n, s, sp)
    )

    @info " - maximum storage installed constraints: $(2 * length(node_storages(sets)) * length(SP))"
    _report_progress(progress, "Creating storage maximum-installed-capacity constraints ($(2 * length(node_storages(sets)) * length(SP)) potential constraints)")
    @constraint(
        emp,
        storage_max_inst_pow[n in N, s in storages(sets, n), sp in SP; stor_pw_max_inst_cap(par, n, s, sp) !== nothing],
        storCapPow[n, s, sp] <= stor_pw_max_inst_cap(par, n, s, sp)
    )
    @constraint(
        emp,
        storage_max_inst_en[n in N, s in storages(sets, n), sp in SP; stor_en_max_inst_cap(par, n, s, sp) !== nothing],
        storCapEn[n, s, sp] <= stor_en_max_inst_cap(par, n, s, sp)
    )

    # Couple installed power and energy capacities via a fixed ratio for dependent storages.
    return @constraint(
        emp,
        storage_couple_pow_en[n in N, s in storages(sets, n), sp in SP; s in dependent_storages(sets)],
        storCapPow[n, s, sp] == power_to_energy(par, s) * storCapEn[n, s, sp]
    )

end

function _canonical_arc(m, n)
    return is_bidir(m, n) ? (m, n) : (n, m)
end

function _offshore_endpoint(sets, m, n)
    is_offshore_wind_farm(sets, m) && return m
    is_offshore_wind_farm(sets, n) && return n
    return nothing
end

function create_transmission_constraints(
    emp::JuMP.AbstractModel,
    sets,
    par,
    periods::TimeStructure;
    offshore_transmission_cap::Bool = true,
    include_investment_constraints::Bool = true,
    progress = nothing,
)
    @info "Creating transmission constraints"
    _report_progress(progress, "Creating transmission constraints")
    N = nodes(sets)
    SP = strat_periods(periods)

    transOp = emp[:transmissionOperational]
    transCap = emp[:transmissionInstalledCap]
    transCapInv = emp[:transmissionInvCap]

    # Transmission capacity constraints
    @constraint(
        emp,
        trans_cap[(m, n) in arcs(sets), sp in SP, t in sp],
        transOp[m, n, t] <= (is_bidir(m, n) ? transCap[m, n, sp] : transCap[n, m, sp])
    )

    include_investment_constraints || return nothing

    # Tracking installed capacity from investments across strategic periods that are within
    # the technology lifetime
    @constraint(
        emp,
        trans_track_cap[(m, n) in bidir_arcs(sets), sp in SP],
        sum(transCapInv[m, n, spp] for spp in SP if duration_aggr(spp, sp, SP) <= trans_lifetime(par, m, n) - duration_strat(sp)) +
            trans_cap_init(par, m, n, sp) == transCap[m, n, sp]
    )

    # Constraints on maximum capacity that can be built and installed for each transmission line
    @constraint(
        emp,
        trans_max_capacity[(m, n) in bidir_arcs(sets), sp in SP; !isnothing(trans_max_build_cap(par, m, n, sp))],
        transCapInv[m, n, sp] <= trans_max_build_cap(par, m, n, sp)
    )

    # Constraints on maximum installed capacity for each transmission line
    @constraint(
        emp,
        trans_installed_cap[(m, n) in bidir_arcs(sets), sp in SP; !isnothing(trans_max_inst_cap(par, m, n, sp))],
        transCap[m, n, sp] <= trans_max_inst_cap(par, m, n, sp)
    )

    # Offshore energy-hub converter constraints.
    #
    # Ports InternalEMPIRE's offshore_hub_capacity_in / _out (empire.py:2424-2429) and
    # installedCapDefinitionConv (:2748). A hub has no generation of its own, so what
    # bounds the power it can route is the converter capacity installed on it, in each
    # direction separately. Without these a hub is free, unlimited transmission.
    HUB = collect(offshore_energy_hubs(sets))
    if !isempty(HUB)
        @info " - offshore energy-hub converter constraints"
        _report_progress(progress, "Creating offshore energy-hub converter constraints")
        convCap = emp[:offshoreConvInstalledCap]
        convInv = emp[:offshoreConvInvCap]
        # Neighbours of each hub, so the in/out sums iterate only over real arcs.
        # Mirrors InternalEMPIRE's model.NodesLinked[n].
        hub_in = Dict(n => [m for (m, k) in arcs(sets) if k == n] for n in HUB)
        hub_out = Dict(n => [m for (k, m) in arcs(sets) if k == n] for n in HUB)

        # Power flowing into the hub, and out of it, each capped by converter capacity.
        @constraint(
            emp,
            offshore_hub_capacity_in[n in HUB, sp in SP, t in sp],
            sum(transOp[m, n, t] for m in hub_in[n]; init = 0) <= convCap[n, sp]
        )
        @constraint(
            emp,
            offshore_hub_capacity_out[n in HUB, sp in SP, t in sp],
            sum(transOp[n, m, t] for m in hub_out[n]; init = 0) <= convCap[n, sp]
        )

        # Installed converter capacity is what was built within the lifetime window,
        # the same accumulation the transmission and generator families use.
        @constraint(
            emp,
            offshore_conv_track_cap[n in HUB, sp in SP],
            sum(
                convInv[n, spp] for spp in SP
                if duration_aggr(spp, sp, SP) <= DEFAULT_OFFSHORE_CONV_LIFETIME - duration_strat(sp)
            ) == convCap[n, sp]
        )
    end

    # Deliberately after the investment-only early return, so it is omitted from
    # fixed-capacity evaluation. Both sides of the inequality are constant once
    # capacities are fixed, making the constraint redundant. Python does not merely
    # tolerate this case -- it cannot build it: under OUT_OF_SAMPLE the installed
    # capacities become Params, the expression collapses to a Boolean, and Pyomo
    # raises InvalidConstraintError. So an out-of-sample run there is incompatible
    # with north_sea entirely, and omitting the family here is the only behaviour
    # that both matches the reference in effect and actually runs.
    if offshore_transmission_cap
        @info " - offshore wind-farm transmission capacity constraints"
        _report_progress(progress, "Creating offshore wind-farm transmission capacity constraints")
        genCap = emp[:genInstalledCap]
        # Python builds this over ordered node pairs, producing duplicate rows for the
        # two directions of an offshore-adjacent corridor. Keep the same row structure
        # while pointing both directions at Julia's canonical corridor capacity.
        return @constraint(
            emp,
            wind_farm_transmission_cap[
                (m, n) in arcs(sets), sp in SP;
                !isnothing(_offshore_endpoint(sets, m, n))
            ],
            transCap[_canonical_arc(m, n)..., sp] <=
                sum(genCap[_offshore_endpoint(sets, m, n), g, sp] for g in generators(sets, _offshore_endpoint(sets, m, n)); init = 0)
        )
    end

    return nothing
end


function _opscenario_count(sp)
    first_rp = first(repr_periods(sp))
    return length(opscenarios(first_rp))
end

function create_emission_constraints(
    emp::JuMP.AbstractModel,
    sets,
    par,
    periods::TimeStructure;
    hydrogen::Bool = false,
    industry::Bool = false,
    progress = nothing,
)
    par.CO2cap === nothing && return nothing

    @info "Creating emission constraints"
    SP = strat_periods(periods)
    cap_count = sum(_opscenario_count(sp) for sp in SP)
    _report_progress(progress, "Creating emission-cap constraints ($cap_count constraints)")

    N = nodes(sets)
    genOp = emp[:genOperational]
    strategic_index = Dict(period => index for (index, period) in enumerate(SP))

    @variable(emp, nodeEmission[N, sp in SP, sc in 1:_opscenario_count(sp)])

    @constraint(
        emp,
        node_emission[n in N, sp in SP, sc in 1:_opscenario_count(sp)],
        nodeEmission[n, sp, sc] ==
            sum(
                multiple_strat(sp, t) *
                co2_content(par, g) *
                (3.6 / par.genEfficiency[g][sp]) *
                genOp[n, g, t]
                for g in generators(sets, n)
                for rp in repr_periods(sp)
                for (scenario_index, scenario) in enumerate(opscenarios(rp))
                if scenario_index == sc
                for t in scenario;
                init = 0.0
            ) +
            (hydrogen && n in hydrogen_sets(sets).ReformerLocation ?
                sum(
                    multiple_strat(sp, t) *
                    par.Hydrogen.reformerEmissionFactor[(plant, strategic_index[sp])] *
                    emp[:reformerHydrogenTon][n, plant, t]
                    for plant in hydrogen_sets(sets).ReformerPlant
                    for rp in repr_periods(sp)
                    for (scenario_index, scenario) in enumerate(opscenarios(rp))
                    if scenario_index == sc
                    for t in scenario;
                    init = 0.0,
                ) : 0.0) +
            (industry ?
                sum(
                    multiple_strat(sp, t) * industry_emissions(emp, sets, par, n, t)
                    for rp in repr_periods(sp)
                    for (scenario_index, scenario) in enumerate(opscenarios(rp))
                    if scenario_index == sc
                    for t in scenario;
                    init = JuMP.AffExpr(0.0),
                ) : 0.0)
    )

    return @constraint(
        emp,
        emission_cap[sp in SP, sc in 1:_opscenario_count(sp); co2_cap(par, sp) !== nothing],
        sum(nodeEmission[n, sp, sc] for n in N; init = 0.0) <= 1e6 * co2_cap(par, sp)
    )
end

function objective_component_expressions(emp::JuMP.AbstractModel, sets, par, periods::TimeStructure, discounter::Discounter)
    N = nodes(sets)
    SP = strat_periods(periods)

    genInvCap = emp[:genInvCap]
    transInvCap = emp[:transmissionInvCap]
    storInvCapPow = emp[:storPWInvCap]
    storInvCapEn = emp[:storENInvCap]
    shed = emp[:loadShed]
    genOp = emp[:genOperational]
    gas_costs = natural_gas_objective_expressions(emp, sets, par, periods, discounter)
    hydrogen_costs = has_hydrogen(sets) ?
                     hydrogen_objective_expressions(emp, sets, par, periods, discounter) :
                     (
        investment = JuMP.AffExpr(0.0),
        terminal_import = JuMP.AffExpr(0.0),
        reformer_operation = JuMP.AffExpr(0.0),
        transport_shedding = JuMP.AffExpr(0.0),
    )
    industry_costs = has_industry(sets) ?
                     industry_objective_expressions(emp, sets, par, periods, discounter) :
                     (
        investment = JuMP.AffExpr(0.0),
        steel_operation = JuMP.AffExpr(0.0),
        cement_operation = JuMP.AffExpr(0.0),
        ammonia_operation = JuMP.AffExpr(0.0),
        refinery_shedding = JuMP.AffExpr(0.0),
    )

    # `total += coef * var` rebuilds the whole expression each iteration, making an
    # n-term sum O(n^2) in both time and allocation. `add_to_expression!` appends in
    # place. Measured on 432 terms: 465 us / 9.74 MiB versus 9.5 us / 25.7 KiB.
    function generator_investment_expr(sp)
        total = JuMP.AffExpr(0.0)
        for n in N, g in generators(sets, n)
            JuMP.add_to_expression!(total, gen_invest_cost(par, g, sp), genInvCap[n, g, sp])
        end
        return total
    end

    # Generator fixed O&M on installed capacity, initial capacity included, as in
    # InternalEMPIRE since 5165d3d: per strategic period,
    # discount_multiplier * operationalDiscountrate * 1000 * genFixedOMCost * genInstalledCap,
    # where operationalDiscountrate = Σ_{j=0}^{years-1} (1+r)^-j is `present_value`
    # of one unit paid at the start of each year of the period.
    genCap = emp[:genInstalledCap]
    ρ = discount_rate(par)
    function generator_fixed_om_expr(sp)
        total = JuMP.AffExpr(0.0)
        # Only computed when some generator has fixed O&M, so a model without any
        # (and without a discount rate) still builds.
        years_factor = nothing
        for n in N, g in generators(sets, n)
            om = gen_fixed_om_cost(par, g, sp)
            iszero(om) && continue
            years_factor === nothing &&
                (years_factor = present_value(1000.0, ρ, duration_strat(sp); at_start = true))
            JuMP.add_to_expression!(total, years_factor * om, genCap[n, g, sp])
        end
        return total
    end

    function storage_investment_expr(sp)
        total = JuMP.AffExpr(0.0)
        for n in N, s in storages(sets, n)
            JuMP.add_to_expression!(total, stor_pw_invest_cost(par, s, sp), storInvCapPow[n, s, sp])
            JuMP.add_to_expression!(total, stor_en_invest_cost(par, s, sp), storInvCapEn[n, s, sp])
        end
        return total
    end

    function generator_operation_expr(t)
        total = JuMP.AffExpr(0.0)
        for n in N, g in generators(sets, n)
            JuMP.add_to_expression!(total, gen_marginal_cost(par, g, t), genOp[n, g, t])
        end
        return total
    end

    # The same O(n^2) trap applies to the outer sums. `sum` over a generator folds
    # left, so every step copies the accumulated expression; over all operational
    # periods that dominated the post-solve diagnostics. Accumulate in place.
    function accumulate_strategic(term)
        total = JuMP.AffExpr(0.0)
        for sp in SP
            JuMP.add_to_expression!(total, objective_weight(sp, discounter), term(sp))
        end
        return total
    end

    function accumulate_operational(term)
        total = JuMP.AffExpr(0.0)
        for t in periods
            JuMP.add_to_expression!(
                total,
                objective_weight(t, discounter; type = "avg_year"),
                term(t),
            )
        end
        return total
    end

    function transmission_investment_expr(sp)
        total = JuMP.AffExpr(0.0)
        for (m, n) in bidir_arcs(sets)
            JuMP.add_to_expression!(total, trans_invest_cost(par, m, n, sp), transInvCap[m, n, sp])
        end
        return total
    end

    function load_shedding_expr(t)
        total = JuMP.AffExpr(0.0)
        for n in N
            JuMP.add_to_expression!(total, lost_load_cost(par, n, t), shed[n, t])
        end
        return total
    end

    return (
        generator_investment = accumulate_strategic(generator_investment_expr),
        generator_fixed_om = accumulate_strategic(generator_fixed_om_expr),
        storage_investment = accumulate_strategic(storage_investment_expr),
        transmission_investment = accumulate_strategic(transmission_investment_expr),
        offshore_converter_investment = accumulate_strategic(
            sp -> offshore_conv_investment_expr(emp, sets, par, sp),
        ),
        load_shedding = accumulate_operational(load_shedding_expr),
        generator_operation = accumulate_operational(generator_operation_expr),
        natural_gas_terminal_import = gas_costs.terminal_import,
        natural_gas_transport_shedding = gas_costs.transport_shedding,
        hydrogen_investment = hydrogen_costs.investment,
        hydrogen_terminal_import = hydrogen_costs.terminal_import,
        hydrogen_reformer_operation = hydrogen_costs.reformer_operation,
        hydrogen_transport_shedding = hydrogen_costs.transport_shedding,
        industry_investment = industry_costs.investment,
        industry_steel_operation = industry_costs.steel_operation,
        industry_cement_operation = industry_costs.cement_operation,
        industry_ammonia_operation = industry_costs.ammonia_operation,
        industry_refinery_shedding = industry_costs.refinery_shedding,
    )
end

function objective_component_values(emp::JuMP.AbstractModel, sets, par, periods::TimeStructure, discounter::Discounter)
    expressions = objective_component_expressions(emp, sets, par, periods, discounter)
    return map(JuMP.value, expressions)
end
