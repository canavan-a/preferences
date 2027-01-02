{ modulesPath, ... }:
{
	# AWS Lightsail (an EC2 Nitro machine underneath). It boots the BIOS way:
	# GRUB, from a small partition of its own (disk-main-boot).
	imports = [ "${modulesPath}/profiles/headless.nix" ];

	boot.initrd.availableKernelModules = [ "nvme" ];
	boot.kernelModules = [ "ena" ];
	boot.kernelParams = [ "console=ttyS0,115200n8" "nvme_core.io_timeout=4294967295" ];
	boot.loader.grub.enable = true;
	boot.loader.grub.devices = [ "/dev/nvme0n1" ];
	boot.loader.timeout = 1;

	fileSystems."/" = {
		device = "/dev/disk/by-partlabel/disk-main-root";
		fsType = "ext4";
	};
	# For Super Matrix's relay, built with `go build` on the box: 2 GB of RAM is tight.
	swapDevices = [ { device = "/dev/disk/by-partlabel/disk-main-swap"; } ];

	nixpkgs.hostPlatform = "x86_64-linux";
}
