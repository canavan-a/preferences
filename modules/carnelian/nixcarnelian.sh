# The nixcarnelian CLI. carnelian.nix puts CATALOG, TERMINAL and PY in front of it.

die() { echo "nixcarnelian: $*" >&2; exit 1; }

field() { jq -r --arg k "$1" ".[\$k].$2" "$CATALOG"; }

hf_token() {
	# precedence: env -> 'nixllm login' file -> huggingface-cli login file
	local f
	if [ -n "${HF_TOKEN:-}" ]; then printf '%s' "$HF_TOKEN"; return; fi
	for f in "${XDG_CONFIG_HOME:-$HOME/.config}/nixllm/token" "$HOME/.cache/huggingface/token"; do
		if [ -s "$f" ]; then cat "$f"; return; fi
	done
}

file_size() { stat -c %s "$1" 2>/dev/null || echo 0; }

download() {
	local dir name repo rev path size sha out tok auth=()
	dir="$(field "$1" dir)"
	mkdir -p "$dir"
	tok="$(hf_token)"
	if [ -n "$tok" ]; then auth=(-H "Authorization: Bearer $tok"); fi
	while IFS=$'\t' read -r name repo rev path size sha; do
		out="$dir/$name"
		if [ "$(file_size "$out")" = "$size" ]; then
			echo "nixcarnelian: have $name"
			continue
		fi
		if [ -e "$out" ]; then
			die "$out is there with another size than the pinned release's ($size bytes): move it away, then pull again"
		fi
		echo "nixcarnelian: downloading $repo/$path"
		if [ "$(file_size "$out.part")" != "$size" ]; then
			curl -fL --progress-bar -C - "${auth[@]}" -o "$out.part" "https://huggingface.co/$repo/resolve/$rev/$path"
		fi
		echo "nixcarnelian: checking $name"
		if ! echo "$sha  $out.part" | sha256sum --check --status; then
			rm -f "$out.part"
			die "$name: wrong SHA-256, deleted it - pull again"
		fi
		mv "$out.part" "$out"
	done < <(jq -r --arg k "$1" '.[$k].files[] | [.name, .repo, .rev, .path, .size, .sha256] | @tsv' "$CATALOG")
}

# Convert the downloaded files to what the engine reads. The marker is written last, so a stopped run starts over.
prepare() {
	local pack ready dir first
	pack="$(field "$1" pack)"
	ready="$(field "$1" ready)"
	dir="$(field "$1" dir)"
	first="$dir/$(field "$1" 'files[0].name')"
	if [ -e "$ready" ]; then
		echo "nixcarnelian: $1 is ready"
		return
	fi
	rm -rf "$pack"
	mkdir -p "$pack"
	case "$(field "$1" family)" in
		qwen4)
			# docs/AGENT_SETUP.md, "Prepare & Pack Runtime Files"
			echo "nixcarnelian: 1/4 the 40-layer trunk (~20 GB)"
			"$PY" "$TERMINAL/tools/qwen4_split_gguf.py" --gguf "$first" --out "$pack/trunk40.gguf"
			echo "nixcarnelian: 2/4 the dense pack and tokenizer"
			"$PY" "$TERMINAL/tools/iq_pack.py" --gguf "$pack/trunk40.gguf" --compat-bf16 --out "$pack/pack"
			echo "nixcarnelian: 3/4 the expert profile"
			"$PY" "$TERMINAL/tools/qwen4_neutral_profile.py" "$pack/expert-profile-40x256.bin"
			echo "nixcarnelian: 4/4 the MTP draft layer"
			"$PY" "$TERMINAL/tools/qwen4_mtp_rt.py" --gguf "$first" --out "$pack/mtp-rt" --experts native
			;;
		nemochonk|nemochonk-gsq)
			echo "nixcarnelian: the tokenizer"
			"$PY" -c 'import sys; sys.path.insert(0, sys.argv[1]); import nemochonk_tokenizer as t; t.convert_tekken(sys.argv[2], sys.argv[3])' \
				"$TERMINAL/tools" "$dir/$(field "$1" 'files[-1].name')" "$pack/tokenizer"
			;;
		*) die "$1: unknown family" ;;
	esac
	touch "$ready"
	echo "nixcarnelian: $1 is ready"
}

usage() {
	cat <<'EOF'
nixcarnelian - models for nixllm ui's Carnelian profiles (RX 7900 XTX engines)

  nixcarnelian list            the models, and which are ready
  nixcarnelian pull <model>    download (resumes), check and convert a model
  nixcarnelian repack <model>  convert it again from the downloaded files

Start them from 'nixllm ui'. Logs: journalctl -u nixcard-carnelian-a (or -b)
EOF
}

umask 022
cmd="${1:-help}"
case "$cmd" in
	list)
		while IFS=$'\t' read -r k about ready; do
			if [ -e "$ready" ]; then s=ready; else s="not ready"; fi
			printf '%-22s %-10s %s\n' "$k" "$s" "$about"
		done < <(jq -r 'to_entries[] | [.key, .value.about, .value.ready] | @tsv' "$CATALOG")
		;;
	pull|repack)
		[ "$#" -eq 2 ] || die "usage: nixcarnelian $cmd <model>"
		jq -e --arg k "$2" 'has($k)' "$CATALOG" >/dev/null || die "unknown model '$2' - see 'nixcarnelian list'"
		if [ "$cmd" = repack ]; then rm -f "$(field "$2" ready)"; fi
		download "$2"
		prepare "$2"
		;;
	help|-h|--help) usage ;;
	*) usage >&2; exit 1 ;;
esac
