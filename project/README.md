# Diffusion MRI pipeline: eddy correction + DTI fit

A reproducible pipeline for diffusion-weighted images in a
[BIDS](https://bids.neuroimaging.io) dataset. It runs two stages with
[FSL](https://fsl.fmrib.ox.ac.uk):

1. **Preprocessing** – brain mask from the first b0 (`bet`), then eddy-current
   and motion correction (`eddy`), which also rotates the b-vectors.
2. **Processing** – diffusion tensor fit (`dtifit`) on the corrected data,
   giving FA, MD, eigenvalue and eigenvector maps.

The pipeline is one Julia script, [pipeline.jl](pipeline.jl), that calls the FSL
tools and records what it ran. A [Dockerfile](Dockerfile) packages the script
with fixed versions of Julia, the Julia packages and FSL; an
[Apptainer definition](Apptainer.def) does the same for clusters, where Docker
is usually not available.

## Run with Docker

Build the image from this folder:

```bash
docker build -t dwi-pipeline:0.3.0 -t dwi-pipeline:latest .
```

This gives the image two tags. `dwi-pipeline:0.3.0` names this exact version;
`dwi-pipeline:latest` lets you leave the tag off (`docker run --rm dwi-pipeline`)
and moves to whatever you build next. Use the version tag in anything you
record or share.

The commands below leave the tag off, so they run `dwi-pipeline:latest`.

With no arguments the container prints the pipeline's help (note that `docker run --rm` exists to make sure the container is removed when it exits):

```bash
docker run --rm dwi-pipeline
```

To process a subject, mount the BIDS dataset at `/data` and a folder for the
results at `/out`. The pipeline looks in those two places, so no path options
are needed:

```bash
docker run --rm \
    -v /path/to/bids:/data:ro \
    -v /path/to/derivatives:/out \
    dwi-pipeline --subject 01
```

- Results get the user and group of the results folder, not root. The container
  starts as root, as Docker containers do, and the pipeline switches to the
  folder's user and group before writing anything. `docker run --user` is not needed,
  but still works.
- `:ro` mounts the dataset read-only, so the pipeline cannot change it.
- Use `--all` in place of `--subject 01` to process every subject.
- Every session is processed unless you name some, e.g. `--session 01 02`.
- Subject and session numbers match whatever their zero padding: `--subject 1`
  finds `sub-01`.
- Add `--threads auto` to run eddy on every CPU the container may use. This is
  faster, but reruns are then no longer bit-for-bit identical (see
  [Reproducibility](#reproducibility)).
- `--bids-dir` and `--output-dir` still work if you mount the folders elsewhere.
- If nothing is mounted at `/out`, results go into the dataset itself, under
  `derivatives/dwi_pipeline`. Mount the dataset without `:ro` in that case, like below.

```bash
docker run --rm -v /path/to/bids:/data dwi-pipeline --subject 01
```

The image is about 2.4 GB. To build for an Intel/AMD (x86-64) machine from an
Apple Silicon Mac, add `--platform linux/amd64` to the build command.

## Run with Apptainer

On a cluster, build the image from this folder with
[Apptainer.def](Apptainer.def). It installs the same software as the Dockerfile
and needs no Docker:

```bash
apptainer build dwi-pipeline_0.3.0.sif Apptainer.def
```

The result is one file, about 500 MB, that you can copy anywhere. With no
arguments it prints the pipeline's help:

```bash
apptainer run dwi-pipeline_0.3.0.sif
```

To process a subject, bind the BIDS dataset at `/data` and a folder for the
results at `/out`:

```bash
apptainer run --cleanenv \
    --bind /path/to/bids:/data:ro \
    --bind /path/to/derivatives:/out \
    dwi-pipeline_0.3.0.sif --subject 01
```

- The pipeline options are the same as with Docker, and so is the rule for
  `/out`: with nothing bound there, results go into the dataset under
  `derivatives/dwi_pipeline`.
- `--cleanenv` keeps settings from your cluster session, such as a loaded FSL
  module, out of the container.
- Apptainer runs the container as you, so results belong to you.
- Folders the container can already see, such as your home folder, can be given
  directly with `--bids-dir` and `--output-dir` instead of binding them.
- On systems that still call it Singularity, replace `apptainer` with
  `singularity`.

## Run without a container

Requirements:

- Julia 1.13.4
- FSL 6.0.6 or newer (developed with 6.0.7.22), with `FSLDIR` set

```bash
# Once: install the exact package versions recorded in Manifest.toml
julia --project=. -e 'using Pkg; Pkg.instantiate()'

julia --project=. pipeline.jl --bids-dir /path/to/bids --subject 01
```

## Input

Sessions are optional. The JSON sidecar is optional but recommended (see
[Acquisition parameters](#acquisition-parameters)).

```
dataset/
├── dataset_description.json
└── sub-01/
    └── dwi/
        ├── sub-01_dwi.nii.gz
        ├── sub-01_dwi.bval
        ├── sub-01_dwi.bvec
        └── sub-01_dwi.json
```

## Output

Written as BIDS derivatives to `--output-dir` (default
`<bids-dir>/derivatives/dwi_pipeline`):

| File in `sub-01/dwi/` | Contents |
| --- | --- |
| `sub-01_desc-preproc_dwi.nii.gz`, `.bval`, `.bvec` | Corrected data and rotated b-vectors |
| `sub-01_desc-preproc_dwi.json` | How the corrected data was made: input checksums, settings, versions, commands |
| `sub-01_desc-brain_mask.nii.gz` | Brain mask |
| `sub-01_model-tensor_param-<name>_dwimap.nii.gz` | Tensor maps: `fa`, `md`, `mo`, `s0`, `l1`–`l3`, `v1`–`v3`, `tensor` |
| `sub-01_provenance.json` | Record of the latest run |

`work/sub-01/` holds intermediate files, eddy's quality-control text files and
`commands.log`, the exact commands that were run with their output.

## Options

| Option | Default | Meaning |
| --- | --- | --- |
| `--bids-dir` | required; `/data` in the container | Path to the BIDS dataset |
| `--subject` | | Subject to process, with or without the `sub-` prefix and zero padding |
| `--all` | | Process every subject |
| `--session` | all | Sessions to process, with or without the `ses-` prefix and zero padding, e.g. `--session 1 2` |
| `--output-dir` | `<bids-dir>/derivatives/dwi_pipeline`; `/out` in the container if mounted | Where to write results |
| `--pe-direction` | from sidecar | Phase-encoding direction: `i`, `i-`, `j`, `j-`, `k` or `k-` |
| `--readout-time` | from sidecar | Total readout time in seconds |
| `--b0-threshold` | 50 | Volumes with a b-value at or below this count as b0 |
| `--bet-f` | 0.3 | `bet` fractional intensity threshold (smaller gives a larger mask) |
| `--seed` | 42 | Random seed passed to eddy |
| `--threads` | 1 | CPU threads for eddy: a number, or `auto` for every CPU available |

Subject and session numbers match whatever their zero padding, so `1`, `01` and
`001` all find `sub-01`. An exact match wins; if a number fits several labels
and none exactly (both `sub-1` and `sub-01` exist and you ask for `001`), the
pipeline stops and asks you to be exact. Labels that are not numbers must match
exactly.

If a subject lacks a session you named, that subject is reported as failed and
the others are still processed.

`--threads auto` counts the CPUs the pipeline is allowed to use, so it respects
limits set by a job scheduler or by Docker (`--cpus`, `--cpuset-cpus`).

The container's defaults come from two environment variables set in the
Dockerfile, `DWI_PIPELINE_BIDS_DIR=/data` and `DWI_PIPELINE_OUTPUT_DIR=/out`.
Outside the container you can set them yourself to avoid repeating the paths.
The output variable is used only if the directory it names exists.

The exit code is 0 on success, 1 if any subject failed and 2 for a bad argument,
an unwritable output folder or a missing FSL installation.

## When eddy runs again

Eddy is the slow step. A 32-volume, 2 mm dataset took about 13 minutes with 12
threads on an Apple Silicon Mac. A rerun therefore reuses the corrected data when
the output folder already holds it and `*_desc-preproc_dwi.json` shows it was
made from the same input files (by checksum), the same settings and the same FSL
and pipeline versions. Anything else runs eddy again.

- To force a rerun, delete `*_desc-preproc_dwi.json`.
- The brain mask is always remade; it takes seconds.

## Acquisition parameters

Eddy needs the phase-encoding direction and total readout time. The pipeline
reads `PhaseEncodingDirection` and `TotalReadoutTime` from the DWI's JSON
sidecar; `--pe-direction` and `--readout-time` override them. If neither source
has them, it falls back to `j` and 0.05 s and logs a warning.

Without a fieldmap the sign and the readout time have little effect, but the
phase-encoding **axis** must be right. Check the warning if you see it.

## Reproducibility

What is fixed:

- **Julia packages** – [Manifest.toml](Manifest.toml) records the exact version
  of every package, including indirect ones.
- **FSL** – the Dockerfile and the Apptainer definition install four FSL
  packages at fixed versions (`fsl-avwutils` 2209.6, `fsl-bet2` 2111.9,
  `fsl-eddy` 2602.0, `fsl-fdt` 2603.0).
- **Julia** – both images are built on `julia:1.13.4-bookworm`.
- **Eddy's random seed** – `--seed`, 42 by default.

What to expect, measured on a small test dataset (22 volumes of the Stanford
HARDI data, downsampled to 4 mm):

- **Same machine or same image, 1 thread:** reruns are bit-for-bit identical.
- **More than 1 thread:** eddy is faster but not exactly repeatable. Two runs
  differed by about 0.001 in signal (mean signal about 200) and by up to 0.001
  in FA. This includes `--threads auto` on any machine with more than one CPU.
  The thread count is recorded in `*_desc-preproc_dwi.json`.
- **Docker image versus Apptainer image, 1 thread:** bit-for-bit identical on
  the same machine.
- **Container versus FSL installed on macOS:** results are close but not
  identical. FA differed by 0.002 on average inside the brain mask; the masks
  were identical. Use the container when results must match across machines.

## Software

- FSL – Jenkinson et al., *NeuroImage* 62:782–790 (2012). FSL is licensed for
  non-commercial use, and that applies to the image as well.
- `eddy` – Andersson & Sotiropoulos, *NeuroImage* 125:1063–1078 (2016).
- `bet` – Smith, *Human Brain Mapping* 17:143–155 (2002).

## Author

Tom Stone – BIOS 278, Fall 2026. Pipeline version 0.3.0.

Built with Claude Code