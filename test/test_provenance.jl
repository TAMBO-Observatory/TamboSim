# Provenance stamps: tambosim_provenance, the git helpers it reads with, and
# its fallback to the manifest for a TamboSim installed by Pkg.

_owner_validation() = begin
    v = Ref{Cint}(-1)
    ccall((:git_libgit2_opts, TamboSim.LibGit2.libgit2), Cint, (Cint, Ptr{Cint}...),
          Cint(TamboSim.LibGit2.Consts.GET_OWNER_VALIDATION), v)
    v[]
end

function run_provenance_tests()
    @testset "tambosim_provenance from the test checkout" begin
        check_tambosim_provenance(tambosim_provenance())
    end

    @testset "git helpers: non-repository, owner check restored" begin
        before = _owner_validation()
        mktempdir() do d
            @test get_git_commit_hash(d) === nothing
            @test get_git_tag(d) === nothing
            @test is_git_dirty(d) === false
        end
        @test _owner_validation() == before
        # The owner check is off while the reader runs, and back afterwards
        # even when the reader throws. A repository of its own, since the
        # package under test may be an install without `.git`.
        mktempdir() do d
            close(TamboSim.LibGit2.init(d))
            @test TamboSim._with_git_repo(_ -> _owner_validation(), d) == 0
            @test TamboSim._with_git_repo(_ -> error("boom"), d) === nothing
        end
        @test _owner_validation() == before
    end

    @testset "_pkg_install_provenance" begin
        uuid = Base.PkgId(TamboSim).uuid
        dir  = pkgdir(TamboSim)
        tree = "0123456789abcdef0123456789abcdef01234567"
        url  = "git@github.com:TAMBO-Observatory/TamboSim.git"
        # Stand-in for a Pkg.API.PackageInfo, with the fields read.
        entry(; source=dir, path=false, repo=true, tree_hash=Base.SHA1(tree)) =
            (; source, is_tracking_path=path, is_tracking_repo=repo, tree_hash,
               git_revision=repo ? "v1.2.0" : nothing, git_source=repo ? url : nothing)
        prov(deps) = TamboSim._pkg_install_provenance(dir, deps)
        none = Dict{String,Any}("tree_hash" => nothing, "repo_rev" => nothing, "repo_url" => nothing)

        # A [sources] git dependency, as TamboSimProd loads it.
        @test prov(Dict(uuid => entry())) ==
              Dict{String,Any}("tree_hash" => tree, "repo_rev" => "v1.2.0", "repo_url" => url)
        # A registered release: the tree hash alone.
        @test prov(Dict(uuid => entry(repo=false))) ==
              Dict{String,Any}("tree_hash" => tree, "repo_rev" => nothing, "repo_url" => nothing)
        # Tracked by path: the commit is in git_hash instead.
        @test prov(Dict(uuid => entry(path=true, repo=false, tree_hash=nothing))) == none
        # The active manifest describes another copy than the one loaded.
        mktempdir() do other
            @test prov(Dict(uuid => entry(source=other))) == none
        end
        # TamboSim is not in the active manifest at all.
        @test prov(Dict()) == none
    end
end
