# Citri (github.com/kazuho/citri, MIT): Vulkan engines for one model on one card, the RX 7900 XTX, with the speed
# patches of Enigma LABZ (github.com/jarojarojaro-jaro/enigma-labz, MIT). No ROCm. The same steps as enigma's
# citri/build.sh files, without their downloads.
#   family = "qwen4":   Qwen4-35B-A3B
#   family = "glimmer": Muse Glimmer 1.5 30B
{ lib
, stdenv
, fetchFromGitHub
, fetchurl
, cmake
, makeWrapper
, python3
, ruby
, shaderc
, spirv-headers
, spirv-tools
, vulkan-headers
, vulkan-loader
, family ? "qwen4"
, shadercSource ? null   # for a ggml that compiles Shaderc in (glimmer)
}:
let
	# Our fork, so the patches stay available if upstream goes away. The revs belong together: enigma's patches
	# apply to exactly these. Don't move one without the others.
	enigma = fetchFromGitHub {
		owner = "canavan-a"; repo = "enigma-labz";
		rev = "47157df063cefbcf152e859c418a754554bb5711";
		hash = "sha256-XsgRWk5LzHLXLC7lUq3uTgg/cHqC39znOXn0cie6g1E=";
	};
	families = {
		qwen4 = {
			engine = fetchFromGitHub {
				owner = "kazuho"; repo = "citri-qwen4-rx7900xtx";
				rev = "c0b2cf28210c76cc6e01b47157295348b6f2400f";
				hash = "sha256-LACW6iAFsG6WKgjlM3xQZv7Sj3Gh+/yJVtdHgyFWa6o=";
			};
			llama = fetchFromGitHub {
				owner = "kazuho"; repo = "llama.cpp";
				rev = "60fe89e00b99728ff0d25c3cf578043313f35a4d";
				hash = "sha256-zncqXCA8STuYjVItoQYVhEKwVW/gAuevczI85reS6w4=";
			};
			patches = "${enigma}/qwen4-35b-a3b-sc117/citri";
			patchPhase = ''
				p -d engine/deps/llama.cpp -p1 < $patches/ngram-loader.patch
				for f in ngram-shard sampled-window block-cutoff load-ahead prompt-kernels context-copy poll-short-runs cheaper-rounds; do
					p -d engine -p1 < $patches/$f.patch
				done
				p -p1 < $patches/system-checkpoint.patch
				# ours: images encoded on the GPU ($CITRI_VISION_GPU), as the glimmer engine does
				p -d engine -p1 < ${./vision-gpu.patch}
				# LangFix, an answer filter, is not used: its weights stay out
				mkdir -p engine/deps/qwen4-langfix engine/build
				touch -d 2000-01-01 engine/deps/qwen4-langfix/langfix_v4.pt
				touch engine/build/langfix.bin
			'';
			lib = "citri/engine/qwen4/rx7900xtx";
		};
		glimmer = {
			engine = fetchFromGitHub {
				owner = "kazuho"; repo = "citri-museglimmer15-rx7900xtx";
				rev = "986a3d510aa6da6ff7191cf8d13909d81448ddb8";
				hash = "sha256-r1+c13jdd7borLQKrHtGwKZ3cEMgOfH/18SLFJOmhCI=";
			};
			llama = fetchFromGitHub {
				owner = "kazuho"; repo = "llama.cpp";
				rev = "385e30ae52aa22bfaa56e6f10773e60801e3027b";
				hash = "sha256-mG07VSVa2p8AZxv3TyLK4s3TzEOGx13TLnL+zBeWS6Q=";
			};
			patches = "${enigma}/muse-glimmer-1.5-30b/citri";
			patchPhase = "p -d engine -p1 < $patches/draft-tree.patch";
			lib = "citri/engine/museglimmer15/rx7900xtx";
		};
	};
	f = families.${family};
	core = fetchFromGitHub {
		owner = "kazuho"; repo = "citri";
		rev = "30c9da6220b851860c6f5ec7b3db3528c4962c25";
		hash = "sha256-SnG5PdRCOXHt2yc6YmRHkCoSipaXI9+hEQA/6BBj730=";
	};
	# The server's gems, the versions and SHA-256 build.sh pins.
	gem = name: sha256: fetchurl { url = "https://rubygems.org/gems/${name}.gem"; inherit sha256; };
	gems = [
		(gem "rack-3.2.9" "8235c1d08f0c461bedcff4413bbeba888173e5b09e1332ae951c98f0ee460dcc")
		(gem "rackup-2.3.1" "6c79c26753778e90983761d677a48937ee3192b3ffef6bc963c0950f94688868")
		(gem "webrick-1.9.2" "beb4a15fc474defed24a3bda4ffd88a490d517c9e4e6118c3edce59e45864131")
	];
in
stdenv.mkDerivation {
	pname = "citri-${family}-enigma";
	version = "0-unstable-2026-12-26";
	dontUnpack = true;
	dontUseCmakeConfigure = true;
	nativeBuildInputs = [ cmake makeWrapper python3 ruby shaderc spirv-tools ];
	buildInputs = [ spirv-headers vulkan-headers vulkan-loader ];

	buildPhase = ''
		runHook preBuild
		mkdir -p b/deps && cd b
		cp -r --no-preserve=mode ${f.engine} engine
		rm -rf engine/deps/llama.cpp
		cp -r --no-preserve=mode ${f.llama} engine/deps/llama.cpp
		cp -r --no-preserve=mode ${core}/lib core
		p() { patch --batch --fuzz=0 "$@"; }
		patches=${f.patches}
		p -d core -p2 < $patches/live-fork.patch
		${f.patchPhase}
		for g in ${lib.concatStringsSep " " gems}; do tar -xOf $g data.tar.gz | tar -xzf - -C deps lib; done
		# not in Ruby 3.4's default set any more
		cp -r ${ruby}/lib/ruby/gems/*/gems/base64-*/lib/. deps/lib/

		cd engine
		# not the build machine's CPU: AVX2, which the 3955WX has
		substituteInPlace Rakefile --replace-fail "'-DGGML_NATIVE=ON'" \
			"'-DGGML_NATIVE=OFF', '-DGGML_AVX2=ON', '-DGGML_FMA=ON', '-DGGML_F16C=ON', '-DGGML_BMI2=ON'"
		${lib.optionalString (shadercSource != null) ''
			substituteInPlace Rakefile --replace-fail "'-DGGML_NATIVE=OFF'," "'-DGGML_NATIVE=OFF', '-DGGML_VULKAN_SHADERC_SOURCE_DIR=${shadercSource}',"
		''}
		JOBS=$NIX_BUILD_CORES rake compile
		for s in build/*.spv; do spirv-val --target-env vulkan1.3 $s; done
		cd ../..
		runHook postBuild
	'';

	installPhase = ''
		runHook preInstall
		share=$out/share/citri
		mkdir -p $share/engine/build/citri-native
		cp -r b/core b/deps $share/
		cp -r b/engine/lib $share/engine/
		find b/engine/build -mindepth 1 -maxdepth 1 ! -name citri-native -exec cp -r {} $share/engine/build/ \;
		cp b/engine/build/citri-native/*.so $share/engine/build/citri-native/
		install -Dm644 ${./server.rb} $share/server.rb
		makeWrapper ${lib.getExe ruby} $out/bin/citri-server --add-flags "--disable-gems \
			-I$share/engine/lib -I$share/core -I$share/deps/lib $share/server.rb ${family}"
		install -Dm644 ${f.engine}/LICENSE $share/LICENSE
		runHook postInstall
	'';

	# the server's Ruby code and native library load (no GPU needed)
	doInstallCheck = true;
	installCheckPhase = ''
		s=$out/share/citri
		${lib.getExe ruby} --disable-gems -I$s/engine/lib -I$s/core -I$s/deps/lib -rrack -rrackup -rwebrick \
			-r${f.lib} -e 'puts :ok'
	'';

	meta = {
		description = "Vulkan LLM engine for the RX 7900 XTX (${family}), with Enigma LABZ's patches";
		homepage = "https://github.com/kazuho/citri";
		license = lib.licenses.mit;
		platforms = [ "x86_64-linux" ];
	};
}
