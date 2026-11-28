using JuMP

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
