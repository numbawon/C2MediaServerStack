# ComfyUI, node-graph image generation, built here because upstream ships no
# image. Debian (glibc) on purpose: the NVIDIA reservation only injects the
# driver libraries into glibc images, see docker-compose.ai.yml.
#
# Torch comes from the cu126 wheel index. The host driver is newer than that
# and CUDA is backward compatible, and cu126 still carries kernels for the
# Turing card (sm_75) this runs on.
FROM python:3.12-slim-bookworm

# Pinned to a release tag, not master: a graph that worked keeps working, and
# a bump is a deliberate edit here.
ARG COMFYUI_VERSION=v0.43.2

RUN apt-get update \
    && apt-get install -y --no-install-recommends git libgl1 libglib2.0-0 \
    && rm -rf /var/lib/apt/lists/*

RUN git clone --depth 1 --branch "${COMFYUI_VERSION}" \
      https://github.com/comfyanonymous/ComfyUI /opt/comfyui \
    && pip install --no-cache-dir torch torchvision torchaudio \
      --index-url https://download.pytorch.org/whl/cu126 \
    && pip install --no-cache-dir -r /opt/comfyui/requirements.txt

# Triton, which PyTorch uses for some GPU kernels, compiles a small helper at
# first use and fails with "Failed to find C compiler" without gcc. Added as
# its own layer so the slow torch install above stays cached.
RUN apt-get update \
    && apt-get install -y --no-install-recommends gcc libc6-dev \
    && rm -rf /var/lib/apt/lists/*

# Same uid as everything else that writes under COMMON_APPDATA.
ARG PUID=1000
ARG PGID=1000
RUN groupadd -g "${PGID}" comfy && useradd -u "${PUID}" -g "${PGID}" -m comfy
USER comfy
WORKDIR /opt/comfyui

# --base-directory keeps models, input, output and user settings together in
# one bind mount, so the checkout itself stays disposable.
ENTRYPOINT ["python", "main.py", "--listen", "0.0.0.0", "--port", "8188", "--base-directory", "/data"]
