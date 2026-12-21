include("testsetup.jl")
"""
Tests for the PROPOSAL interface.

These tests focus on helper functions, structures, and initialization
that can be tested without the full external bindings.
"""

# ============================================================================
# Test functions
# ============================================================================

function run_julia_interfaces_tests()
    @testset "PROPOSAL Interface" begin
        test_is_proposal_available()
        test_init_proposal_tables_path()
        test_init_proposal_idempotent()
    end
end

# ============================================================================
# PROPOSAL Interface Tests
# ============================================================================

function test_is_proposal_available()
    # This function should return a boolean
    result = is_proposal_available()
    @test result isa Bool
    # In the test environment, PROPOSAL likely isn't fully available
    # so we just check that the function runs without error
end

function test_init_proposal_tables_path()
    tables_path = get_tambosim_path() * "/resources/proposal_tables"
    init_proposal(Dict("tablespath" => tables_path, "vcut" => 0.5))
    @test abspath(TamboSim._config_dir[]) == abspath(tables_path)
end

function test_init_proposal_idempotent()
    tables_path = get_tambosim_path() * "/resources/proposal_tables"
    init_proposal(Dict("tablespath" => tables_path, "vcut" => 0.5))
    # Calling a second time must not error and must leave tables path unchanged.
    init_proposal(Dict("tablespath" => tables_path, "vcut" => 0.5))
    @test abspath(TamboSim._config_dir[]) == abspath(tables_path)
end
if abspath(PROGRAM_FILE) == @__FILE__
    @testset "Julia Interfaces" begin
        run_julia_interfaces_tests()
    end
end
