"""Ask a model one question from Python (llama-cpp-python), on the GPU of virtgpu-container."""

import pathlib

import llama_cpp
from huggingface_hub import hf_hub_download

# llama-cpp-python does not load ggml's backends, and without one nothing computes. Load the ones
# next to libllama (the CPU); ggml then adds the one that GGML_BACKEND_PATH names, which is the
# GPU backend that the VM gives to every container. The function is looked up through libllama,
# so that it is the libggml that libllama uses: the package holds more than one copy of it.
libllama = llama_cpp.llama_cpp._lib
backends = pathlib.Path(llama_cpp.__file__).parent / "lib"
libllama.ggml_backend_load_all_from_path(str(backends).encode())

model = hf_hub_download("ggml-org/gemma-3-4b-it-GGUF", "gemma-3-4b-it-Q4_K_M.gguf")
llm = llama_cpp.Llama(model_path=model, n_gpu_layers=-1, verbose=False)

question = "Why is the sky blue? Answer in two sentences."
print(f"> {question}")
reply = llm.create_chat_completion(messages=[{"role": "user", "content": question}])
print(reply["choices"][0]["message"]["content"])
