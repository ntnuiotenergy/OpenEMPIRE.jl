
# Corridor data is stored once per corridor, in whichever direction the input file
# lists it, so a lookup must try both orders.
_pair_value(dict, m, n) = haskey(dict, (m, n)) ? dict[(m, n)] : get(dict, (n, m), nothing)

# Annuity (capital recovery) factor: the present value of `life` annual payments of 1.
#
# The exponent is `-life`, recovering the capital over the asset's full lifetime.
# InternalEMPIRE previously used `1 - life`, spreading it over one payment fewer; that
# was confirmed erroneous and corrected upstream in b3186227 ("Fix WACC calculation to
# recover the capital cost over lifetime"), which changed all seventeen annualization
# sites in empire.py. The port had mirrored the old convention deliberately and now
# follows the corrected one.
#
# At a zero rate the closed form is 0/0; its limit is `life` (undiscounted payments).
function annuity_factor(wacc, life)
    iszero(wacc) && return float(life)
    return (1 - (1 + wacc)^(-life)) / wacc
end

# Present value of `years` annual payments of `cost`, paid at the start of each year
# when `at_start` (annuity-due), otherwise at the end. At a zero rate it is
# `cost * years` either way.
function present_value(cost, discount_rate, years; at_start = true)
    ρ = discount_rate
    iszero(ρ) && return cost * years
    pv = cost * (1 - (1 + ρ)^(-years)) / ρ
    if at_start
        pv *= (1 + ρ)
    end
    return pv
end

function preprocess_params(
    params::EmpireParams,
    sets,
    periods;
    natural_gas::Bool = false,
    hydrogen::Bool = false,
    industry::Bool = false,
)
    preprocess_invest_cost(params, sets, periods)
    preprocess_operational_cost(params, sets, periods; natural_gas, hydrogen)
    industry && preprocess_industry_investment_costs!(params, sets, periods)
    preprocess_initcap_gen(params, sets, periods)
    preprocess_stoch_load(params, sets, periods)
    preprocess_max_installed_cap(params, sets, periods)
    preprocess_hydro_gen(params, sets, periods)
end

function preprocess_invest_cost(params::EmpireParams, sets, periods)

    @info "Preprocessing investment costs based on WACC and discount rate"

    # Calculate investment costs per strategic period based on annuity and present value
    wacc = OpenEMPIRE.wacc(params)
    ρ = OpenEMPIRE.discount_rate(params)

    SP = strat_periods(periods)

    # Generator investment costs

    # CCS transport-and-storage cost on investment. Data-driven so it can be
    # overridden (or zeroed) per dataset; falls back to the historical constant.
    ccs_cost_fix = ccs_cost_fixed(params)
    ccs_rem_frac = 0.9

    params.genInvCost = Dict{String, StrategicProfile}()
    for g in sets.Generator
        if haskey(params.genCapitalCost, g) && haskey(params.genLifetime, g)
            cap_cost = params.genCapitalCost[g] # in €/kW
            life = gen_lifetime(params, g)
            inv_cost = Float64[]
            for sp in SP
                # Cost for each year of its lifetime using annuity factor. Fixed O&M is
                # not part of it: it is charged on installed capacity in the objective
                # (`generator_fixed_om`), as in InternalEMPIRE since 5165d3d.
                cost_per_year = cap_cost[sp] / annuity_factor(wacc, life)

                # Number of years the investment is active in the planning periods
                # considering the lifetime of the asset
                y = min(life, sum(duration_strat(spp) for spp in SP if spp >= sp))
                # Calculate the total investment cost in €/MW when investing in this strategic period
                # assuming investments are made at the start of the strategic period
                tot_invest_cost = present_value(cost_per_year * 1000, ρ, y; at_start = true) # in €/MW

                if ("CCS", g) in sets.GeneratorsOfTechnology
                    tot_invest_cost += ccs_cost_fix * ccs_rem_frac * params.genCO2Content[g] * (3.6 / params.genEfficiency[g][sp])
                end

                push!(inv_cost, tot_invest_cost)
            end
            params.genInvCost[g] = StrategicProfile(inv_cost)
        end
    end

    # Storage energy capacity investment costs
    params.storENInvCost = Dict{String, StrategicProfile}()
    for s in sets.Storage
        if haskey(params.storENCapitalCost, s) && haskey(params.storageLifetime, s)
            cap_cost = params.storENCapitalCost[s] # in €/kWh
            life = lifetime_storage(params, s)
            om_cost = get(params.storENFixedOMCost, s, 0.0) # in €/kWh/year
            profiles = FixedProfile[]
            for sp in SP
                cost_per_year = cap_cost[sp] / annuity_factor(wacc, life) + om_cost[sp]
                y = min(life, sum(duration_strat(spp) for spp in SP if spp >= sp))
                invest_cost = present_value(cost_per_year * 1000, ρ, y; at_start = true) # in €/MW
                push!(profiles, FixedProfile(invest_cost))
            end
            params.storENInvCost[s] = StrategicProfile(profiles)
        end
    end

    # Storage power capacity investment costs
    params.storPWInvCost = Dict{String, StrategicProfile}()
    for s in sets.Storage
        if haskey(params.storPWCapitalCost, s) && haskey(params.storageLifetime, s)
            cap_cost = params.storPWCapitalCost[s] # in €/kW
            life = lifetime_storage(params, s)
            om_cost = get(params.storPWFixedOMCost, s, 0.0) # in €/kW/year
            profiles = FixedProfile[]
            for sp in SP
                cost_per_year = cap_cost[sp] / annuity_factor(wacc, life) + om_cost[sp]
                y = min(life, sum(duration_strat(spp) for spp in SP if spp >= sp))
                invest_cost = present_value(cost_per_year * 1000, ρ, y; at_start = true) # in €/MW
                push!(profiles, FixedProfile(invest_cost))
            end
            params.storPWInvCost[s] = StrategicProfile(profiles)
        end
    end

    # Transmission investment costs. Length and lifetime are stored once per
    # corridor, while the type mapping contains both directions, so every lookup
    # must accept either ordering. InternalEMPIRE defaults missing lifetimes to 40.
    params.transmissionInvCost = Dict{Tuple{String,String}, StrategicProfile}()
    unpriced = Set{Tuple{String,String}}()
    for (m, n, tt) in sets.TransmissionTypeOfDirectionalLink
        life = trans_lifetime(params, m, n)
        trans_length = _pair_value(params.transmissionLength, m, n)
        if !haskey(params.transmissionTypeCapitalCost, tt) || trans_length === nothing
            push!(unpriced, is_bidir(m, n) ? (m, n) : (n, m))
            continue
        end
        cap_cost = params.transmissionTypeCapitalCost[tt] # in €/(MW * km)
        om_cost = get(params.transmissionTypeFixedOMCost, tt, 0.0) # in €/(MW * km * year)
        profiles = FixedProfile[]
        for sp in SP
            # InternalEMPIRE multiplies both capex and fixed O&M by corridor length.
            cost_per_year =
                trans_length * (cap_cost[sp] / annuity_factor(wacc, life) + om_cost[sp])
            y = min(life, sum(duration_strat(spp) for spp in SP if spp >= sp))
            invest_cost = present_value(cost_per_year, ρ, y; at_start = true) # in €/MW
            push!(profiles, FixedProfile(invest_cost))
        end
        params.transmissionInvCost[(m, n)] = StrategicProfile(profiles)
    end

    # A corridor is only genuinely unpriced if neither direction could be derived.
    still_unpriced = sort([
        corridor for corridor in unpriced
        if _pair_value(params.transmissionInvCost, corridor[1], corridor[2]) === nothing
    ])
    isempty(still_unpriced) || @warn(
        "No investment cost could be derived for these transmission corridors, so they " *
        "fall back to a cost of 0 and are free to build. Check transmissionLength and " *
        "transmissionTypeCapitalCost for them.",
        corridors = still_unpriced,
    )

    # Offshore energy-hub converter investment cost.
    #
    # Mirrors InternalEMPIRE's prepInvCost_rule (empire.py:1113-1115). Unlike
    # transmission there is no length term -- the capital cost is already per MW of
    # converter capacity -- and unlike generators there is no kW->MW factor of 1000.
    if params.offshoreConvCapitalCost !== nothing
        life = DEFAULT_OFFSHORE_CONV_LIFETIME
        om = params.offshoreConvOMCost
        profiles = FixedProfile[]
        for sp in SP
            cost_per_year = params.offshoreConvCapitalCost[sp] / annuity_factor(wacc, life)
            om === nothing || (cost_per_year += om[sp])
            y = min(life, sum(duration_strat(spp) for spp in SP if spp >= sp))
            push!(profiles, FixedProfile(present_value(cost_per_year, ρ, y; at_start = true)))
        end
        params.offshoreConvInvCost = StrategicProfile(profiles)
    end
end

function preprocess_max_installed_cap(params::EmpireParams, sets, periods)
    # Ensure that the maximum installed capacity is at least equal to the initial capacity

    # Generators of technology. Python builds this parameter over the full
    # Node × Technology × Period product, using a raw default of zero.
    params.genMaxInstalledCap = Dict{Tuple{String,String}, TimeProfile}()
    for n in nodes(sets), gt in techs(sets)
        vals = Float64[]
        for sp in strat_periods(periods)
            max_cap = get(params.genMaxInstalledCapRaw, (n, gt), DEFAULT_GEN_MAX_INST_CAP_RAW)
            init_cap = sum(gencap_init(params, n, g, sp) for g in generators_tech(sets, n, gt); init = 0)
            period_cap = haskey(params.genMaxInstalledCapByPeriod, (n, gt)) ?
                         params.genMaxInstalledCapByPeriod[(n, gt)][sp] : 0.0
            if max_cap <= init_cap
                if init_cap > max_cap
                    @warn "Initial capacity $init_cap for technology $gt at node $n exceeds maximum installed capacity $max_cap. Setting maximum installed capacity to initial capacity."
                end
                max_cap = init_cap
            elseif init_cap < period_cap < max_cap
                max_cap = period_cap
            end
            push!(vals, max_cap)
        end
        params.genMaxInstalledCap[(n, gt)] = StrategicProfile(vals)
    end

    # Transmission lines
    for (m, n) in keys(params.transmissionMaxInstalledCap)
        vals = Float64[]
        for sp in strat_periods(periods)
            max_cap = params.transmissionMaxInstalledCap[(m, n)][sp]
            init_cap = trans_cap_init(params, m, n, sp)
            if init_cap > max_cap
                @warn "Initial capacity $init_cap for transmission line $((m, n)) exceeds maximum installed capacity $max_cap. Setting maximum installed capacity to initial capacity."
                max_cap = init_cap
            end
            push!(vals, max_cap)
        end
        params.transmissionMaxInstalledCap[(m, n)] = StrategicProfile(vals)
    end
end

# Find the marginal cost of generation for each generator and strategic period
# including fuel cost, variable O&M cost and CO2 cost
function preprocess_operational_cost(
    params::EmpireParams,
    sets,
    periods;
    natural_gas::Bool = false,
    hydrogen::Bool = false,
)
    params.genMargCost = Dict{String, StrategicProfile}()
    for g in sets.Generator
        # Gas fuel is bought through terminal imports when the module is active, so
        # gas-fired generators carry no ordinary fuel price and legitimately have no
        # `genFuelCost` row. They still pay variable O&M and carbon costs, so they
        # must not be skipped here: a missing `genMargCost` key silently falls back
        # to `DEFAULT_GEN_MARGINAL_COST` (zero) and makes gas generation free.
        gas_fuelled = natural_gas && g in natural_gas_generators(sets)
        hydrogen_fuelled = hydrogen && g in hydrogen_generators(sets)

        # Without an efficiency profile there is no marginal-cost basis at all, so
        # the generator keeps the documented accessor fallback. Never construct an
        # empty StrategicProfile: validation and model evaluation cannot index one.
        haskey(params.genEfficiency, g) || continue

        if !haskey(params.genFuelCost, g) && !(gas_fuelled || hydrogen_fuelled)
            throw(ArgumentError(
                "Generator $g has a genEfficiency profile but no genFuelCost entry. " *
                "Add its fuel cost, or enable `natural_gas` if it is gas-fired and " *
                "priced through its enabled sector module.",
            ))
        end

        values = Float64[]
        for sp in strat_periods(periods)
            # Variable cost in €/MWh
            ccs_remove_frac = 0.9

            if ("CCS", g) in sets.GeneratorsOfTechnology
                carbon_cost = (1 - ccs_remove_frac) * co2_price(params, sp) * co2_content(params, g) +
                 ccs_remove_frac * co2_content(params, g) * ccs_cost_variable(params, sp)
            else
                carbon_cost = co2_price(params, sp) * co2_content(params, g)
            end

            # Gas fuel is purchased through terminal imports when the module is
            # active. Keep variable O&M and carbon costs here, but do not charge
            # the ordinary generator fuel price a second time.
            fuel_cost =
                gas_fuelled || hydrogen_fuelled ?
                0.0 : params.genFuelCost[g][sp]
            cost_per_energy =
                (3.6 / params.genEfficiency[g][sp]) *
                (fuel_cost + carbon_cost) +
                get(params.genVariableOMCost, g, 0.0) # in €/MWh

            push!(values, cost_per_energy)
        end
        params.genMargCost[g] = StrategicProfile(values)
    end
end

function preprocess_initcap_gen(params::EmpireParams, sets, periods)
    @info "Preprocessing initial generation capacities"
    for (n, g) in sets.GeneratorsOfNode
        values = Float64[]
        for sp in strat_periods(periods)
            val = 0.0
            # If no initial capacity is provided or equal to 0, use reference capacity
            # scaled by reduction factor if available
            if !haskey(params.genInitCap, (n, g)) || params.genInitCap[(n, g)][sp] == 0
                if haskey(params.genRefInitCap, (n, g))
                    scale = haskey(params.genScaleInitCap, g) ? params.genScaleInitCap[g][sp] : 0.0
                    val = params.genRefInitCap[(n, g)] * (1 - scale)
                end
            else
                val = params.genInitCap[(n, g)][sp]
            end
            push!(values, val)
        end
        params.genInitCap[(n, g)] = StrategicProfile(values)
    end
end

function preprocess_stoch_load(params::EmpireParams, sets, periods)
    @info "Preprocessing stochastic load profiles based on annual demand"
    # Scale the stochastic load profiles based on the expected annual load
    params.sload = Dict{String, TimeProfile}()
    for n in sets.Node
        if !haskey(params.sloadRaw, n)
            continue
        end
        repr_profiles = RepresentativeProfile[]
        for sp in strat_periods(periods)
            representatives = collect(repr_periods(sp))
            # Match Python (empire.py): the annual-demand normalization denominator is summed
            # over REGULAR seasons only. Peak seasons are excluded here (the resulting factor
            # is still applied to peak hours below). Including peaks would inflate the
            # denominator and scale every load down (~0.7% on europe_v51), because peak hours
            # carry above-average demand.
            regular_count = regular_season_count(params, length(representatives))
            regular_reps = representatives[1:regular_count]
            load_raw = sum(
                multiple_strat(sp, t) * probability(t) * params.sloadRaw[n][t]
                for rp in regular_reps
                for sc in opscenarios(rp)
                for t in sc
            )
            scale_factor = 0.0
            if haskey(params.sloadAnnualDemand, n)
                scale_factor = params.sloadAnnualDemand[n][sp] / load_raw
            end
            scen_profiles = ScenarioProfile[]
            for rp in representatives
                op_profiles = OperationalProfile[]
                for sc in opscenarios(rp)
                    scaled_vals = [params.sloadRaw[n][t] * scale_factor for t in sc]
                    push!(op_profiles, OperationalProfile(scaled_vals))
                end
                push!(scen_profiles, ScenarioProfile(op_profiles))
            end
            push!(repr_profiles, RepresentativeProfile(scen_profiles))
        end
        params.sload[n] = StrategicProfile(repr_profiles)
    end
end

function preprocess_hydro_gen(params::EmpireParams, sets, periods)
    @info "Preprocessing stochastic hydro generation profiles"
    # Aggregate the hydro generation profiles for each node and operational scenario
    params.maxRegHydroGen = Dict{String, TimeProfile}()
    for n in sets.Node
        if !haskey(params.maxRegHydroGenRaw, n)
            continue
        end
        profiles = RepresentativeProfile[]
        for sp in strat_periods(periods)
            scen_profiles = ScenarioProfile[]
            for rp in repr_periods(sp)
                fixed_profiles = FixedProfile[]
                for sc in opscenarios(rp)
                    val = sum(params.maxRegHydroGenRaw[n][t] for t in sc)
                    push!(fixed_profiles, FixedProfile(val))
                end
                push!(scen_profiles, ScenarioProfile(fixed_profiles))
            end
            push!(profiles, RepresentativeProfile(scen_profiles))
        end
        params.maxRegHydroGen[n] = StrategicProfile(profiles)
    end
end

"""
    ScenarioCombo

One operational scenario from each representative period of a strategic period,
taken together as one year of operation. Iterating over a combo yields the
operational periods of all its scenarios, representative period by representative
period.

Annual limits (emission cap, hydro, bioenergy and biomethane limits) are imposed
once per combo, after scaling each period with `multiple_strat` to the strategic
period. `index` is the position of the combo in `scenario_combos(sp)` and is the
scenario index used by those constraints and their variables.
"""
struct ScenarioCombo{S}
    index::Int
    scenarios::Vector{S}
end

Base.iterate(combo::ScenarioCombo, state...) =
    iterate(Iterators.flatten(combo.scenarios), state...)
Base.IteratorSize(::Type{<:ScenarioCombo}) = Base.SizeUnknown()

"""
    scenario_combos(sp)

Return the scenario combos of strategic period `sp`: combo `i` holds operational
scenario `i` of every representative period. Every representative period has the
same number of operational scenarios, so there is one combo per scenario index.

What a combo represents depends on how the scenarios were generated. The scenario
generator draws the weather year and hour window separately for each season, so
the weather in combo `i` is an arbitrary pairing of seasons, not one historical
year. The gas scenario is the exception: operational scenarios are numbered
`(weather - 1) * gas_scenarios + g`, so combo `i` keeps the same gas scenario in
every season. An annual limit imposed per combo therefore holds for each of these
index-aligned combos; it is neither a worst case over all pairings of seasons nor
a limit on the expected value.
"""
function scenario_combos(sp)
    scenarios_by_period = [collect(opscenarios(rp)) for rp in repr_periods(sp)]
    count = length(first(scenarios_by_period))
    return [
        ScenarioCombo(index, [scenarios[index] for scenarios in scenarios_by_period])
        for index in 1:count
    ]
end
