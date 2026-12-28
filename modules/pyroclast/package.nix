# Pyroclast (github.com/AlienTekOrigin/Pyroclast): NemoChonk Nano 95B ("Mistral 5 Nano 95B") on one Radeon, the busiest
# experts in VRAM and the rest in RAM. Enigma LABZ's setup (mistral-5-nano-95b in our fork, canavan-a/enigma-labz)
# uses it unmodified, at exactly this commit; move the two together. License: NONCOMMERCIAL use only.
# Enigma builds with ROCm 10, upstream with 10.2; this uses nixpkgs' ROCm. The engine loads the HIP runtime when it
# starts (PYROCLAST_HIP) and needs ROCm's clang and device bitcode to build, nothing else of it.
{ lib
, stdenv
, fetchFromGitHub
, cargo
, makeWrapper
, rocmPackages
, runCommand
, rustc
, gpuTargets ? [ "gfx1100" ]
}:
let
	# the folder layout build.rs looks for
	rocm = runCommand "pyroclast-rocm" { } ''
		mkdir -p $out/bin $out/amdgcn
		ln -s ${rocmPackages.clr.hipClangPath}/clang++ $out/bin/clang++
		ln -s ${rocmPackages.rocm-device-libs}/amdgcn/bitcode $out/amdgcn/bitcode
	'';
in
stdenv.mkDerivation {
	pname = "pyroclast";
	version = "0.6.23";
	src = fetchFromGitHub {
		owner = "AlienTekOrigin"; repo = "Pyroclast";
		rev = "eea9a48d4087db4536274f75b369699c67999bc1";
		hash = "sha256-hXc1Yb9MebX6ZBZBAGANPTdnCmZL/IL/x5g5BtPBBTo=";
	};
	# no crates to fetch: upstream has no dependencies
	nativeBuildInputs = [ cargo makeWrapper rustc ];
	# the wrapped clang would pass flags the GPU target doesn't know
	hardeningDisable = [ "all" ];
	env = {
		PYROCLAST_ROCM = "${rocm}";
		PYROCLAST_CHIPS = lib.concatStringsSep "," gpuTargets;
		PYROCLAST_CCACHE = "0";
	};
	buildPhase = ''
		runHook preBuild
		export HOME=$TMPDIR
		cargo build --release --frozen --offline -j $NIX_BUILD_CORES
		runHook postBuild
	'';
	installPhase = ''
		runHook preInstall
		install -Dm755 target/release/pyroclast $out/libexec/pyroclast
		install -Dm644 LICENSE $out/share/pyroclast/LICENSE
		makeWrapper $out/libexec/pyroclast $out/bin/pyroclast \
			--set PYROCLAST_HIP ${rocmPackages.clr}/lib/libamdhip64.so \
			--set-default HSA_USE_SVM 0 \
			--set-default PYROCLAST_HUGEPAGES 1
		runHook postInstall
	'';
	# it starts, and the HIP library is where the wrapper says (no GPU needed)
	doInstallCheck = true;
	installCheckPhase = ''
		$out/bin/pyroclast --version | grep -F 0.6.23
		test -e ${rocmPackages.clr}/lib/libamdhip64.so
	'';
	meta = {
		description = "Inference engine for NemoChonk Nano 95B on one Radeon, experts split between VRAM and RAM";
		homepage = "https://github.com/AlienTekOrigin/Pyroclast";
		license = { fullName = "Pyroclast noncommercial license"; free = false; };
		platforms = [ "x86_64-linux" ];
		mainProgram = "pyroclast";
	};
}
