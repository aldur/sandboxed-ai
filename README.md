# Sandbox local inference on macOS

[sandbox.sh](./sandbox.sh) runs [llama.cpp][0], [MLX][1], and [Splash][4] under macOS
`sandbox-exec`.
To use Pi, see [Run Pi offline](#run-pi-offline).

See [this background article][2] for the sandbox design and Qwen3.5 tests.

## Start a server

Run `nix shell github:aldur/sandboxed-ai` to put `sandboxed-ai` on your PATH.
From this checkout, use `nix develop` for llama.cpp, `nix develop .#mlx-lm` for
MLX text models, or `nix develop .#mlx-vlm` for MLX text and vision models. Use
`nix develop .#e2e` for all engines and test tools.

### `llama.cpp`

```bash
# Install llama.cpp, or use `nix develop`
brew install llama.cpp

# Sandbox it and run it
./sandbox.sh llama-server --model unsloth/Qwen3.6-35B-A3B-MTP-GGUF:UD-Q8_K_XL

# Binds to localhost:8080
# Additional arguments go to `llama-server`
# --mmproj automatically handles the download of multimodal projector

# Draft models (`-hfd`/`--model-draft`) and chat template files use the
# same spec grammar:
./sandbox.sh llama-server \
  -hf ggml-org/Qwen3.8-27B-GGUF:Q4_K_M \
  -hfd ggml-org/Qwen3.8-27B-GGUF:Q4_0 \
  --jinja --chat-template-file froggeric/Qwen-Fixed-Chat-Templates:chat_template.jinja
```

The launcher downloads models, draft models and chat templates with `curl` in a
separate sandbox. It verifies the checksums and gives the server read-only
access to the files. Use `--socket` for local inference without a TCP listener.

### `mlx-lm`

The MLX server provides an OpenAI-compatible API.

```bash
# Install mlx_lm or use `nix develop .#mlx-lm`
brew install mlx-lm

# Sandbox it and run it
./sandbox.sh mlx-server --model mlx-community/Qwen3-8B-4bit

# Vision models are automatically detected and served with `mlx_vlm.server`.
# Use `nix develop .#mlx-vlm` to include vision support.
```

### Splash

Use an M3 or later with macOS 26.4 or later. Add `--enable-ane` to let Splash
use the Neural Engine for long prompts on supported dense models.

```bash
nix develop .#splash
sandboxed-ai splash --socket --enable-ane --model unsloth/Qwen3.8-27B-GGUF:UD-Q4_K_M
```

Splash selects the DFlash2 draft from the target metadata. Use
`--draft-model` to override the selection. For a fully offline start, use
`--model FILE.gguf` or `--model DIR` with `--draft-model DIR`.

## Time Machine

Downloaded models, server caches, and temporary files can take substantial
backup space. After running a server once, exclude these directories from Time
Machine:

```bash
state_dir="${XDG_STATE_HOME:-$HOME/.local/state}/sandboxed-ai"
tmutil addexclusion \
  "${SANDBOXED_AI_MODELS:-$state_dir/models}" \
  "$state_dir/cache" \
  "$state_dir/tmp"
```

These paths default to `~/.local/state/sandboxed-ai/{models,cache,tmp}` and
honor `XDG_STATE_HOME` and `SANDBOXED_AI_MODELS`. Logs remain eligible for
backup.

## Logs

Use `--log` to save stdout and stderr while still displaying them:

```bash
./sandbox.sh --log llama-server --model /path/to/model.gguf
```

## Sockets

Use `--socket` with `llama-server`, `mlx-server`, or `splash` to serve on a
private UNIX socket:

```bash
./sandbox.sh --log llama-server --socket --model /path/to/model.gguf
curl --unix-socket ~/.local/state/sandboxed-ai/sockets/llama-server.sock http://localhost/health
```

Use `--host /path/to/custom.sock` for a custom socket location.

## Run Pi offline

Start a server with `--socket` as shown in [Sockets](#sockets).
Leave it running and follow the [offline Pi instructions in aldur/dotfiles][3]
in a second terminal. For Splash, change the host socket name in the volume
mount to `splash.sock`. Keep the container path unchanged.

## Usage

```bash
Usage: sandbox.sh [--log] <command> [options]

Logging (before the command):
  --log                 Save stdout/stderr under $STATE_DIR/logs and keep
                        displaying output.

Commands:
  llama-server  Start the llama-server (sandboxed)
  llama-bench   Run llama-bench (sandboxed, no network)
  mlx-server    Start mlx_lm.server (sandboxed)
  splash        Start Splash (sandboxed)

llama-server options:
  --model SPEC          Local path, HF file (org/repo:file.gguf), or
                        HF quant (org/repo:Q4_K_M). Omit the part after ':'
                        to list available GGUF files. llama-server's
                        -hf/-hfr/--hf-repo are accepted as aliases.
  --model-draft SPEC    Draft model for speculative decoding, same spec
                        grammar (aliases: -md, -hfd, -hfrd, --hf-repo-draft).
  --chat-template-file SPEC
                        Chat template: local path or HF file
                        (org/repo:file.jinja). Omit the part after ':' to
                        list the repo's .jinja files. Pair with --jinja.
  --mmproj SPEC         Multimodal projector for vision models, same spec
                        grammar. Quant labels match only mmproj-*.gguf files.
  --socket              Use a private socket at $STATE_DIR/sockets/llama-server.sock.
  --host ADDR           TCP address to bind (default 127.0.0.1), or a
                        UNIX domain socket when ADDR ends in .sock.
  --port PORT           TCP port to bind (default 8080).
  All other flags are passed through to llama-server.

llama-bench options:
  --model SPEC          Same spec grammar as llama-server (llama-bench's
                        own -m and the -hf aliases also work). The spec
                        resolves and downloads host-side; the bench then
                        runs with no network at all.
  All other flags are passed through to llama-bench (-p, -n, -b, -ub,
  -ngl, -fa, -ctk, -ctv, ...).

mlx-server options:
  --model SPEC          Local model directory or HF repo of an MLX model
                        (e.g. mlx-community/Qwen3-8B-4bit). Vision models
                        (config.json with a vision tower) are served with
                        mlx_vlm.server, text models with mlx_lm.server.
  --socket              Use a private socket at $STATE_DIR/sockets/mlx-server.sock.
  --host ADDR           TCP address to bind (default 127.0.0.1), or a
                        UNIX domain socket when ADDR ends in .sock.
  --port PORT           TCP port to bind (default 8080).
  All other flags are passed through to the server.

splash options:
  --model SPEC          GGUF file, HF repo:QUANT, MLX directory, or MLX repo.
  --draft-model SPEC    Local DFlash2 directory or HF repo (default from metadata).
  --mmproj SPEC         Local GGUF projector or HF repo:file.
  --socket              Use a private socket at $STATE_DIR/sockets/splash.sock.
  --host ADDR           TCP address (default 127.0.0.1) or path ending in .sock.
  --port PORT           TCP port (default 8080).
  --enable-ane          Let Splash use the Neural Engine for dense prefill.
  Other options go to splash serve.

Environment:
  XDG_STATE_HOME     Parent of the per-user dir holding models, caches and
                     each tool's home (default: ~/.local/state)
  SANDBOXED_AI_MODELS
                     Model directory, for weights on another volume
                     (default: $XDG_STATE_HOME/sandboxed-ai/models)
  SANDBOXED_AI_PROG  Program name shown in this help (set by the Nix wrapper)
  MODEL              Model spec (overridden by --model)
  MMPROJ             Projector spec (overridden by --mmproj)
  LLAMA_SERVER, LLAMA_BENCH, MLX_SERVER, MLX_VLM_SERVER, SPLASH, CURL
                     Explicit binary paths (fallback: PATH lookup)
  NIX_SSL_CERT_FILE  CA bundle granted read-only to the mlx sandbox
```

[0]: https://github.com/ggml-org/llama.cpp
[1]: https://github.com/ml-explore/mlx-lm
[2]: https://aldur.blog/articles/2026/03/12/sandboxing-local-models-on-macos
[3]: https://github.com/aldur/dotfiles/blob/master/base_hosts/pi-container/README.md#offline-inference-on-macos
[4]: https://github.com/incoai/splash/releases/tag/1.8.2
