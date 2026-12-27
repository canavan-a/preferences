# Pyroclast (github.com/AlienTekOrigin/Pyroclast): an engine for NemoChonk Nano 95B (Mistral 5 Nano 95B) on one Radeon.
# The busiest experts sit on the card, the rest in RAM, where the CPU computes them. Noncommercial license. This is
# the revision Enigma LABZ measured (enigma-labz, mistral-5-nano-95b). No crates: HIP is loaded at run time.
{ lib
, rustPlatform
, fetchFromGitHub
, makeWrapper
, python3
, rocmPackages
, runCommand
}:
let
	# the ROCm folder its build.rs looks for: the compiler and the device bitcode
	rocm = runCommand "pyroclast-rocm" { } ''
		mkdir -p $out/llvm/bin $out/amdgcn $out/lib
		ln -s ${rocmPackages.llvm.clang-unwrapped}/bin/clang++ $out/llvm/bin/clang++
		ln -s ${rocmPackages.rocm-device-libs}/amdgcn/bitcode $out/amdgcn/bitcode
		ln -s ${rocmPackages.clr}/lib/libamdhip64.so* $out/lib/
	'';
in
rustPlatform.buildRustPackage rec {
	pname = "pyroclast";
	version = "0.6.23-unstable-2026-12-27";
	src = fetchFromGitHub {
		owner = "AlienTekOrigin"; repo = "Pyroclast";
		rev = "eea9a48d4087db4536274f75b369699c67999bc1";
		hash = "sha256-hXc1Yb9MebX6ZBZBAGANPTdnCmZL/IL/x5g5BtPBBTo=";
	};
	cargoLock.lockFile = "${src}/Cargo.lock";
	postPatch = "rm -f rust-toolchain.toml";
	nativeBuildInputs = [ makeWrapper rocmPackages.llvm.lld ];
	env = {
		PYROCLAST_ROCM = "${rocm}";
		PYROCLAST_CHIPS = "gfx1100";
		PYROCLAST_CCACHE = "0";
	};
	doCheck = false;   # most tests need a card
	# python3 + Pillow: how it opens pictures on Linux
	postInstall = ''
		install -Dm644 LICENSE $out/share/licenses/pyroclast/LICENSE
		wrapProgram $out/bin/pyroclast \
			--set PYROCLAST_HIP ${rocmPackages.clr}/lib/libamdhip64.so \
			--set HSA_USE_SVM 0 \
			--set PYROCLAST_HUGEPAGES 1 \
			--prefix PATH : ${lib.makeBinPath [ (python3.withPackages (p: [ p.pillow ])) ]}
	'';
	meta = {
		description = "Inference engine for NemoChonk Nano 95B on one Radeon";
		homepage = "https://github.com/AlienTekOrigin/Pyroclast";
		license = { fullName = "Pyroclast noncommercial license"; free = false; };
		mainProgram = "pyroclast";
		platforms = [ "x86_64-linux" ];
	};
}
