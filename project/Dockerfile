# Container for the BIDS diffusion pipeline (pipeline.jl): FSL eddy + dtifit, driven by Julia.
#
# Build (from this directory). In this example, the image gets two tags: 
# 0.2.0 names this exact version, and latest lets the commands below 
# leave the tag off:
#     docker build -t dwi-pipeline:0.2.0 -t dwi-pipeline:latest .
#
# Run. With no arguments the container prints the pipeline's help:
#     docker run --rm dwi-pipeline
#
# Process a subject. Mount the BIDS dataset at /data and a folder for results at
# /out; the pipeline looks in those two places, so no path options are needed.
# Results get the user and group of the results folder, not root (see below):
#     docker run --rm \
#         -v /path/to/bids:/data:ro -v /path/to/derivatives:/out \
#         dwi-pipeline --subject 01
#
# If nothing is mounted at /out, results go into the dataset itself, under
# derivatives/dwi_pipeline; the dataset must then be mounted writable (no :ro).
#
# For an x86-64 cluster, build on Apple Silicon with:  --platform linux/amd64

# ---------------------------------------------------------------------------
# Stage 1: the four FSL packages the pipeline uses, at the versions it was
# developed with (the same as in a desktop FSL 6.0.7.22). A full FSL install is
# several times larger and not needed.
# ---------------------------------------------------------------------------
FROM mambaorg/micromamba:2.8.1-debian12-slim AS fsl

# This base image defaults to an unprivileged user that cannot write to /opt.
USER root
RUN micromamba create --yes --prefix /opt/fsl \
        --channel https://fsl.fmrib.ox.ac.uk/fsldownloads/fslconda/public/ \
        --channel conda-forge \
        fsl-avwutils=2209.6 \
        fsl-bet2=2111.9 \
        fsl-eddy=2602.0 \
        fsl-fdt=2603.0 \
    && micromamba clean --all --yes

# ---------------------------------------------------------------------------
# Stage 2: Julia, the pinned Julia packages, and the pipeline script.
# ---------------------------------------------------------------------------
FROM julia:1.13.4-bookworm

LABEL org.opencontainers.image.title="dwi-pipeline" \
      org.opencontainers.image.version="0.2.0" \
      org.opencontainers.image.description="Eddy-current correction (FSL eddy) and DTI fit (FSL dtifit) for BIDS diffusion MRI data" \
      org.opencontainers.image.authors="Tom Stone"

COPY --from=fsl /opt/fsl /opt/fsl

# The trailing colon in JULIA_DEPOT_PATH keeps Julia's built-in depots on the path.
# The DWI_PIPELINE_* variables are the pipeline's defaults for --bids-dir and
# --output-dir. /out is deliberately not created in the image: it exists only
# when the user mounts a folder there, which is how the pipeline knows to use it.
# DWI_PIPELINE_IMAGE tells the pipeline it is in this container, so its help
# message ends with how to mount data; the value is the image name shown there.
ENV FSLDIR=/opt/fsl \
    FSLOUTPUTTYPE=NIFTI_GZ \
    PATH=/opt/fsl/bin:$PATH \
    JULIA_PROJECT=/opt/pipeline \
    JULIA_DEPOT_PATH=/opt/julia-depot: \
    DWI_PIPELINE_BIDS_DIR=/data \
    DWI_PIPELINE_OUTPUT_DIR=/out \
    DWI_PIPELINE_IMAGE=dwi-pipeline

WORKDIR /opt/pipeline

# Manifest.toml fixes the exact version of every Julia package, including indirect 
# ones, so every build installs the same set.
#
# LD_LIBRARY_PATH applies to this one command only. It is needed when an x86-64
# image is built under emulation on Apple Silicon, where Julia's bundled zstd
# otherwise loads Debian's older libzstd and the package download fails.
COPY Project.toml Manifest.toml ./
RUN LD_LIBRARY_PATH=/usr/local/julia/lib/julia julia -e 'using Pkg; Pkg.instantiate(); Pkg.precompile()' \
    && chmod -R a+rX /opt/julia-depot /opt/pipeline

COPY pipeline.jl ./

WORKDIR /data

# The container starts as root, Docker's default, and the pipeline then switches
# to the user and group that own the output folder (match_output_owner in pipeline.jl), so
# results are not left owned by root. This cannot be a USER line here, because
# that user is only known once a folder is mounted. `docker run --user` still
# works and skips the switch.
ENTRYPOINT ["julia", "/opt/pipeline/pipeline.jl"]
CMD ["--help"]
