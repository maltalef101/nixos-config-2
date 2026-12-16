{ pkgs, inputs, outputs, ... }: {
  imports = with inputs.hardware.nixosModules; [
     lenovo-thinkpad-t14-amd-gen2
     inputs.infra.nixosModules.maestro

    ./hardware-configuration.nix
    ./firewall.nix

    ../common
    ../common/users/maltalef
	../common/users/mw

	../common/optional/brightness.nix
	../common/optional/gamemode.nix
	../common/optional/gdm.nix
    ../common/optional/bluetooth.nix
    ../common/optional/networkmanager.nix
    ../common/optional/pipewire.nix
	../common/optional/hyprland.nix
	../common/optional/fprintd.nix
	../common/optional/impresion.nix
	../common/optional/keychron.nix
	../common/optional/appimage.nix
	../common/optional/perfil-energia
	./nix-security-box
  ];

  # La estación de maestro, del flake de infra: lo de trabajo (red, VPN, padrón, sus herramientas y el home de
  # maltalef) y la hoja de servicio de los agentes. Los valores son del perfil, no de acá.
  chaska.maestro = {
    enable = true;
    usuario = "maltalef";
    rulobot.enable = true;
  };
  # el login con el ticket de la sesión, en el perfil de Firefox de maltalef (features/desktop/common/firefox.nix)
  home-manager.users.maltalef.chaska.maestro.firefox.perfil = "maltalef";

  # La pantalla de arranque del perfil: también pide la frase de cryptroot (amdgpu ya va en el initrd). En gruvbox con
  # el acento verde, como el escritorio (tema.paleta de maltalef), en FiraCode Nerd Font, la de interfaz de
  # gruvbox-verde (la del campo del bloqueo).
  chaska.tema.plymouth = {
    enable = true;
    colores = (import ../../modules/tema/gruvbox-verde.nix null).colores // {
      nombre = "gruvbox";
      descripcion = "en gruvbox con el acento verde";
    };
    fuente = {
      nombre = "FiraCode Nerd Font";
      archivo = "${pkgs.nerd-fonts.fira-code}/share/fonts/truetype/NerdFonts/FiraCode/FiraCodeNerdFont-Regular.ttf";
      paquete = pkgs.nerd-fonts.fira-code;
    };
  };

  # La temperatura del CPU en las waybar de maltalef y mw: k10temp (Tctl), en el puente 00:18.3. La única thermal
  # zone es acpitz.
  sensores.temperaturaCpu.hwmon = "/sys/devices/pci0000:00/0000:00:18.3/hwmon";

  boot.kernelPackages = pkgs.linuxKernel.packages.linux_7_2;

  # Cuelgues del 30/10: un Oops por un bit dado vuelta en el texto del kernel (0x0f leído como 0x0d), así que
  # memtest86+ en el menú de Limine para probar la RAM. Es un EFI sin firmar: sólo arranca con Secure Boot apagado.
  boot.loader.limine = {
    additionalFiles."efi/memtest86plus/mt86plus.efi" = pkgs.memtest86plus.efi;
    extraEntries = ''
      /memtest86+
        protocol: efi_chainload
        path: boot():/efi/memtest86plus/mt86plus.efi
    '';
  };

  boot.kernel.sysctl = {
    # SysRq completo (por defecto 16, sólo sync): ante un cuelgue, Alt+SysRq+REISUB dice si el kernel sigue vivo
    "kernel.sysrq" = 1;
    # un Oops cuelga la máquina a medias: mejor pánico y reinicio solo a los 10 s, con la traza ya en el journal
    "kernel.panic_on_oops" = 1;
    "kernel.panic" = 10;
  };

  # Swap comprimida en RAM, de hasta 8 GiB (de 30): con Firefox y una VM la swap en disco (nix-swap, de 416 MiB) se
  # llenaba. zstd (el de nixpkgs) comprime más que lz4 a cambio de algo de CPU, que acá sobra. Prioridad 5, por encima
  # de nix-swap (-1, la que le da el kernel), que queda de reserva.
  zramSwap = {
    enable = true;
    algorithm = "zstd";
    memoryMax = 8 * 1024 * 1024 * 1024;
  };

  services.flatpak.enable = true;
  programs.dconf.enable = true;

  # scapy (packet-generators) arrastra python-ecdsa, marcado inseguro por
  # CVE-2024-23342 (timing side-channel "Minerva", sin fix upstream). Solo se
  # usa como dep transitiva de tooling, no para firmar secretos propios -> OK.
  nixpkgs.config.permittedInsecurePackages = [ "python3.14-ecdsa-0.19.2" ];

  services.fwupd.enable = true;
  services.tlp = {
	enable = true;
	settings = {
		START_CHARGE_THRESH_BAT0 = 85;
		STOP_CHARGE_THRESH_BAT0 = 95;
		TPSMAPI_ENABLE = 1;

		# Los tres perfiles de tlp, que elige perfilEnergia (abajo) por el uso y no por el enchufe: *_ON_AC es
		# performance, *_ON_BAT balanced y *_ON_SAV power-saver, enchufada o no. El governor, siempre powersave: es el
		# dinámico de amd-pstate-epp; performance pone la frecuencia mínima igual a la máxima (ociosa andaba a
		# 85-95 °C con el ventilador al máximo). Lo que varía es la EPP, el perfil de plataforma del ThinkPad (los
		# límites de potencia) y el boost, que es casi todo lo que rinde lo corto y de un hilo.
		CPU_SCALING_GOVERNOR_ON_AC = "powersave";
		CPU_SCALING_GOVERNOR_ON_BAT = "powersave";
		CPU_SCALING_GOVERNOR_ON_SAV = "powersave";

		CPU_ENERGY_PERF_POLICY_ON_AC = "performance";
		CPU_ENERGY_PERF_POLICY_ON_BAT = "balance_power";
		CPU_ENERGY_PERF_POLICY_ON_SAV = "power";

		PLATFORM_PROFILE_ON_AC = "performance";
		PLATFORM_PROFILE_ON_BAT = "balanced";
		PLATFORM_PROFILE_ON_SAV = "low-power";

		CPU_BOOST_ON_AC = 1;
		CPU_BOOST_ON_BAT = 1;
		CPU_BOOST_ON_SAV = 0;

		# Lo demás que tlp cambia por perfil, para que balanced (el de todos los días, ahora también enchufada) y
		# power-saver no se noten: la pantalla nunca con ABM (baja el brillo y cambia el contraste según la imagen;
		# lo de fábrica es 1 en balanced y 3 en power-saver), y lo escrito al disco cada 15 s como mucho en todos
		# (lo de fábrica es 60 en balanced: más para perder si se cuelga). Lo que sí sigue al perfil, como antes a
		# batería: el ahorro del wifi y el runtime PM de PCI en balanced y power-saver.
		AMDGPU_ABM_LEVEL_ON_AC = 0;
		AMDGPU_ABM_LEVEL_ON_BAT = 0;
		AMDGPU_ABM_LEVEL_ON_SAV = 0;
		MAX_LOST_WORK_SECS_ON_AC = 15;
		MAX_LOST_WORK_SECS_ON_BAT = 15;
	};
  };

  # El perfil de tlp según el uso (hosts/common/optional/perfil-energia): performance con carga propia sostenida,
  # balanced en reposo, power-saver con Tctl arriba de 90 °C; un perfil elegido a mano (en la waybar) manda 30 minutos.
  # Con los valores de fábrica del módulo, salvo el regazo: en esta T14 AMD dytc_lapmode existe (thinkpad_acpi lo
  # crea con sólo que el firmware responda DYTC, sin mirar si hay sensor) pero da 0 también en el regazo, y no hay
  # informes de que dé 1 en ninguna ThinkPad AMD. El servicio no lo mira, y lo dice al arrancar.
  perfilEnergia = {
    enable = true;
    regazo.archivo = null;
  };

  services.logind.settings.Login = {
	  HandleLidSwitchExternalPower = "ignore";
  };

  environment.systemPackages = with pkgs; [
	sbctl
  ];
}
