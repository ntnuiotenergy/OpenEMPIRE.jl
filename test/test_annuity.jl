"""
Numerical tests for the annuity (capital recovery) factor.

InternalEMPIRE corrected the exponent from `1 - lifetime` to `-lifetime` in
b3186227 ("Fix WACC calculation to recover the capital cost over lifetime"), so the
factor is now the textbook present value of `life` annual payments of 1. These tests
pin the corrected convention against closed-form values and guard against a silent
return of the old one.
"""
function test_annuity_factor()
    # a_n = (1 - (1+w)^-n) / w, computed independently of the implementation.
    closed_form(wacc, life) = (1 - (1 + wacc)^(-life)) / wacc

    for (wacc, life) in ((0.05, 10), (0.05, 40), (0.05, 20), (0.05, 25), (0.07, 30))
        @test OpenEMPIRE.annuity_factor(wacc, life) ≈ closed_form(wacc, life)
    end

    # Representative lifetimes, to 10 significant digits.
    @test OpenEMPIRE.annuity_factor(0.05, 10) ≈ 7.721734929 atol = 1e-9
    @test OpenEMPIRE.annuity_factor(0.05, 40) ≈ 17.15908635 atol = 1e-8

    # The superseded `1 - life` convention must not come back. It spreads capital over
    # one payment fewer, so it is strictly smaller and the annual charge strictly
    # larger: +8.6% at a 10-year lifetime, +0.8% at 40 years.
    for life in (10, 40)
        superseded = (1 - (1 + 0.05)^(1 - life)) / 0.05
        @test !isapprox(OpenEMPIRE.annuity_factor(0.05, life), superseded; atol = 1e-9)
        @test OpenEMPIRE.annuity_factor(0.05, life) > superseded
    end

    # An annual charge is capital / a_n; check the ratio the model actually applies.
    @test 1 / OpenEMPIRE.annuity_factor(0.05, 10) ≈ 0.1295045750 atol = 1e-9

    # A one-year asset recovers exactly its capital discounted one period.
    @test OpenEMPIRE.annuity_factor(0.05, 1) ≈ 1 / 1.05 atol = 1e-12

    # At a zero rate the closed form is 0/0; the factor is its limit, the lifetime,
    # so the annual charge is capital / life (straight-line recovery).
    for life in (1, 10, 40)
        @test OpenEMPIRE.annuity_factor(0.0, life) === float(life)
        @test OpenEMPIRE.annuity_factor(0, life) == life
        @test OpenEMPIRE.annuity_factor(1e-9, life) ≈ life rtol = 1e-6
    end

    return nothing
end

function test_hydrogen_investment_cost_zero_rate()
    # Three 5-year strategic periods; the first leaves 15 remaining years.
    periods = TwoLevel(3, 5, SimpleTimes(1, 1))
    sps = collect(strat_periods(periods))
    cost(wacc, rate; life = 20, sp = sps[1]) = OpenEMPIRE._internalempire_investment_cost(
        1000.0, 10.0, life, sp, sps, wacc, rate,
    )

    # Zero rates: capital / life + O&M per year, summed undiscounted over the active years.
    @test cost(0.0, 0.0) == (1000.0 / 20 + 10.0) * 15
    @test cost(0.0, 0.0; life = 10) == (1000.0 / 10 + 10.0) * 10
    @test cost(0.0, 0.0; sp = sps[3]) == (1000.0 / 20 + 10.0) * 5

    # Continuous at zero, and each guard works independently.
    @test cost(1e-9, 1e-9) ≈ cost(0.0, 0.0) rtol = 1e-6
    @test cost(0.0, 0.05) ≈ cost(1e-9, 0.05) rtol = 1e-6
    @test cost(0.05, 0.0) ≈ cost(0.05, 1e-9) rtol = 1e-6

    # Positive rates are unchanged: annualised charge times an annuity-due over 15 years.
    @test cost(0.05, 0.05) ≈
          (1000.0 / OpenEMPIRE.annuity_factor(0.05, 20) + 10.0) *
          OpenEMPIRE.present_value(1.0, 0.05, 15; at_start = true)

    return nothing
end

function test_present_value()
    # Ordinary annuity and annuity-due at a positive rate.
    @test OpenEMPIRE.present_value(100.0, 0.05, 10; at_start = false) ≈
          100 * OpenEMPIRE.annuity_factor(0.05, 10)
    @test OpenEMPIRE.present_value(100.0, 0.05, 10; at_start = true) ≈
          100 * OpenEMPIRE.annuity_factor(0.05, 10) * 1.05

    # At a zero rate both timings give the undiscounted sum, not NaN.
    for at_start in (true, false), years in (1, 5, 40)
        pv = OpenEMPIRE.present_value(100.0, 0.0, years; at_start)
        @test !isnan(pv)
        @test pv == 100.0 * years
        @test OpenEMPIRE.present_value(100.0, 1e-9, years; at_start) ≈ pv rtol = 1e-6
    end

    return nothing
end

"""
Generator fixed O&M is charged on installed capacity in the objective, not annualised
into the investment cost (InternalEMPIRE 5165d3d). Per strategic period the coefficient
on `genInstalledCap` is
`discount_multiplier * operationalDiscountrate * 1000 * genFixedOMCost`, with
`operationalDiscountrate = Σ_{j=0}^{years-1} (1+r)^-j`.
"""
function test_generator_fixed_om_on_installed_capacity()
    sets = OpenEMPIRE.EmpireSets(
        Generator = ["gas"],
        Node = ["A"],
        GeneratorsOfNode = [("A", "gas")],
    )
    periods = OpenEMPIRE.create_timestruct(2, 5, 1, 2, 0, 0, 1)
    sps = collect(strat_periods(periods))
    rate = 0.05

    # `local`: without it the closure would assign the outer `params` below.
    function invest_cost(fixed_om)
        local p = OpenEMPIRE.EmpireParams()
        p.WACC = rate
        p.discountRate = rate
        p.genCapitalCost = Dict("gas" => StrategicProfile([800.0, 700.0]))
        p.genLifetime = Dict("gas" => 30.0)
        p.genFixedOMCost = Dict("gas" => StrategicProfile(fixed_om))
        OpenEMPIRE.preprocess_invest_cost(p, sets, periods)
        return p, [OpenEMPIRE.gen_invest_cost(p, "gas", sp) for sp in sps]
    end

    # The investment cost does not depend on fixed O&M any more.
    params, with_om = invest_cost([20.0, 30.0])
    _, without_om = invest_cost([0.0, 0.0])
    @test with_om == without_om
    @test with_om[1] ≈ OpenEMPIRE.present_value(
        800.0 / OpenEMPIRE.annuity_factor(rate, 30) * 1000, rate, 10; at_start = true,
    )

    discounter = Discounter(rate, 1, periods)
    emp = JuMP.Model()
    OpenEMPIRE.create_variables(emp, sets, periods)
    components = OpenEMPIRE.objective_component_expressions(emp, sets, params, periods, discounter)
    installed = emp[:genInstalledCap]
    for (sp, fixed_om) in zip(sps, (20.0, 30.0))
        operational_discount = sum((1 + rate)^(-j) for j in 0:4)
        expected = objective_weight(sp, discounter) * operational_discount * 1000 * fixed_om
        @test JuMP.coefficient(components.generator_fixed_om, installed["A", "gas", sp]) ≈ expected
        # It is a cost on installed capacity, not on new investment.
        @test JuMP.coefficient(components.generator_investment, installed["A", "gas", sp]) == 0
    end
    return nothing
end
