# Carnelian (github.com/android-imdad/Carnelian): a Strata fork tuned for the RX 7900 XTX (gfx1100). Separate from
# strata/package.nix (upstream Strata, Qwen3.8-Flash-Next) on purpose: Carnelian compiles the model's shape into the
# engine, so its Qwen4 engine runs only Qwen4-35B-A3B, and NemoChonk has an engine of its own. Two builds, one server.
{ lib
, stdenv
, fetchFromGitHub
, cmake
, ninja
, python3
, rocmPackages
, gpuTargets ? [ "gfx1100" ]
}:
let
	version = "2026.12.8";

	# Our fork, so the source stays available if upstream goes away. Don't move rev without reading the diff first:
	# syncing the fork alone changes nothing here.
	src = fetchFromGitHub {
		owner = "canavan-a";
		repo = "Carnelian";
		rev = "cce8420b6f6ab870015f2dd0eb2ef209a9657900";   # tag v2026.12.8
		hash = "sha256-V04SYt88NuUTM2QijPc6DDoOQ5vh4ACog2B7SGMdo/I=";
	};

	# Server + pack tools (terminal/requirements.txt, versions from nixpkgs not its pins).
	python = python3.withPackages (ps: with ps; [
		numpy jinja2 regex pyyaml tqdm requests pillow psutil zstandard
	]);

	archs = lib.concatStringsSep ";" gpuTargets;
	common = {
		inherit version src;
		nativeBuildInputs = [ cmake ninja python3 ];
		buildInputs = with rocmPackages; [ clr hipblas rocblas hipblaslt ];
	};
	hipFlags = [
		(lib.cmakeFeature "CMAKE_BUILD_TYPE" "Release")
		(lib.cmakeFeature "CMAKE_HIP_COMPILER" "${rocmPackages.clr.hipClangPath}/clang++")
	];

	# docs/AGENT_SETUP.md's "q4_lite" build, plus STRATA_PORTABLE (AVX2 instead of the build host's -march=native;
	# the 3955WX has no AVX-512, so nothing is lost on wrx). ggml is vendored: no downloads.
	engineQwen4 = stdenv.mkDerivation (common // {
		pname = "carnelian-engine-qwen4";
		cmakeDir = "../engine";
		cmakeFlags = hipFlags ++ [
			(lib.cmakeFeature "STRATA_GEOMETRY" "q4_lite")
			(lib.cmakeBool "STRATA_ENABLE_HIP" true)
			(lib.cmakeBool "STRATA_ENABLE_CUDA" false)
			(lib.cmakeBool "STRATA_PORTABLE" true)
			(lib.cmakeBool "STRATA_BUILD_TESTS" false)
			(lib.cmakeFeature "CMAKE_HIP_ARCHITECTURES" archs)
		];
		# two flags in one value: cmakeFlags would split it at the space
		preConfigure = ''
			cmakeFlagsArray+=("-DCMAKE_HIP_FLAGS=-DSTRATA_HIP_EXP_LAYOUTS -DSTRATA_HIP_MMVQ_IL")
		'';
		ninjaFlags = [ "strata" ];
		installPhase = ''
			runHook preInstall
			install -Dm755 strata $out/libexec/carnelian/strata-qwen4
			runHook postInstall
		'';
	});

	# Upstream builds two NemoChonk programs. "strata-nemochonk" reads Strata's own .strata packs only; the one
	# built here, strata-nemochonk-pr, is the one its launcher uses for ordinary GGUFs.
	engineNemochonk = stdenv.mkDerivation (common // {
		pname = "carnelian-engine-nemochonk";
		cmakeDir = "../engine/src/nemochonk/hip";
		# ROCm's clang for the plain C++ files too: nc_main.cpp includes hip_bf16.h, whose clang builtins GCC lacks.
		cmakeFlags = hipFlags ++ [
			(lib.cmakeFeature "CMAKE_C_COMPILER" "${rocmPackages.clr.hipClangPath}/clang")
			(lib.cmakeFeature "CMAKE_CXX_COMPILER" "${rocmPackages.clr.hipClangPath}/clang++")
			(lib.cmakeFeature "NC_HIP_ARCH" archs)
		];
		ninjaFlags = [ "strata-nemochonk-pr" ];
		installPhase = ''
			runHook preInstall
			install -Dm755 strata-nemochonk-pr $out/libexec/carnelian/strata-nemochonk-pr
			runHook postInstall
		'';
	});
in
# The Python server and pack tools, with both engines beside them. terminal/ and engine/third_party keep their
# relative places: tools/_paths.py finds the vendored gguf-py from there.
stdenv.mkDerivation {
	pname = "carnelian";
	inherit version src;
	dontConfigure = true;
	dontBuild = true;
	installPhase = ''
		runHook preInstall
		share=$out/share/carnelian
		mkdir -p $share/terminal $share/engine/third_party $out/libexec/carnelian
		cp -r terminal/{serve,tools,data,strata_control,strata_cli} $share/terminal/
		cp -r engine/third_party/strata-gguf-py $share/engine/third_party/
		cp CARNELIAN_VERSION LICENSE $share/
		ln -s ${engineQwen4}/libexec/carnelian/strata-qwen4 $out/libexec/carnelian/
		ln -s ${engineNemochonk}/libexec/carnelian/strata-nemochonk-pr $out/libexec/carnelian/
		runHook postInstall
	'';
	dontFixup = true;

	passthru = { inherit python engineQwen4 engineNemochonk; };

	meta = {
		description = "Strata fork tuned for the RX 7900 XTX: Qwen4 and NemoChonk engines with their server";
		homepage = "https://github.com/android-imdad/Carnelian";
		platforms = [ "x86_64-linux" ];
	};
}
