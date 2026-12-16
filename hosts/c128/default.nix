{ pkgs, inputs, ... }: {
  imports = with inputs.hardware.nixosModules; [
     lenovo-thinkpad-x1
     
    ./hardware-configuration.nix

    ../common
    ../common/users/maltalef

	../common/optional/brightness.nix
	../common/optional/gamemode.nix
	../common/optional/gdm.nix
	../common/optional/thermald.nix
	../common/optional/systemd-boot.nix
    ../common/optional/bluetooth.nix
    ../common/optional/networkmanager.nix
    ../common/optional/pipewire.nix
	../common/optional/hyprland.nix
	../common/optional/fprintd.nix
  ];

  boot.kernelPackages = pkgs.linuxKernel.packages.linux_7_2;

  services.flatpak.enable = true;
  programs.dconf.enable = true;

  services.fwupd.enable = true;
  services.tlp = {
	enable = true;
	settings = {
		START_CHARGE_THRESH_BAT0 = 85;
		STOP_CHARGE_THRESH_BAT0 = 95;
		TPSMAPI_ENABLE = 1;

		# Enchufada, nada de «performance» (como pirincho): el governor performance de intel_pstate deja la CPU
		# ociosa a la frecuencia más alta, y el perfil performance sube los límites de potencia y temperatura.
		CPU_ENERGY_PERF_POLICY_ON_AC = "balance_performance";
		CPU_ENERGY_PERF_POLICY_ON_BAT = "power";
		CPU_ENERGY_PERF_POLICY_ON_SAV = "power";

		PLATFORM_PROFILE_ON_AC = "balanced";
		PLATFORM_PROFILE_ON_BAT = "balanced";
		PLATFORM_PROFILE_ON_SAV = "low-power";

		CPU_SCALING_GOVERNOR_ON_AC = "powersave";
		CPU_SCALING_GOVERNOR_ON_BAT = "powersave";
		CPU_SCALING_GOVERNOR_ON_SAV = "powersave";

		CPU_HWP_DYN_BOOST_ON_AC = 1;
		CPU_HWP_DYN_BOOST_ON_BAT = 0;
		CPU_HWP_DYN_BOOST_ON_SAV = 0;
	};
  };

  services.logind.settings.Login = {
	  HandleLidSwitchExternalPower = "ignore";
  };
}
