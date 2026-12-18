FROM docker.io/pytorch/pytorch:2.7.1-cuda12.6-cudnn9-runtime
RUN apt-get update && apt-get install -y --no-install-recommends git ffmpeg curl build-essential ca-certificates && rm -rf /var/lib/apt/lists/*
RUN curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal --default-toolchain 1.92.0
ENV PATH="/root/.cargo/bin:$PATH"
WORKDIR /opt/ltx
RUN git init && git remote add origin https://github.com/Lightricks/LTX-Video.git && git fetch --depth 1 origin 50f0aef1297574a4b29acbdb874e3a363a6d5f2e && git checkout FETCH_HEAD
RUN pip install --no-cache-dir '.[inference]' 'diffusers==0.33.1' 'transformers==4.51.3' 'huggingface-hub==0.30.2' 'numpy<2' pyyaml
ENV HF_HOME=/models
RUN huggingface-cli download Lightricks/LTX-Video ltxv-13b-0.9.8-distilled.safetensors ltxv-spatial-upscaler-0.9.8.safetensors
RUN huggingface-cli download PixArt-alpha/PixArt-XL-2-1024-MS --include 'text_encoder/*' 'tokenizer/*'
RUN sed -i 's/prompt_enhancement_words_threshold: 120/prompt_enhancement_words_threshold: 0/' configs/ltxv-13b-0.9.8-distilled.yaml
ENV HF_HUB_OFFLINE=1
ENV TRANSFORMERS_OFFLINE=1
WORKDIR /service
COPY Cargo.toml Cargo.lock ./
COPY src ./src
RUN cargo build --release
COPY prompt.md ./prompt.md
RUN mkdir -p /service/jobs
CMD ["/service/target/release/camera-loopify"]
