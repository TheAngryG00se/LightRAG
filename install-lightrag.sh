#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'EOF'
Usage: install-lightrag.sh [--repo-path DIR] [--start-only]

Install and start LightRAG and Ollama on Linux x86_64 without sudo.
The first run downloads the runtimes, dependencies and two Ollama models.
Use --start-only to start an existing installation without downloading anything.
EOF
}

die() {
    printf 'Error: %s\n' "$*" >&2
    exit 1
}

repo_path=''
start_only=false
while (($#)); do
    case "$1" in
        --repo-path)
            (($# >= 2)) && [[ -n "$2" ]] || die '--repo-path requires a directory.'
            repo_path=$2
            shift 2
            ;;
        --start-only)
            start_only=true
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *) die "Unknown option: $1. See --help." ;;
    esac
done

[[ $(uname -s) == Linux && $(uname -m) == x86_64 ]] || die 'This installer requires Linux x86_64.'
if [[ -z "$repo_path" ]]; then
    repo_path=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
    if [[ ! -f "$repo_path/uv.lock" ]]; then
        repo_path="$repo_path/LightRAG"
    fi
fi
repo=$(cd -- "$repo_path" && pwd -P) || die "Repository directory not found: $repo_path"
for file in pyproject.toml uv.lock lightrag_webui/bun.lock lightrag/api/lightrag_server.py; do
    [[ -f "$repo/$file" ]] || die "Missing $file. Pass the clone directory with --repo-path."
done

for tool in curl flock nohup; do
    command -v "$tool" >/dev/null || die "Required command not found: $tool"
done

runtime="$repo/data/.lightrag-runtime"
uv_version=0.13.13
bun_version=1.4.5
ollama_version=0.40.21
uv="$runtime/uv-$uv_version/uv-x86_64-unknown-linux-gnu/uv"
bun="$runtime/bun-$bun_version/bun-linux-x64-baseline/bun"
ollama="$runtime/ollama-$ollama_version/bin/ollama"
python="$repo/.venv/bin/python"
server="$repo/.venv/bin/lightrag-server"
env_file="$repo/.env"
ollama_host=127.0.0.1:11434
ollama_url="http://$ollama_host"
lightrag_url=http://127.0.0.1:9621

verify_sha256() {
    printf '%s  %s\n' "$1" "$2" | sha256sum --check --status
}

install_archive() (
    local directory=$1 executable=$2 url=$3 sha256=$4
    local destination="$runtime/$directory" archive="$runtime/$directory-${url##*/}"
    if [[ -x "$executable" ]]; then
        return
    fi
    [[ ! -e "$destination" ]] || die "Incomplete runtime directory: $destination"

    if [[ ! -f "$archive" ]] || ! verify_sha256 "$sha256" "$archive"; then
        local partial="$archive.part" status
        local -a download=(--fail --location --retry 2 --connect-timeout 20 --proto '=https')
        if [[ ! -f "$partial" ]] || ! verify_sha256 "$sha256" "$partial"; then
            printf 'Downloading %s...\n' "$directory"
            curl "${download[@]}" --continue-at - --output "$partial" "$url" || {
                status=$?
                case "$status" in
                    33|36) curl "${download[@]}" --output "$partial" "$url" ;;
                    *) return "$status" ;;
                esac
            }
            if ! verify_sha256 "$sha256" "$partial"; then
                rm -f -- "$partial"
                die "SHA-256 mismatch for $directory."
            fi
        fi
        mv -f -- "$partial" "$archive"
    fi

    local staging
    staging=$(mktemp -d -- "$runtime/$directory.XXXXXX")
    trap 'rm -rf -- "$staging"' EXIT
    case "$archive" in
        *.zip) unzip -q "$archive" -d "$staging" ;;
        *.tar.gz) tar -xzf "$archive" -C "$staging" ;;
        *.tar.zst) tar --zstd -xf "$archive" -C "$staging" ;;
    esac
    [[ -x "$staging/${executable#"$destination/"}" ]] || die "Executable missing from $directory."
    mv -T -- "$staging" "$destination"
)

local_json() {
    curl --noproxy '*' --fail --silent --max-time 3 "$1"
}

json_field() {
    "$python" -c 'import json, sys; print(json.load(sys.stdin).get(sys.argv[1]) or "")' "$1"
}

start_local_service() {
    local name=$1 directory=$2 probe=$3 field=$4
    shift 4
    local state log="$runtime/$name.log" pid attempt
    if state=$(local_json "$probe" | json_field "$field" 2>/dev/null) && [[ -n "$state" ]]; then
        printf '%s\n' "$state"
        return
    fi

    (
        exec 9>&-
        cd -- "$directory"
        exec nohup "$@"
    ) </dev/null >>"$log" 2>&1 &
    pid=$!
    for ((attempt = 0; attempt < 60; attempt++)); do
        kill -0 "$pid" 2>/dev/null || break
        if state=$(local_json "$probe" | json_field "$field" 2>/dev/null) && [[ -n "$state" ]]; then
            printf '%s\n' "$state"
            return
        fi
        sleep 1
    done
    # A slow process can still become ready and be reused by the next run.
    die "$name did not start. See $log."
}

model_digest() {
    local_json "$ollama_url/api/tags" | "$python" -c '
import json
import sys

models = json.load(sys.stdin)["models"]
match = next((model for model in models if model["name"] == sys.argv[1]), {})
print(match.get("digest", ""))
' "$1"
}

ensure_model() {
    local name=$1 expected=$2 digest
    digest=$(model_digest "$name") || die "Could not read the Ollama model list."
    if [[ -z "$digest" && "$start_only" == false ]]; then
        printf 'Downloading model %s...\n' "$name"
        OLLAMA_HOST="$ollama_host" "$ollama" pull "$name"
        digest=$(model_digest "$name") || die "Could not read the Ollama model list."
    fi
    [[ "$digest" == "$expected" ]] || die "Expected model digest unavailable for $name. Check with '$ollama list'."
}

if [[ "$start_only" == true && ! -d "$runtime" ]]; then
    die 'Run the installer without --start-only first.'
fi
mkdir -p -- "$runtime"
exec 9>"$runtime/install.lock"
flock -n 9 || die 'Another installer is already running for this checkout.'

if [[ "$start_only" == false ]]; then
    for tool in sha256sum tar gzip unzip zstd; do
        command -v "$tool" >/dev/null || die "Required command not found: $tool"
    done

    install_archive "uv-$uv_version" "$uv" \
        "https://github.com/astral-sh/uv/releases/download/$uv_version/uv-x86_64-unknown-linux-gnu.tar.gz" \
        f5721ccf97321af0b405ca7d615a830a332848e3dfb293bcd93e95c829ab37a9
    install_archive "bun-$bun_version" "$bun" \
        "https://github.com/oven-sh/bun/releases/download/bun-v$bun_version/bun-linux-x64-baseline.zip" \
        dcb23a18a1c2fff12d57bcef696dbbb42eb67fde29f43816ecb595459a24c463
    install_archive "ollama-$ollama_version" "$ollama" \
        "https://github.com/ollama/ollama/releases/download/v$ollama_version/ollama-linux-amd64.tar.zst" \
        cd138f8e33433ad7d5c227859e7dc04f6333e69fb1ad1729da5d972602064d7b

    (
        cd -- "$repo"
        export UV_CACHE_DIR="$runtime/uv-cache" UV_PYTHON_INSTALL_DIR="$runtime/python"
        export UV_PROJECT_ENVIRONMENT="$repo/.venv" UV_LINK_MODE=copy
        printf 'Installing Python dependencies from uv.lock...\n'
        "$uv" sync --locked --inexact --extra api --python 3.12.16
        sdk_wheel='https://files.pythonhosted.org/packages/07/8a/5566abb4bd6c283be2c1bf10f9d2a82cca1634bb4a98461f7abef0b4e5b6/ollama-0.6.5-py3-none-any.whl#sha256=0f728db8cfe36eb84e7b0cecdc320033dd6a9ccd4444fd0fdb82fd06c07fca8c'
        "$uv" pip install --no-deps --python "$python" "ollama @ $sdk_wheel"
        TIKTOKEN_CACHE_DIR="$runtime/tiktoken" "$python" -c \
            "import tiktoken; tiktoken.get_encoding('o200k_base'); tiktoken.get_encoding('cl100k_base')"
    )

    (
        cd -- "$repo/lightrag_webui"
        export BUN_INSTALL_CACHE_DIR="$runtime/bun-cache"
        printf 'Installing and building the WebUI from bun.lock...\n'
        "$bun" install --frozen-lockfile
        "$bun" --bun run build
    )

    if [[ ! -e "$env_file" ]]; then
        (set -o noclobber; cat >"$env_file") <<'EOF'
HOST=127.0.0.1
PORT=9621
WORKERS=1
INPUT_DIR=./data/inputs
WORKING_DIR=./data/rag_storage
TIKTOKEN_CACHE_DIR=./data/.lightrag-runtime/tiktoken

LLM_BINDING=ollama
LLM_BINDING_HOST=http://127.0.0.1:11434
LLM_MODEL=qwen3:4b-instruct-2507-q4_K_M
OLLAMA_LLM_NUM_CTX=8192
MAX_ASYNC_LLM=1
MAX_PARALLEL_INSERT=1
SUMMARY_LANGUAGE=Russian

EMBEDDING_BINDING=ollama
EMBEDDING_BINDING_HOST=http://127.0.0.1:11434
EMBEDDING_MODEL=bge-m3
EMBEDDING_DIM=1024
EMBEDDING_FUNC_MAX_ASYNC=1
EMBEDDING_BATCH_NUM=8

MAX_ENTITY_TOKENS=2000
MAX_RELATION_TOKENS=2500
MAX_TOTAL_TOKENS=6000
RERANK_BINDING=null
EOF
    else
        printf 'Using existing configuration: %s\n' "$env_file"
    fi
fi

for executable in "$python" "$ollama" "$server"; do
    [[ -x "$executable" ]] || die "Executable missing: $executable. Run without --start-only."
done
for file in "$env_file" "$repo/lightrag/api/webui/index.html" "$repo/lightrag/api/webui/workspace.html"; do
    [[ -f "$file" ]] || die "Installation file missing: $file. Run without --start-only."
done

ollama_running=$(start_local_service ollama "$runtime" "$ollama_url/api/version" version \
    env OLLAMA_HOST="$ollama_host" OLLAMA_MODELS="$runtime/models" OLLAMA_NO_CLOUD=1 \
    OLLAMA_NUM_PARALLEL=1 "$ollama" serve)
if [[ "$ollama_running" != "$ollama_version" ]]; then
    printf 'Using Ollama %s already running on port 11434.\n' "$ollama_running"
fi
ensure_model qwen3:4b-instruct-2507-q4_K_M 0edcdef34593eac1aa2be9c7d06c432dcf81945adca5eca2f27662c18f168ba0
ensure_model bge-m3:latest 7907646426070047a77226ac3e684fbbe8410524f7b4a74d02837e43f2146bab

health=$(start_local_service lightrag "$repo" "$lightrag_url/health" status \
    env PYTHONUTF8=1 "$server" --host 127.0.0.1 --port 9621)
[[ "$health" == healthy ]] || die "LightRAG reported health status '$health'. See $runtime/lightrag.log."
working_dir=$(local_json "$lightrag_url/health" | json_field working_directory)
if [[ -n "$working_dir" && "$working_dir" != "$repo/data/rag_storage" ]]; then
    printf 'The service on port 9621 reports this storage path: %s\n' "$working_dir"
fi
printf 'LightRAG WebUI: %s/webui/\n' "$lightrag_url"
