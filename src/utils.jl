"""
    get_tambosim_path() -> String

Returns the TamboSim package root path. Uses the `TAMBOSIM_PATH` environment variable
if set, otherwise infers the path from the location of this source file.
"""
function get_tambosim_path()
    return get(ENV, "TAMBOSIM_PATH", dirname(@__DIR__))
end

"""
    _with_git_repo(f, path) -> Any

Return `f(repo)` for the git repository at `path`, or `nothing` if it cannot be
opened or `f` throws. libgit2 refuses a repository owned by another user (git's
`safe.directory` check), which is the usual case for a shared clone on a
cluster, so the check is switched off while `f` runs and restored afterwards.
`f` must only read: the check guards against running commands configured by
the repository's owner, which libgit2 reads never do.
"""
function _with_git_repo(f, path::AbstractString)
    LibGit2.ensure_initialized()
    validate = Ref{Cint}(1)
    ccall((:git_libgit2_opts, LibGit2.libgit2), Cint, (Cint, Ptr{Cint}...),
          Cint(LibGit2.Consts.GET_OWNER_VALIDATION), validate)
    ccall((:git_libgit2_opts, LibGit2.libgit2), Cint, (Cint, Cint...),
          Cint(LibGit2.Consts.SET_OWNER_VALIDATION), Cint(0))
    try
        repo = LibGit2.GitRepo(path)
        try
            return f(repo)
        finally
            close(repo)
        end
    catch
        return nothing
    finally
        ccall((:git_libgit2_opts, LibGit2.libgit2), Cint, (Cint, Cint...),
              Cint(LibGit2.Consts.SET_OWNER_VALIDATION), validate[])
    end
end

"""
    get_git_commit_hash(path=get_tambosim_path()) -> Union{String, Nothing}

Retrieves the Git commit hash of the TamboSim repository at `path`.
"""
function get_git_commit_hash(path::AbstractString=get_tambosim_path())::Union{String, Nothing}
    return _with_git_repo(repo -> LibGit2.string(LibGit2.head_oid(repo)), path)
end

"""
    get_git_tag(path=get_tambosim_path()) -> Union{String, Nothing}

Returns the name of a Git tag pointing at the current HEAD commit of the
TamboSim repository, or `nothing` if no tag points at HEAD. Both lightweight
and annotated tags are considered; the first match is returned.
"""
function get_git_tag(path::AbstractString=get_tambosim_path())::Union{String, Nothing}
    return _with_git_repo(path) do repo
        head = LibGit2.head_oid(repo)
        for name in LibGit2.tag_list(repo)
            commit = LibGit2.peel(LibGit2.GitCommit, LibGit2.GitObject(repo, name))
            LibGit2.GitHash(commit) == head && return name
        end
        return nothing
    end
end

"""
    is_git_dirty(path=get_tambosim_path()) -> Bool

Returns `true` if the TamboSim repository working tree has uncommitted changes,
`false` otherwise (including when the repository cannot be opened).
"""
function is_git_dirty(path::AbstractString=get_tambosim_path())::Bool
    return something(_with_git_repo(LibGit2.isdirty, path), false)
end

"""
    get_version_string() -> String

Returns the TamboSim package version string as recorded in its `Project.toml`.
"""
function get_version_string()
    string(pkgversion(TamboSim))
end

"""
    _pkg_install_provenance(dir, deps) -> Dict{String,Any}

How Pkg installed the TamboSim at `dir`, from its entry in `deps`
(`Pkg.dependencies()` of the active environment): `"tree_hash"`, the
manifest's `git-tree-sha1` of the installed source, and for a git dependency
`"repo_rev"` and `"repo_url"`, the `rev` and `url` it was added with. All
`nothing` for a checkout tracked by path (`Pkg.develop`, `[sources] path`), or
when the active manifest does not describe the copy at `dir`.
"""
function _pkg_install_provenance(dir::AbstractString, deps)
    out = Dict{String,Any}("tree_hash" => nothing, "repo_rev" => nothing, "repo_url" => nothing)
    info = get(deps, Base.PkgId(TamboSim).uuid, nothing)
    info === nothing && return out
    # The active environment may not be the one TamboSim was loaded from.
    src = info.source
    (src isa AbstractString && isdir(src) && samefile(src, dir)) || return out
    info.is_tracking_path && return out
    info.tree_hash === nothing || (out["tree_hash"] = string(info.tree_hash))
    if info.is_tracking_repo
        out["repo_rev"] = info.git_revision
        out["repo_url"] = info.git_source
    end
    return out
end

"""
    tambosim_provenance() -> Dict{String,Any}

Returns the running TamboSim version for stamping into simulation output.
`"version"` is from `Project.toml`. `"git_hash"`, `"git_tag"` and `"dirty"`
describe the loaded package's directory (`pkgdir(TamboSim)`, not
`TAMBOSIM_PATH`) when it is a git clone, including one owned by another user,
and are `nothing` otherwise.

A copy installed by Pkg has no `.git`; TamboSimProd loads TamboSim this way, as
a `[sources]` git dependency. For one, `"tree_hash"` (the manifest's
`git-tree-sha1`), `"repo_rev"` and `"repo_url"` identify the source instead
(see [`_pkg_install_provenance`](@ref)); `git log --format='%H %T' | grep
<tree_hash>` finds the commit with that tree. They are `nothing` for a clone
tracked by path, whose commit is in `"git_hash"`.

Each stage that stamps its config on the M frame also records this at
`m["provenance"][prefix]["tambosim"]`, since stages often run in separate
sessions and can run under different TamboSim versions.
"""
function tambosim_provenance()::Dict{String,Any}
    pkgver = pkgversion(TamboSim)
    dir = pkgdir(TamboSim)
    hash = get_git_commit_hash(dir)
    deps = try
        Pkg.dependencies()
    catch
        Dict{Base.UUID,Any}()   # e.g. a manifest out of step with its project
    end
    return merge(Dict{String,Any}(
        "version"  => pkgver === nothing ? nothing : string(pkgver),
        "git_hash" => hash,
        "git_tag"  => get_git_tag(dir),
        "dirty"    => hash === nothing ? nothing : is_git_dirty(dir),
    ), _pkg_install_provenance(dir, deps))
end

"""
    _stamp_provenance!(m_frame::Frame, prefix::String; extra...) -> Dict{String,Any}

Record the running TamboSim version for the stage that stamps its config at
`m_frame[prefix]`, under `m_frame["provenance"][prefix]["tambosim"]`. Keyword
arguments add further entries alongside it (e.g. `corsika_build`). Kept apart
from the config table so the caller's config dict is never modified.
"""
function _stamp_provenance!(m_frame::Frame, prefix::String; extra...)
    prov = get!(m_frame.data, "provenance") do
        Dict{String,Any}()
    end
    entry = Dict{String,Any}("tambosim" => tambosim_provenance())
    for (k, v) in extra
        entry[string(k)] = v
    end
    prov[prefix] = entry
    return entry
end

"""
    relativize!(d::Dict)

Recursively resolve path-string entries in a parsed config dictionary
against the TamboSim package directory and well-known environment
variables.

For every string-valued entry (including nested dicts):

- `_TAMBOSIM_PATH_` is substituted with the TamboSim package root (see
  `get_tambosim_path`).
- `_TAMBO_DATA_PATH_`, `_TAMBO_CORSIKA_PATH_`, and `_TAMBO_FLUPRO_PATH_`
  are substituted with the values of the `TAMBO_DATA_PATH`,
  `TAMBO_CORSIKA_PATH`, and `TAMBO_FLUPRO_PATH` environment variables
  respectively (empty string if unset). These let pipeline configs
  point at host-mounted data volumes, container-baked CORSIKA/FLUKA
  installs, etc. without being edited per-deployment.
- A string with none of the above placeholders that contains `/` and
  does not start with `/` is treated as a package-relative path and
  joined to the package root.

Modifies `d` in place.
"""
function relativize!(d::Dict)
    pkg_root = get_tambosim_path()
    tambo_data_path    = get(ENV, "TAMBO_DATA_PATH",    "")
    tambo_corsika_path = get(ENV, "TAMBO_CORSIKA_PATH", "")
    tambo_flupro_path  = get(ENV, "TAMBO_FLUPRO_PATH",  "")
    for (k, v) in pairs(d)
        if isa(v, String)
            v_new = replace(v, "_TAMBOSIM_PATH_"      => pkg_root)
            v_new = replace(v_new, "_TAMBO_DATA_PATH_"    => tambo_data_path)
            v_new = replace(v_new, "_TAMBO_CORSIKA_PATH_" => tambo_corsika_path)
            v_new = replace(v_new, "_TAMBO_FLUPRO_PATH_"  => tambo_flupro_path)
            if v_new == v && contains(v, '/') && !startswith(v, '/') && !contains(v, ' ')
                v_new = joinpath(pkg_root, v)
            end
            d[k] = v_new
        elseif isa(v, Dict)
            relativize!(v)
        end
    end
end

# ---------------------------------------------------------------------------
# Config key checks
#
# TamboSim warns about any config key it does not recognize, so a misspelt or
# retired key is reported instead of being silently ignored. Each stage checks
# the table it is given (check_injection_config, check_proposal_config,
# check_corsika_config), and check_config checks a whole config file. The key
# is still ignored, so configs written for earlier versions keep running;
# unrecognized keys become an error in TamboSim 2.0. The stages stamp their
# config on the M frame as given, unrecognized keys included, so the frame
# records what the user wrote; a key's presence there does not mean it was used.
# ---------------------------------------------------------------------------

"""
    _check_config_keys(where, config, allowed) -> nothing

Warn about every key of `config` not in `allowed`, listing the permitted keys;
the keys are ignored. `where` names the table in the message, e.g.
`"[corsika]"`. Each table and set of unrecognized keys warns once per session,
so a check that runs per job (`build_corsika_argv`) does not repeat it.
"""
function _check_config_keys(where::AbstractString, config::AbstractDict, allowed)
    unknown = sort!([string(k) for k in keys(config) if !(k in allowed)])
    isempty(unknown) && return nothing
    @warn string(where, " has unrecognized key(s): ", join(repr.(unknown), ", "),
                 ". TamboSim ignores them; from TamboSim 2.0 they will be an error. ",
                 "Permitted keys: ", join(allowed, ", "), ".") maxlog=1 _id=Symbol(
                 where, " ", join(unknown, " "))
    return nothing
end

"""
    CONFIG_SECTIONS

The top-level tables of a TamboSim config file, as the scripts in
`examples/templates/` read it. See [`check_config`](@ref).
"""
const CONFIG_SECTIONS = ("geometry", "injection", "proposal", "corsika")

"""
    GEOMETRY_CONFIG_KEYS

The keys `[geometry]` may hold: `geometry_path`, the GCD bundle the templates
load.
"""
const GEOMETRY_CONFIG_KEYS = ("geometry_path",)

"""
    check_config(config::AbstractDict; extra_keys=(), inject=true) -> nothing

Warn about every key in a whole TamboSim config that nothing reads:

- a top-level key other than [`CONFIG_SECTIONS`](@ref) or `extra_keys` (for a
  caller whose files carry settings of its own, such as the `corsika_binary`
  suite's `max_showers`);
- a `[geometry]` key other than [`GEOMETRY_CONFIG_KEYS`](@ref);
- a key in `[injection]`, `[proposal]` or `[corsika]` that its stage would
  warn about ([`check_injection_config`](@ref) against the keys of the table's
  `strategy`, [`check_proposal_config`](@ref), [`check_corsika_config`](@ref)).

Those keys are ignored, and become an error in TamboSim 2.0. Throw an error for
a config no stage could run: a section that is not a table, or an
`[injection]` table whose `strategy` is missing or unknown.

Pass `inject=false` from a caller that never runs injection, such as templates
4–6. A missing or unknown `strategy` is then not an error, and an `[injection]`
table without a known one is checked against the keys of every strategy
together.

The stages check their own tables whenever they run, so this matters for code
that loads a whole file: call it right after `TOML.parsefile`, so the warnings
come before any work is done.
"""
function check_config(config::AbstractDict; extra_keys=(), inject::Bool=true)
    _check_config_keys("The config's top level", config, (CONFIG_SECTIONS..., extra_keys...))
    for name in CONFIG_SECTIONS
        haskey(config, name) || continue
        config[name] isa AbstractDict ||
            error("[$name] must be a table, got $(repr(config[name]))")
    end
    haskey(config, "geometry") &&
        _check_config_keys("[geometry]", config["geometry"], GEOMETRY_CONFIG_KEYS)
    if haskey(config, "injection")
        injection = config["injection"]
        strategy = get(injection, "strategy", nothing)
        known = strategy isa AbstractString && haskey(INJECTION_CONFIG_KEYS, strategy)
        if inject || known
            strategy === nothing && error(
                "[injection] is missing `strategy`; set it to one of ",
                join(repr.(sort!(collect(keys(INJECTION_CONFIG_KEYS)))), ", "), ".")
            check_injection_config(injection, strategy)
        else
            # Nothing here injects, so no strategy is needed to run.
            _check_config_keys("[injection]", injection,
                               sort!(union(values(INJECTION_CONFIG_KEYS)...)))
        end
    end
    haskey(config, "proposal") && check_proposal_config(config["proposal"])
    haskey(config, "corsika") && check_corsika_config(config["corsika"])
    return nothing
end
