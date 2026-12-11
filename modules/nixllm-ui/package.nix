# nixllm ui: the card / profile picker (Go, Bubble Tea). Built from this directory with the system.
# After changing go.mod / go.sum, set vendorHash = lib.fakeHash, build, and paste the hash it prints.
{ lib, buildGoModule, portMin, portMax }:
buildGoModule {
	pname = "nixllm-ui";
	version = "0.1.0";
	src = lib.fileset.toSource {
		root = ./.;
		fileset = lib.fileset.unions [ ./go.mod ./go.sum (lib.fileset.fileFilter (f: f.hasExt "go") ./.) ];
	};
	vendorHash = "sha256-RNbS40G+8rtwlSJgYLN1puTCytGfXdagQTEs6sIXwnM=";
	env.CGO_ENABLED = 0;
	ldflags = [
		"-s" "-w"
		"-X main.defPortMin=${toString portMin}"
		"-X main.defPortMax=${toString portMax}"
	];
	meta.mainProgram = "nixllm-ui";
}
