
using CSV
using HiGHS
using JuMP
using OpenEMPIRE
using Dates
using Logging
using Random
using Test
using TimeStruct
using YAML
# using Xpress

include("test_excel.jl")
include("test_csv.jl")
include("test_scenario_csv.jl")
include("test_annuity.jl")
include("test_natural_gas.jl")
include("test_hydrogen.jl")
include("test_industry.jl")
include("test_out_of_sample.jl")
include("test_oos_full_year.jl")
include("test_oos_aggregation.jl")
include("test_runner_performance.jl")
include("test_runner_manifest.jl")
include("test_runner_staging.jl")
include("test_runner_spec.jl")
#include("test_interface.jl")
include("test_timestruct.jl")
include("test_solve.jl")

@testset "Excel" begin
    test_read_excel_sets()
    test_read_excel_params()
end

@testset "CSV" begin
    test_read_csv_dataset()
    test_internalempire_generator_max_installed_cap_by_period()
    test_ccs_fixed_cost_is_data_driven()
    test_read_bundled_csv_datasets()
    test_read_full_model_int_dataset()
    test_internalempire_bioenergy_constraints()
    test_internalempire_missing_hydro_default()
    test_internalempire_missing_line_efficiency_default()
    test_native_timestruct_operational_weights()
    test_write_solution_csv_tables()
    test_europe_summary_uses_per_scenario_totals()
    test_europe_summary_load_weighted_price()
end

@testset "Natural gas" begin
    test_natural_gas_csv_loading_and_validation()
    test_natural_gas_scenario_mapping_and_costs()
    test_gas_marginal_cost_without_a_fuel_price()
    test_full_model_int_gas_generators_are_priced()
    test_natural_gas_validation_is_enforced()
    test_multiple_gas_scenarios_rejected_until_verified()
    test_natural_gas_multi_period_scenario_weighting()
    test_weather_profiles_replicate_across_gas_scenarios()
    test_natural_gas_model_and_results()
    test_natural_gas_storage_transport_and_supply_edges()
    test_natural_gas_three_by_three_scenarios()
end

@testset "Hydrogen foundation" begin
    test_hydrogen_csv_loading_and_validation()
    test_hydrogen_malformed_cell_errors()
    test_hydrogen_sparse_variables()
    test_hydrogen_full_model_smoke()
    test_hydrogen_storage_rate_inputs()
    test_hydrogen_storage_rate_model()
    test_hydrogen_initial_capacity_inputs()
    test_hydrogen_initial_capacity_model()
    test_hydrogen_without_import_terminals()
end

@testset "Industry foundation" begin
    test_industry_loading_gates_and_active_pathways()
    test_industry_validation_and_units()
    test_industry_cement_co2_tables()
    test_industry_dataset_validator_negative_controls()
    test_industry_gas_only_model()
    test_industry_model_results_and_oos()
    test_industry_controlled_solution_parity()
    test_industry_algebra_fingerprint_negative_controls()
end

@testset "CSV scenarios" begin
    test_read_raw_csv_scenarios()
    test_raw_tables_must_share_timestamp_axis()
    test_fixed_sample_raw_csv_scenarios()
    test_configurable_regular_scenario_seasons()
    test_season_months_match_python()
    test_december_is_sampled_into_fall()
    test_scenario_filter_metrics_and_clustering()
    test_scenario_filter_make_and_use()
    test_scenario_filter_defaults()
    test_python_fixed_sample_scenario_parity()
    test_create_model_with_raw_csv_scenarios()
    test_generate_scenarios_without_model()
    test_write_scenario_sampling_key_artifacts()
    test_write_scenario_copula_cluster_artifacts()
    test_copula_clusters_make_writes_csv()
    test_copula_clusters_use_samples_from_clusters()
    test_copula_clusters_multiple_variables()
    test_filter_takes_precedence_over_copula_clusters()
    test_copula_clusters_use_without_make_errors()
    test_copula_clusters_invalid_copula_name_errors()
    test_create_model_accepts_optimizer_type()
    test_storage_constraints_match_python_formulation()
    test_create_model_adds_storage_max_constraints()
    test_offshore_transmission_cap_is_on_by_default()
    test_offshore_energy_hub_converter()
    test_offshore_wind_farm_without_generators_is_rejected()
    test_emission_constraints_match_python_formulation()
    test_objective_matches_component_sum()
    test_native_dual_weight_normalization()
    test_create_model_respects_emission_cap_config()
    test_norwegian_elspot_columns_map_to_their_nodes()
    test_norwegian_availability_is_populated()
end

@testset "Out-of-sample" begin
    test_generate_single_oos_scenario_tree()
    test_prepare_oos_experiment()
    test_prepare_oos_execution_queue()
    test_manage_oos_execution_queue()
    test_fixed_investment_provenance_and_compatibility()
    test_fix_investments_from_results()
    test_fix_only_investment_capacities()
    test_fixed_investment_key_validation()
    test_oos_omits_investment_only_constraints()
end

@testset "OOS full-year" begin
    test_internalempire_full_year_foundation()
    test_full_year_oos_generation()
    test_chronological_oos_fixture_semantics()
    test_chronological_source_validation()
end

@testset "OOS aggregation" begin
    test_oos_physical_time_weights()
    test_oos_chronological_full_year_time_weights()
    test_internalempire_full_year_aggregation()
    test_summarize_and_aggregate_oos_results()
    test_oos_aggregation_rejects_changed_investments()
end

@testset "Runner performance" begin
    test_runner_performance_helpers()
end

@testset "Runner manifest" begin
    test_runner_manifest_helpers()
end

@testset "Runner staging" begin
    test_stage_run_inputs_copies_without_mutating_source()
end

@testset "Runner spec" begin
    test_resolve_julia_run_spec()
    test_gurobi_numeric_attribute_parsing()
    test_resolve_single_tree_oos_run_spec()
    test_reject_incomplete_oos_runner_options()
    test_reject_mismatched_oos_tree_config()
    test_runner_solver_result_extraction()
end

@testset "Annuity" begin
    test_annuity_factor()
    test_present_value()
    test_hydrogen_investment_cost_zero_rate()
    test_generator_fixed_om_on_installed_capacity()
end

@testset "Validate" begin
    test_validate_params()
end

# @testset "Interface" begin
#     test_interface()
# end

@testset "TimeStruct" begin
    test_timestruct()
    test_chronological_timestruct()
    test_scenario_combos()
    test_variables()
    test_variable_large()
    test_constraints()
end

@testset "Solve" begin
    test_solve()
end
