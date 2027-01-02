# Sandbox local inference on macOS

[sandbox.sh](./sandbox.sh) runs [llama.cpp][0], [MLX][1], and [Splash][4] under
macOS `sandbox-exec`. To use Pi, see [Run Pi offline](#run-pi-offline).

See [this background article][2] for the sandbox design and Qwen3.5 tests.

## Installation

- **Homebrew:** macOS ships bash 3.2, so install bash 5 first (`brew install bash`),
  then install whichever engine you want below and run `./sandbox.sh`.
- **Nix:** run `nix shell github:aldur/sandboxed-ai` to put `sandboxed-ai` (with
  all engines) on your `PATH`, or from this checkout use `nix develop`
  (`llama.cpp`), `.#mlx-lm`, `.#mlx-vlm`, `.#splash`, or `.#e2e`.

## Start a server

### `llama.cpp`

```bash
brew install llama.cpp
./sandbox.sh llama-server --model unsloth/Qwen3.6-35B-A3B-MTP-GGUF:UD-Q8_K_XL

# Draft models (`-hfd`/`--model-draft`), projectors (`--mmproj`), and chat
# templates use the same spec grammar:
./sandbox.sh llama-server \
  -hf ggml-org/Qwen3.8-27B-GGUF:Q4_K_M \
  -hfd ggml-org/Qwen3.8-27B-GGUF:Q4_0 \
  --jinja --chat-template-file froggeric/Qwen-Fixed-Chat-Templates:chat_template.jinja
```

The launcher downloads models, draft models, and chat templates with `curl` in a
separate sandbox, verifies checksums, and grants the server read-only access.

### `mlx-lm`

```bash
brew install mlx-lm
./sandbox.sh mlx-server --model mlx-community/Qwen3-8B-4bit
```

`--socket` and vision models (`mlx_vlm.server`, detected automatically from
`config.json`) require the Nix builds (`nix develop .#mlx-lm` / `.#mlx-vlm`).

### Splash

Requires an M3 or later with macOS 26.4 or later. Add `--enable-ane` to let
Splash use the Neural Engine for long prompts on supported dense models.

```bash
brew install incoai/tap/splash
./sandbox.sh splash --socket --enable-ane --model unsloth/Qwen3.8-27B-GGUF:UD-Q4_K_M
```

Splash selects the DFlash2 draft from the target metadata (override with
`--draft-model`). For a fully offline start, pass `--model FILE.gguf` (first
shard for split GGUFs) or `--model MLX_DIR` together with `--draft-model DIR`.

## Time Machine

Downloaded models, server caches, and temporary files can take substantial
backup space. After running a server once, exclude them from Time Machine:

```bash
state_dir="${XDG_STATE_HOME:-$HOME/.local/state}/sandboxed-ai"
tmutil addexclusion \
  "${SANDBOXED_AI_MODELS:-$state_dir/models}" \
  "$state_dir/cache" \
  "$state_dir/tmp"
```

Logs remain eligible for backup.

## Logs

Use `--log` before the command to save stdout and stderr while displaying them:

```bash
./sandbox.sh --log llama-server --model /path/to/model.gguf
```

## Sockets

Use `--socket` with `llama-server`, `splash`, or Nix `mlx-server` to serve on a
private UNIX socket (or `--host /path/to/custom.sock` for a custom path):

```bash
./sandbox.sh --log llama-server --socket --model /path/to/model.gguf
curl --unix-socket ~/.local/state/sandboxed-ai/sockets/llama-server.sock http://localhost/health
```

## Run Pi offline

Start a server with `--socket` as shown in [Sockets](#sockets), leave it
running, and follow the [offline Pi instructions in aldur/dotfiles][3] in a
second terminal. For Splash, change the host socket name in the volume mount to
`splash.sock` and keep the container path unchanged.

## Usage

Run `./sandbox.sh --help` (or `sandboxed-ai --help`) for all subcommands,
options, and environment variables.

[0]: https://github.com/ggml-org/llama.cpp
[1]: https://github.com/ml-explore/mlx-lm
[2]: https://aldur.blog/articles/2026/03/12/sandboxing-local-models-on-macos
[3]: https://github.com/aldur/dotfiles/blob/master/base_hosts/pi-container/README.md#offline-inference-on-macos
[4]: https://github.com/incoai/splash/releases
