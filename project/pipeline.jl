#=
BIDS Diffusion MRI Pipeline: eddy-current correction + DTI fit

Takes diffusion-weighted images from a BIDS dataset and runs two stages with FSL:

  1. Preprocessing  - brain mask from the first b0 (bet), then eddy-current and
                      motion correction (eddy), which also rotates the b-vectors.
  2. Processing     - diffusion tensor fit (dtifit) on the corrected data,
                      producing FA, MD, eigenvalue and eigenvector maps.

The eddy step is slow (minutes to hours) and is not always repeated:

  - It is reused when the output directory already holds corrected data made
    from the same input files (by checksum), the same settings and the same FSL
    and pipeline versions, as listed in *_desc-preproc_dwi.json. Anything else
    runs eddy again. To force a rerun, delete that JSON file.
  - --skip-preprocessing leaves eddy out entirely and fits the tensor to the
    uncorrected data. Existing corrected data is left untouched.

The brain mask is always remade; it takes seconds and the tensor fit needs it.

Reproducibility of eddy:
    With the fixed seed (--seed) and the default --threads 1, rerunning on the
    same input gives bit-for-bit identical output. With more threads eddy is
    faster but no longer exactly repeatable: on test data, two runs differed by
    about 0.001 in signal (mean signal ~200) and up to 0.001 in FA. "--threads
    auto" uses every CPU available to the process. The thread count used is
    recorded in *_desc-preproc_dwi.json.

BIDS input expected (sessions are optional):
    dataset/
        dataset_description.json
        sub-01/
            dwi/
                sub-01_dwi.nii.gz
                sub-01_dwi.bval
                sub-01_dwi.bvec
                sub-01_dwi.json      (optional, see "Acquisition parameters")

Output (BIDS derivatives, default <bids-dir>/derivatives/dwi_pipeline; see
"Default paths" for the container):
    sub-01/dwi/
        sub-01_desc-preproc_dwi.nii.gz / .bval / .bvec   corrected data
        sub-01_desc-preproc_dwi.json                     how the corrected data was made
        sub-01_desc-brain_mask.nii.gz                    brain mask
        sub-01_model-tensor_param-<name>_dwimap.nii.gz   fa, md, mo, s0, l1-l3, v1-v3, tensor
        sub-01_provenance.json                           record of the latest run
    work/sub-01/                                         intermediates, eddy QC text files, commands.log

Usage:
    # One-time setup: install the exact package versions recorded in Manifest.toml
    julia --project=. -e 'using Pkg; Pkg.instantiate()'

    # Single subject
    julia --project=. pipeline.jl --bids-dir /path/to/dataset --subject 01

    # All subjects, custom output location, faster eddy (see "Reproducibility of eddy")
    julia --project=. pipeline.jl --bids-dir /path/to/dataset --all \
        --output-dir /path/to/derivatives --threads auto

    # Only sessions 01 and 02 of one subject (default: every session). Subject and
    # session numbers match whatever their zero padding, so 1 finds sub-01.
    julia --project=. pipeline.jl --bids-dir /path/to/dataset --subject 1 --session 1 2

    # Tensor fit only, on the uncorrected data
    julia --project=. pipeline.jl --bids-dir /path/to/dataset --subject 01 --skip-preprocessing

Default paths:
    --bids-dir defaults to the environment variable DWI_PIPELINE_BIDS_DIR. When
    --output-dir is not given, results go to the directory named by
    DWI_PIPELINE_OUTPUT_DIR if that directory exists, and otherwise to
    <bids-dir>/derivatives/dwi_pipeline. The container sets the two variables to
    /data and /out, so mounting a dataset at /data (and, optionally, a results
    folder at /out) is enough.

File ownership:
    If the pipeline is started as root, as Docker does by default, it switches
    to the user and group that own the output folder before writing anything,
    so results do not end up owned by root.

Acquisition parameters:
    eddy needs the phase-encoding direction and total readout time. They are read
    from PhaseEncodingDirection and TotalReadoutTime in the DWI's JSON sidecar, or
    from --pe-direction / --readout-time. If neither is available the pipeline falls back
    to "j" and 0.05 s and logs a warning. Without a fieldmap the sign and readout
    time have little effect, but the phase-encoding AXIS must be right, so check
    the warning if you see it.

Requirements:
    - Julia 1.13.4; packages at the exact versions recorded in Manifest.toml
    - FSL 6.0.6+ (developed with 6.0.7.22) with FSLDIR set

Author: Tom Stone
Version: 0.2.0
=#

using ArgParse
using Dates
using JSON
using SHA

const PIPELINE_NAME = "dwi_pipeline"
const PIPELINE_VERSION = "0.2.0"

# BIDS PhaseEncodingDirection -> unit vector written to eddy's --acqp file
const PE_VECTORS = Dict(
    "i" => (1, 0, 0), "i-" => (-1, 0, 0),
    "j" => (0, 1, 0), "j-" => (0, -1, 0),
    "k" => (0, 0, 1), "k-" => (0, 0, -1),
)

# Used only when the sidecar and the command line both lack the value.
const FALLBACK_PE_DIRECTION = "j"     # anterior-posterior axis, the usual choice for axial EPI
const FALLBACK_READOUT_TIME = 0.05    # seconds; placeholder suggested in the FSL eddy documentation

# Environment variables that supply --bids-dir and --output-dir when the options
# are not given. The container sets them to its mount points, /data and /out.
const BIDS_DIR_VARIABLE = "DWI_PIPELINE_BIDS_DIR"
const OUTPUT_DIR_VARIABLE = "DWI_PIPELINE_OUTPUT_DIR"

# Set by the container to its own image name. When present, the help message
# ends with instructions for mounting data into the container.
const IMAGE_VARIABLE = "DWI_PIPELINE_IMAGE"

const FSL_TOOLS = ["fslval", "fslroi", "bet", "dtifit"]
const EDDY_CANDIDATES = ["eddy", "eddy_cpu"]


# ----------------------------------------------------------------------------
# FSL
# ----------------------------------------------------------------------------

"""
    setup_fsl() -> NamedTuple

Check that FSL is installed, make its tools visible to child processes, and
force compressed NIfTI output. Returns the FSL directory, version, and the
eddy executable to use.
"""
function setup_fsl()
    fsldir = get(ENV, "FSLDIR", "")
    isdir(fsldir) || error("FSLDIR is not set or does not point to a directory. " *
                           "Install FSL and source its setup script first.")

    ENV["FSLOUTPUTTYPE"] = "NIFTI_GZ"
    ENV["PATH"] = join([joinpath(fsldir, "share", "fsl", "bin"), joinpath(fsldir, "bin"), ENV["PATH"]], ":")

    missing_tools = filter(tool -> Sys.which(tool) === nothing, FSL_TOOLS)
    isempty(missing_tools) || error("FSL tools not found on PATH: $(join(missing_tools, ", "))")

    eddy_index = findfirst(name -> Sys.which(name) !== nothing, EDDY_CANDIDATES)
    eddy_index === nothing && error("No eddy executable found (looked for $(join(EDDY_CANDIDATES, ", ")))")

    return (dir = fsldir, version = fsl_version(fsldir), eddy = EDDY_CANDIDATES[eddy_index])
end


"""
    fsl_version(fsldir) -> String

The FSL release number of a full installation. A minimal installation (as in
the Docker image) has no release number, so the versions of the conda packages
that provide the tools are reported instead.
"""
function fsl_version(fsldir)
    version_file = joinpath(fsldir, "etc", "fslversion")
    isfile(version_file) && return String(strip(read(version_file, String)))

    conda_meta = joinpath(fsldir, "conda-meta")
    packages = String[]
    for name in (isdir(conda_meta) ? sort(readdir(conda_meta)) : String[])
        found = match(r"^(fsl-(?:avwutils|bet2|eddy|fdt))-([^-]+)-[^-]+\.json$", name)
        found !== nothing && push!(packages, "$(found.captures[1]) $(found.captures[2])")
    end
    return isempty(packages) ? "unknown" : join(packages, ", ")
end


"""
    run_logged(cmd, log_file, commands)

Run an external command, appending its output to `log_file` and its command
line to `commands` (kept for the provenance record). Throws if it fails.
"""
function run_logged(cmd::Cmd, log_file::AbstractString, commands::Vector{String})
    command_line = join(cmd.exec, " ")
    @info "Running: $command_line"
    push!(commands, command_line)

    process = open(log_file, "a") do io
        println(io, "\n\$ ", command_line)
        flush(io)
        run(pipeline(ignorestatus(cmd); stdout = io, stderr = io))
    end
    success(process) || error("Command failed with exit code $(process.exitcode): $command_line\n" *
                              "See the log for details: $log_file")
    return nothing
end


# ----------------------------------------------------------------------------
# Inputs
# ----------------------------------------------------------------------------

"""
    get_subjects(bids_dir) -> Vector{String}

Subject labels (without the `sub-` prefix) found in the dataset.
"""
function get_subjects(bids_dir::AbstractString)
    return [replace(name, r"^sub-" => "") for name in sort(readdir(bids_dir))
            if startswith(name, "sub-") && isdir(joinpath(bids_dir, name))]
end


"""
    match_label(requested, available) -> Union{String, Nothing}

Find a requested subject or session label among those in the dataset. An exact
match wins. Otherwise a number matches whatever its zero padding, so "1", "01"
and "001" all find `sub-01`. Returns `nothing` if there is no match; it is an
error if the number matches several differently padded labels.
"""
function match_label(requested::AbstractString, available)
    requested in available && return String(requested)
    is_number(label) = occursin(r"^[0-9]+$", label)
    is_number(requested) || return nothing
    value(label) = lstrip(label, '0')
    matches = [label for label in available if is_number(label) && value(label) == value(requested)]
    length(matches) > 1 && error("\"$requested\" matches several labels: " * join(matches, ", "))
    return isempty(matches) ? nothing : String(only(matches))
end


"""
    find_dwi_runs(bids_dir, subject, sessions = nothing) -> Vector{String}

The `*_dwi.nii[.gz]` images for a subject.

With `sessions = nothing`, everything is returned: `sub-X/dwi` and every
`sub-X/ses-*/dwi`. With a list of session labels (without the `ses-` prefix),
only those sessions are searched, and it is an error if the subject lacks one.
Session numbers match whatever their zero padding (see `match_label`).
"""
function find_dwi_runs(bids_dir::AbstractString, subject::AbstractString, sessions = nothing)
    subject_dir = joinpath(bids_dir, "sub-$subject")
    isdir(subject_dir) || error("Subject directory not found: $subject_dir")

    available = [replace(name, r"^ses-" => "") for name in sort(readdir(subject_dir))
                 if startswith(name, "ses-") && isdir(joinpath(subject_dir, name))]
    if sessions === nothing
        dwi_dirs = [joinpath(subject_dir, "dwi"); [joinpath(subject_dir, "ses-$ses", "dwi") for ses in available]]
        searched = "under $subject_dir"
    else
        matched = [match_label(ses, available) for ses in sessions]
        missing_sessions = sessions[matched .=== nothing]
        isempty(missing_sessions) || error(
            "sub-$subject has no session " * join(missing_sessions, ", ") * " (" *
            (isempty(available) ? "the subject has no ses-* folders; leave out --session" :
                                  "available: " * join(available, ", ")) * ")")
        matched = unique(matched)
        dwi_dirs = [joinpath(subject_dir, "ses-$ses", "dwi") for ses in matched]
        searched = "in session " * join(matched, ", ")
    end

    runs = String[]
    for dwi_dir in filter(isdir, dwi_dirs), name in sort(readdir(dwi_dir))
        occursin(r"_dwi\.nii(\.gz)?$", name) && push!(runs, joinpath(dwi_dir, name))
    end
    isempty(runs) && error("No *_dwi.nii[.gz] files found for sub-$subject $searched")
    return runs
end


"""
    read_gradients(bval_file, bvec_file, n_volumes, b0_threshold) -> Vector{Float64}

Read the b-values and check that the gradient tables are complete, match the
image, and are sufficient for a tensor fit. Returns the b-values.
"""
function read_gradients(bval_file, bvec_file, n_volumes::Integer, b0_threshold::Real)
    for file in (bval_file, bvec_file)
        isfile(file) || error("Gradient file not found: $file")
    end

    bvals = parse.(Float64, split(read(bval_file, String)))
    length(bvals) == n_volumes ||
        error("$(basename(bval_file)) has $(length(bvals)) b-values but the image has $n_volumes volumes")

    bvec_rows = [split(line) for line in eachline(bvec_file) if !isempty(strip(line))]
    length(bvec_rows) == 3 && all(row -> length(row) == n_volumes, bvec_rows) ||
        error("$(basename(bvec_file)) must have 3 rows of $n_volumes values (FSL format)")

    n_b0 = count(<=(b0_threshold), bvals)
    n_b0 >= 1 || error("No b0 volumes found (b <= $b0_threshold)")
    n_volumes - n_b0 >= 6 ||
        error("A tensor fit needs at least 6 diffusion-weighted volumes, found $(n_volumes - n_b0)")

    return bvals
end


"""
    acquisition_parameters(sidecar, pe_direction_override, readout_override) -> NamedTuple

Phase-encoding direction and total readout time for eddy, taken from the
command line, then the JSON sidecar, then the documented fallbacks. The source
of each value is returned so it can be recorded.
"""
function acquisition_parameters(sidecar, pe_direction_override, readout_override)
    metadata = isfile(sidecar) ? JSON.parsefile(sidecar) : Dict{String,Any}()

    pe_direction, pe_direction_source =
        if pe_direction_override !== nothing
            pe_direction_override, "command line"
        elseif haskey(metadata, "PhaseEncodingDirection")
            metadata["PhaseEncodingDirection"], "sidecar"
        else
            @warn "PhaseEncodingDirection not found in $(basename(sidecar)); assuming \"$FALLBACK_PE_DIRECTION\". " *
                  "Pass --pe-direction if the phase-encoding axis is different."
            FALLBACK_PE_DIRECTION, "fallback"
        end
    haskey(PE_VECTORS, pe_direction) ||
        error("Unsupported PhaseEncodingDirection \"$pe_direction\" (expected one of $(join(sort(collect(keys(PE_VECTORS))), ", ")))")

    readout_time, readout_time_source =
        if readout_override !== nothing
            readout_override, "command line"
        elseif haskey(metadata, "TotalReadoutTime")
            Float64(metadata["TotalReadoutTime"]), "sidecar"
        else
            @warn "TotalReadoutTime not found in $(basename(sidecar)); using $FALLBACK_READOUT_TIME s."
            FALLBACK_READOUT_TIME, "fallback"
        end
    readout_time > 0 || error("Total readout time must be positive, got $readout_time")

    return (; pe_direction, pe_direction_source, readout_time, readout_time_source)
end


sha256_file(path) = bytes2hex(open(sha256, path))


# ----------------------------------------------------------------------------
# Stage 1: preprocessing
# ----------------------------------------------------------------------------

"""
    make_brain_mask(dwi, bvals, params, work_dir, log_file, commands) -> String

Extract the first b0 volume and brain-mask it with FSL bet. Returns the path
of the mask inside `work_dir`. This always runs: it takes seconds, and both
eddy and the tensor fit need the mask.
"""
function make_brain_mask(dwi, bvals, params, work_dir, log_file, commands)
    # FSL counts volumes from 0
    b0_index = findfirst(<=(params.b0_threshold), bvals) - 1
    b0 = joinpath(work_dir, "b0.nii.gz")
    run_logged(`fslroi $dwi $b0 $b0_index 1`, log_file, commands)

    b0_brain = joinpath(work_dir, "b0_brain.nii.gz")
    run_logged(`bet $b0 $b0_brain -m -f $(params.bet_f)`, log_file, commands)
    return joinpath(work_dir, "b0_brain_mask.nii.gz")
end


"""
    correct_eddy(dwi, bval, bvec, mask, n_volumes, acquisition, params, fsl, work_dir, log_file, commands)

Correct eddy-current distortion and head motion with FSL eddy. Returns the
paths of the corrected image and rotated b-vectors inside `work_dir`.
"""
function correct_eddy(dwi, bval, bvec, mask, n_volumes, acquisition, params, fsl, work_dir, log_file, commands)
    # One acquisition (one line in acqparams), so every volume indexes line 1.
    acqparams = joinpath(work_dir, "acqparams.txt")
    write(acqparams, join((PE_VECTORS[acquisition.pe_direction]..., acquisition.readout_time), " ") * "\n")
    index = joinpath(work_dir, "index.txt")
    write(index, join(fill("1", n_volumes), " ") * "\n")

    # --initrand seeds eddy's otherwise random voxel selection. With one thread
    # that makes reruns bit-for-bit identical; with more, results differ in the
    # last digits from run to run.
    eddy_base = joinpath(work_dir, "eddy")
    run_logged(`$(fsl.eddy) diffusion --imain=$dwi --mask=$mask --acqp=$acqparams --index=$index
                --bvecs=$bvec --bvals=$bval --out=$eddy_base
                --initrand=$(params.seed) --nthr=$(params.threads)`, log_file, commands)

    return (dwi = eddy_base * ".nii.gz", bvec = eddy_base * ".eddy_rotated_bvecs")
end


"""
    preprocessing_is_current(record_file, basis, files) -> Bool

Whether an earlier preprocessing result can be reused: its output `files` all
exist and the record written alongside them lists the same `basis` (input
checksums, parameters and software versions that determine the result).
"""
function preprocessing_is_current(record_file, basis, files)
    all(isfile, files) && isfile(record_file) || return false
    record = JSON.parsefile(record_file)
    expected = JSON.parse(JSON.json(basis))    # same types as the parsed record
    return all(haskey(record, key) && record[key] == value for (key, value) in expected)
end


# ----------------------------------------------------------------------------
# Stage 2: tensor fit
# ----------------------------------------------------------------------------

"""
    fit_dti(dwi, bval, bvec, mask, work_dir, log_file, commands) -> Vector{String}

Fit the diffusion tensor with FSL dtifit. Returns the paths of the maps it
wrote (dti_FA, dti_MD, ...) inside `work_dir`.
"""
function fit_dti(dwi, bval, bvec, mask, work_dir, log_file, commands)
    dti_base = joinpath(work_dir, "dti")
    run_logged(`dtifit --data=$dwi --mask=$mask --bvecs=$bvec --bvals=$bval --out=$dti_base`,
               log_file, commands)

    maps = [joinpath(work_dir, name) for name in sort(readdir(work_dir)) if occursin(r"^dti_\w+\.nii\.gz$", name)]
    isempty(maps) && error("dtifit finished but wrote no maps to $work_dir")
    return maps
end


# ----------------------------------------------------------------------------
# One DWI run, start to finish
# ----------------------------------------------------------------------------

"""
    process_run(dwi_file, bids_dir, output_dir, params, fsl)

Process one DWI image: brain mask, eddy correction (run, reused from an earlier
run, or skipped), then the tensor fit. Writes BIDS-derivative outputs plus a
provenance record.
"""
function process_run(dwi_file, bids_dir, output_dir, params, fsl)
    prefix = replace(basename(dwi_file), r"_dwi\.nii(\.gz)?$" => "")
    source_base = joinpath(dirname(dwi_file), prefix * "_dwi")
    bval_file, bvec_file, sidecar = source_base .* (".bval", ".bvec", ".json")
    @info "Processing $prefix"

    n_volumes = parse(Int, strip(readchomp(`fslval $dwi_file dim4`)))
    bvals = read_gradients(bval_file, bvec_file, n_volumes, params.b0_threshold)
    @info "$n_volumes volumes, $(count(<=(params.b0_threshold), bvals)) b0"
    inputs = [(file = relpath(file, bids_dir), sha256 = sha256_file(file))
              for file in (dwi_file, bval_file, bvec_file, sidecar) if isfile(file)]

    out_dir = joinpath(output_dir, relpath(dirname(dwi_file), bids_dir))
    work_dir = joinpath(output_dir, "work", prefix)
    mkpath(out_dir)
    mkpath(work_dir)
    log_file = joinpath(work_dir, "commands.log")
    open(io -> println(io, "\n# $PIPELINE_NAME $PIPELINE_VERSION, started $(now(UTC)) UTC"), log_file, "a")
    commands = String[]

    # Results leave the work directory under BIDS-derivative names.
    out_base = joinpath(out_dir, prefix)
    outputs = String[]
    publish(move, source, destination) = (move(source, destination; force = true); push!(outputs, destination))
    timestamp() = Dates.format(now(UTC), dateformat"yyyy-mm-ddTHH:MM:SS")

    @info "Stage 1/2: preprocessing"
    mask = out_base * "_desc-brain_mask.nii.gz"
    publish(cp, make_brain_mask(dwi_file, bvals, params, work_dir, log_file, commands), mask)

    preproc_dwi = out_base * "_desc-preproc_dwi.nii.gz"
    preproc_bvec = out_base * "_desc-preproc_dwi.bvec"
    preproc_bval = out_base * "_desc-preproc_dwi.bval"
    preproc_record = out_base * "_desc-preproc_dwi.json"

    if params.skip_preprocessing
        @info "Eddy correction skipped (--skip-preprocessing); the tensor is fitted to the uncorrected data"
        preprocessing = "skipped"
        fit_dwi, fit_bvec = dwi_file, bvec_file
    else
        acquisition = acquisition_parameters(sidecar, params.pe_direction, params.readout_time)
        @info "Phase encoding $(acquisition.pe_direction), readout $(acquisition.readout_time) s"

        # Everything that determines eddy's output. The thread count is left
        # out: it is a resource setting, recorded below but not compared.
        basis = (
            pipeline_version = PIPELINE_VERSION,
            fsl_version = fsl.version,
            inputs = inputs,
            b0_threshold = params.b0_threshold,
            bet_fractional_intensity = params.bet_f,
            eddy_seed = params.seed,
            phase_encoding_direction = acquisition.pe_direction,
            total_readout_time = acquisition.readout_time,
        )

        if preprocessing_is_current(preproc_record, basis, (preproc_dwi, preproc_bvec, preproc_bval))
            @info "Eddy correction already done with the same inputs and settings; reusing $(basename(preproc_dwi))"
            preprocessing = "reused"
        else
            isfile(preproc_record) &&
                @info "Existing preprocessed data does not match the current inputs or settings; running eddy again"
            @info "Running eddy-current and motion correction (the slow step)"
            corrected = correct_eddy(dwi_file, bval_file, bvec_file, mask, n_volumes, acquisition, params, fsl,
                                     work_dir, log_file, commands)
            publish(mv, corrected.dwi, preproc_dwi)
            publish(cp, corrected.bvec, preproc_bvec)
            publish(cp, bval_file, preproc_bval)

            # Written last, so an interrupted run never leaves a record that looks reusable.
            record = (; basis...,
                phase_encoding_direction_source = acquisition.pe_direction_source,
                total_readout_time_source = acquisition.readout_time_source,
                eddy_threads = params.threads,
                eddy_executable = fsl.eddy,
                timestamp_utc = timestamp(),
                commands = copy(commands),
            )
            write(preproc_record, JSON.json(record; pretty = true) * "\n")
            push!(outputs, preproc_record)
            preprocessing = "run"
        end
        fit_dwi, fit_bvec = preproc_dwi, preproc_bvec
    end

    @info "Stage 2/2: diffusion tensor fit"
    for map in fit_dti(fit_dwi, bval_file, fit_bvec, mask, work_dir, log_file, commands)
        parameter = lowercase(match(r"^dti_(\w+)\.nii\.gz$", basename(map)).captures[1])
        publish(mv, map, out_base * "_model-tensor_param-$(parameter)_dwimap.nii.gz")
    end

    provenance = (
        pipeline = (name = PIPELINE_NAME, version = PIPELINE_VERSION),
        timestamp_utc = timestamp(),
        inputs = inputs,
        preprocessing = (
            status = preprocessing,
            record = preprocessing == "skipped" ? nothing : relpath(preproc_record, output_dir),
        ),
        parameters = (
            b0_threshold = params.b0_threshold,
            bet_fractional_intensity = params.bet_f,
        ),
        software = (
            julia = string(VERSION),
            ArgParse = string(pkgversion(ArgParse)),
            JSON = string(pkgversion(JSON)),
            fsl = fsl.version,
            platform = Sys.MACHINE,
        ),
        commands = commands,
        outputs = [relpath(file, output_dir) for file in outputs],
    )
    write(out_base * "_provenance.json", JSON.json(provenance; pretty = true) * "\n")

    @info "Finished $prefix: wrote $(length(outputs)) files to $out_dir"
    return nothing
end


"""
    write_dataset_description(output_dir, fsl)

Write the `dataset_description.json` that BIDS requires for a derivatives dataset.
"""
function write_dataset_description(output_dir, fsl)
    description = (
        Name = "$PIPELINE_NAME derivatives",
        BIDSVersion = "1.9.0",
        DatasetType = "derivative",
        GeneratedBy = [(
            Name = PIPELINE_NAME,
            Version = PIPELINE_VERSION,
            Description = "Eddy-current and motion correction (FSL eddy) followed by a diffusion tensor fit (FSL dtifit)",
        ), (
            Name = "FSL",
            Version = fsl.version,
        )],
    )
    write(joinpath(output_dir, "dataset_description.json"), JSON.json(description; pretty = true) * "\n")
    return nothing
end


# ----------------------------------------------------------------------------
# File ownership
# ----------------------------------------------------------------------------

"""
    match_output_owner(output_dir)

When running as root, switch to the user and group that own the output location,
so the results belong to them and not to root. Docker starts containers as root
unless told otherwise, which is the case this is for; it does the same job as
`docker run --user "\$(id -u):\$(id -g)"`.

The owner is taken from `output_dir`, or from its nearest existing parent if it
has not been created yet. Nothing happens when the pipeline is not running as
root or when that location belongs to root's user and group.
"""
function match_output_owner(output_dir)
    ccall(:geteuid, Cuint, ()) == 0 || return
    existing = output_dir
    while !ispath(existing)
        existing = dirname(existing)
    end
    owner = stat(existing)
    owner.uid == 0 && owner.gid == 0 && return

    # Order matters: the groups can only be changed while still root.
    switched = ccall(:setgroups, Cint, (Csize_t, Ptr{Cvoid}), 0, C_NULL) == 0 &&
               ccall(:setgid, Cint, (Cuint,), owner.gid) == 0 &&
               ccall(:setuid, Cint, (Cuint,), owner.uid) == 0
    if switched
        @info "Started as root; now running as user:group $(owner.uid):$(owner.gid), the owner of $existing"
    else
        @warn "Started as root and could not switch to the owner of $existing; results will belong to root"
    end
    return
end


# ----------------------------------------------------------------------------
# Command line
# ----------------------------------------------------------------------------

"""
    container_help() -> String

Text added to the end of the help message when the pipeline runs inside its
container: how to mount a dataset and a results folder. Empty otherwise.
"""
function container_help()
    image = get(ENV, IMAGE_VARIABLE, "")
    data = get(ENV, BIDS_DIR_VARIABLE, "")
    out = get(ENV, OUTPUT_DIR_VARIABLE, "")
    any(isempty, (image, data, out)) && return ""
    return """
        running in the container:
          The container cannot see your files until you mount them. Mount your
          BIDS dataset at $data and a folder for the results at $out:

              docker run --rm \\
                  -v /path/to/bids:$data:ro \\
                  -v /path/to/derivatives:$out \\
                  $image --subject 01

          Without a folder at $out, results go into the dataset itself, under
          derivatives/$PIPELINE_NAME; mount the dataset without ":ro" then.
        """
end


function parse_arguments(args)
    default_bids_dir = get(ENV, BIDS_DIR_VARIABLE, nothing)
    default_output_dir = get(ENV, OUTPUT_DIR_VARIABLE, nothing)
    derivatives = "<bids-dir>/derivatives/$PIPELINE_NAME"
    bids_dir_help = default_bids_dir === nothing ?
        "path to the BIDS dataset (required unless $BIDS_DIR_VARIABLE is set)" :
        "path to the BIDS dataset"
    output_dir_help = default_output_dir === nothing ?
        "derivatives directory (default: $derivatives)" :
        "derivatives directory (default: $default_output_dir if it exists, otherwise $derivatives)"

    settings = ArgParseSettings(
        prog = "pipeline.jl",
        description = "Eddy-current correction and DTI fit for BIDS diffusion MRI data (FSL eddy + dtifit).",
        epilog = container_help(),
        preformatted_epilog = true,
        version = PIPELINE_VERSION,
        add_version = true,
    )
    @add_arg_table! settings begin
        "--bids-dir"
            help = bids_dir_help
            default = default_bids_dir
        "--subject"
            help = "subject to process, with or without the sub- prefix; numbers match whatever their zero padding (1 finds sub-01)"
        "--all"
            help = "process every subject in the dataset"
            action = :store_true
        "--session"
            help = "session(s) to process, with or without the ses- prefix, e.g. --session 1 2; numbers match whatever their zero padding (default: all)"
            nargs = '+'
        "--output-dir"
            help = output_dir_help
        "--skip-preprocessing"
            help = "do not run eddy; fit the tensor to the uncorrected data"
            action = :store_true
        "--pe-direction"
            help = "phase-encoding direction (i, i-, j, j-, k, k-); overrides the JSON sidecar"
        "--readout-time"
            help = "total readout time in seconds; overrides the JSON sidecar"
            arg_type = Float64
        "--b0-threshold"
            help = "volumes with a b-value at or below this are treated as b0"
            arg_type = Float64
            default = 50.0
        "--bet-f"
            help = "bet fractional intensity threshold for the b0 brain mask (0-1, smaller = larger mask)"
            arg_type = Float64
            default = 0.3
        "--seed"
            help = "random seed passed to eddy (--initrand); must be positive"
            arg_type = Int
            default = 42
        "--threads"
            help = "number of CPU threads for eddy, or \"auto\" for every CPU available to this process; more is faster, but only 1 gives bit-for-bit identical reruns"
            default = "1"
    end
    return parse_args(args, settings)
end


function main(args)
    options = parse_arguments(args)

    if (options["subject"] === nothing) == !options["all"]
        @error "Specify exactly one of --subject or --all"
        return 2
    end
    if options["seed"] < 1
        @error "--seed must be positive"
        return 2
    end
    if !(0 < options["bet-f"] < 1)
        @error "--bet-f must be between 0 and 1"
        return 2
    end

    # "auto" counts the CPUs this process may use, which respects the limits set
    # by a job scheduler or by Docker (--cpus, --cpuset-cpus); it is the same
    # count Julia uses for `julia --threads auto`.
    threads = options["threads"] == "auto" ? Int(ccall(:jl_effective_threads, Int32, ())) :
              tryparse(Int, options["threads"])
    if threads === nothing || threads < 1
        @error "--threads must be a positive whole number or \"auto\""
        return 2
    end

    # nothing = every session (and data that is not in a session folder)
    sessions = isempty(options["session"]) || options["session"] == ["all"] ? nothing :
               unique(replace(ses, r"^ses-" => "") for ses in options["session"])
    if sessions !== nothing && "all" in sessions
        @error "--session takes either \"all\" or a list of sessions, not both"
        return 2
    end

    if options["bids-dir"] === nothing
        @error "Specify --bids-dir (or set $BIDS_DIR_VARIABLE)"
        return 2
    end
    bids_dir = abspath(options["bids-dir"])
    if !isdir(bids_dir)
        @error "BIDS directory not found: $bids_dir"
        return 2
    end
    if isempty(readdir(bids_dir))
        @error "BIDS directory is empty: $bids_dir (in the container, mount the dataset there)"
        return 2
    end
    isfile(joinpath(bids_dir, "dataset_description.json")) ||
        @warn "No dataset_description.json in $bids_dir; this may not be a valid BIDS dataset."

    # --output-dir, else the directory named by the environment variable if it
    # exists (in the container: /out, when something is mounted there), else
    # the dataset's own derivatives folder.
    preset_output_dir = get(ENV, OUTPUT_DIR_VARIABLE, "")
    output_dir = abspath(
        options["output-dir"] !== nothing ? options["output-dir"] :
        isdir(preset_output_dir) ? preset_output_dir :
        joinpath(bids_dir, "derivatives", PIPELINE_NAME))
    match_output_owner(output_dir)
    params = (
        skip_preprocessing = options["skip-preprocessing"],
        pe_direction = options["pe-direction"],
        readout_time = options["readout-time"],
        b0_threshold = options["b0-threshold"],
        bet_f = options["bet-f"],
        seed = options["seed"],
        threads = threads,
    )

    fsl = try
        setup_fsl()
    catch err
        @error sprint(showerror, err)
        return 2
    end

    subjects = get_subjects(bids_dir)
    if isempty(subjects)
        @error "No sub-* directories found in $bids_dir"
        return 2
    end
    if !options["all"]
        requested = replace(options["subject"], r"^sub-" => "")
        subject = try
            match_label(requested, subjects)
        catch err
            @error "--subject " * sprint(showerror, err)
            return 2
        end
        if subject === nothing
            shown = join(first(subjects, 10), ", ") * (length(subjects) > 10 ? ", ..." : "")
            @error "Subject $requested not found in $bids_dir (available: $shown)"
            return 2
        end
        subjects = [subject]
    end

    @info "$PIPELINE_NAME $PIPELINE_VERSION | FSL $(fsl.version) | Julia $VERSION"
    @info "Input: $bids_dir"
    @info "Output: $output_dir"
    @info "Subjects ($(length(subjects))): $(join(subjects, ", "))"
    @info "Sessions: $(sessions === nothing ? "all" : join(sessions, ", "))"
    params.skip_preprocessing ||
        @info "Eddy threads: $threads$(options["threads"] == "auto" ? " (auto)" : "")"

    try
        mkpath(output_dir)
        write_dataset_description(output_dir, fsl)
    catch err
        @error "Cannot write to the output directory $output_dir: $(sprint(showerror, err))"
        return 2
    end

    failed = String[]
    for subject in subjects
        try
            for dwi_file in find_dwi_runs(bids_dir, subject, sessions)
                process_run(dwi_file, bids_dir, output_dir, params, fsl)
            end
        catch err
            @error "Failed to process sub-$subject" exception = (err, catch_backtrace())
            push!(failed, subject)
        end
    end

    if !isempty(failed)
        @error "$(length(failed)) of $(length(subjects)) subject(s) failed: $(join(failed, ", "))"
        return 1
    end
    @info "All processing complete."
    return 0
end


if abspath(PROGRAM_FILE) == @__FILE__
    exit(main(ARGS))
end
