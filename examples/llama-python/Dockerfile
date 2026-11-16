FROM python:3.13-slim

# libdrm2 is what the GPU backend needs from the image; the rest is to compile llama.cpp
RUN apt-get update \
    && apt-get install -y --no-install-recommends build-essential cmake libdrm2 \
    && rm -rf /var/lib/apt/lists/*

RUN python -m venv /opt/venv
ENV PATH=/opt/venv/bin:$PATH

# llama-cpp-python compiles the llama.cpp that it vendors. GGML_BACKEND_DL makes it load backends
# at run time, which is how the GPU backend from the VM gets in. The version is pinned because
# that llama.cpp has to fit this release of virtgpu-container (examples/README.md).
RUN CMAKE_ARGS="-DGGML_BACKEND_DL=ON -DGGML_NATIVE=OFF" \
    pip install --no-cache-dir llama-cpp-python==0.3.37 huggingface_hub

COPY main.py /main.py
CMD ["python", "/main.py"]
