# llama.cpp with Enigma LABZ's patch for Qwen3.8 27B on the RX 7900 XTX (github.com/jarojarojaro-jaro/enigma-labz,
# qwen3.8-27b, MIT): ROCm, RDNA3 kernels, 4-bit KV, faster MTP drafting. The patch applies to exactly this revision.
# enigma-27b-server sets the environment of enigma's run.sh, except PM4 replay: upstream warns that it can hang the
# card in other settings, and it only adds a few percent, so it stays off.
{ lib
, stdenv
, fetchFromGitHub
, cmake
, makeWrapper
, ninja
, openssl
, pkg-config
, rocmPackages
}:
let
	enigma = fetchFromGitHub {
		owner = "canavan-a"; repo = "enigma-labz";
		rev = "47157df063cefbcf152e859c418a754554bb5711";
		hash = "sha256-XsgRWk5LzHLXLC7lUq3uTgg/cHqC39znOXn0cie6g1E=";
	};
	env = {
		GGML_HIP_K047 = 1; GGML_HIP_K012 = 1; GGML_HIP_FA_D256_VAR = 211;
		GGML_HIP_PM4 = 0; HSA_USE_SVM = 0;
		LLAMA_SPEC_LOOKUP = 3; LLAMA_SPEC_LOOKUP_W = 16; LLAMA_SPEC_COUPLED = 1; LLAMA_GPU_VERIFY = 1;
		LLAMA_SERVER_CACHE_SHARE_MIN = 1024; LLAMA_SERVER_CACHE_EVICT = "cost"; LLAMA_SERVER_CACHE_THIN = 4;
		LLAMA_SERVER_CACHE_PREFIX = 2; LLAMA_SERVER_CACHE_HUGE = 1; LLAMA_CKPT_VRAM = 2; LLAMA_SERVER_YIELD_FAST = 2;
		LLAMA_SERVER_SAFE_SPECIAL = 1; LLAMA_SERVER_SAFE_TOOLS = 1; LLAMA_SERVER_REASONING_CONTROL = 0;
		LLAMA_TOKENIZE_PAR = 8; LLAMA_CHAT_NATIVE = 1; LLAMA_CHAT_LATE_SYSTEM = 1;
	};
in
stdenv.mkDerivation {
	pname = "llama-cpp-enigma-qwen38";
	version = "0-unstable-2026-12-22";
	src = fetchFromGitHub {
		owner = "ggml-org"; repo = "llama.cpp";
		rev = "e60eff95fda7b6e46bf402a8e9f1e86d88ab29c8";
		hash = "sha256-QDhzlbJWV7AzG2pchjvVwotobqBIXUvYbMfaeUFQ+rA=";
	};
	patches = [ "${enigma}/qwen3.8-27b/engine.patch" ];
	nativeBuildInputs = [ cmake makeWrapper ninja pkg-config ];
	buildInputs = [ openssl ] ++ (with rocmPackages; [ clr hipblas rocblas ]);
	cmakeFlags = [
		(lib.cmakeFeature "CMAKE_HIP_COMPILER" "${rocmPackages.clr.hipClangPath}/clang++")
		(lib.cmakeFeature "GPU_TARGETS" "gfx1100")
		(lib.cmakeBool "GGML_HIP" true)
		(lib.cmakeBool "GGML_HIP_GRAPHS" true)
		(lib.cmakeBool "GGML_HIP_NO_VMM" true)
		(lib.cmakeBool "GGML_NATIVE" false)
		(lib.cmakeBool "GGML_AVX2" true)
		(lib.cmakeBool "GGML_FMA" true)
		(lib.cmakeBool "GGML_F16C" true)
		(lib.cmakeBool "GGML_BMI2" true)
		(lib.cmakeBool "LLAMA_BUILD_TESTS" false)
		(lib.cmakeBool "LLAMA_BUILD_EXAMPLES" false)
		(lib.cmakeBool "LLAMA_BUILD_UI" false)
	];
	ninjaFlags = [ "llama-server" ];
	installPhase = ''
		runHook preInstall
		mkdir -p $out/lib $out/bin $out/share
		find bin -name 'lib*.so*' -exec cp -P {} $out/lib/ \;
		install -Dm755 bin/llama-server $out/libexec/llama-server
		cp ${enigma}/qwen3.8-27b/draft-vocab.txt $out/share/
		makeWrapper $out/libexec/llama-server $out/bin/enigma-27b-server \
			${lib.concatStringsSep " " (lib.mapAttrsToList (k: v: "--set ${k} ${toString v}") env)} \
			--add-flags "--spec-type draft-mtp --spec-draft-n-max 4 --spec-draft-vocab $out/share/draft-vocab.txt --spec-draft-vocab-n 65536 --spec-draft-head-type iq4_xs --spec-mtp-type iq4_xs"
		runHook postInstall
	'';
	preFixup = ''
		patchelf --set-rpath "$out/lib:${lib.makeLibraryPath ([ openssl stdenv.cc.cc.lib ] ++ (with rocmPackages; [ clr hipblas rocblas rocm-runtime ]))}" $out/libexec/llama-server $out/lib/lib*.so
	'';
	# every library resolves (no GPU needed)
	doInstallCheck = true;
	installCheckPhase = "! ldd $out/libexec/llama-server $out/lib/lib*.so | grep 'not found'";
	meta = {
		description = "llama.cpp with Enigma LABZ's Qwen3.8 27B patch for the RX 7900 XTX";
		homepage = "https://github.com/jarojarojaro-jaro/enigma-labz";
		license = lib.licenses.mit;
		platforms = [ "x86_64-linux" ];
	};
}
