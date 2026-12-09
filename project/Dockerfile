# Container for the BIDS diffusion pipeline (pipeline.jl): FSL eddy + dtifit, driven by Julia.
#
# Build (from this directory):
#     docker build -t dwi-pipeline:0.1.0 .
#
# Run. With no arguments the container prints the pipeline's help:
#     docker run --rm dwi-pipeline:0.1.0
#
# Process a subject. Mount the BIDS dataset read-only and a folder for results;
# --user makes the results belong to you rather than to root:
#     docker run --rm --user "$(id -u):$(id -g)" \
#         -v /path/to/bids:/data:ro -v /path/to/derivatives:/out \
#         dwi-pipeline:0.1.0 --bids-dir /data --output-dir /out --subject 01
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
      org.opencontainers.image.version="0.1.0" \
      org.opencontainers.image.description="Eddy-current correction (FSL eddy) and DTI fit (FSL dtifit) for BIDS diffusion MRI data" \
      org.opencontainers.image.authors="Tom Stone"

COPY --from=fsl /opt/fsl /opt/fsl

# The trailing colon in JULIA_DEPOT_PATH keeps Julia's built-in depots on the path.
ENV FSLDIR=/opt/fsl \
    FSLOUTPUTTYPE=NIFTI_GZ \
    PATH=/opt/fsl/bin:$PATH \
    JULIA_PROJECT=/opt/pipeline \
    JULIA_DEPOT_PATH=/opt/julia-depot:

WORKDIR /opt/pipeline

# Packages first, so editing the script does not reinstall them. Project.toml
# fixes the exact versions of the packages the script uses (its [compat]
# section); Julia writes the full resolved set to /opt/pipeline/Manifest.toml.
#
# LD_LIBRARY_PATH applies to this one command only. It is needed when an x86-64
# image is built under emulation on Apple Silicon, where Julia's bundled zstd
# otherwise loads Debian's older libzstd and the package download fails.
COPY Project.toml ./
RUN LD_LIBRARY_PATH=/usr/local/julia/lib/julia julia -e 'using Pkg; Pkg.instantiate(); Pkg.precompile()' \
    && chmod -R a+rX /opt/julia-depot /opt/pipeline

COPY pipeline.jl ./

WORKDIR /data

ENTRYPOINT ["julia", "/opt/pipeline/pipeline.jl"]
CMD ["--help"]
