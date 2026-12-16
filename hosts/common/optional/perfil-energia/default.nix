{ config, lib, pkgs, utils, ... }:
let
  inherit (lib) mkEnableOption mkIf mkOption types;
  cfg = config.perfilEnergia;
  sensor = config.sensores.temperaturaCpu;

  numero = descripcion: valor: mkOption {
    type = types.number;
    default = valor;
    description = descripcion;
  };

  argumentos = [
    "--intervalo" cfg.intervalo
    "--carga-alta" cfg.carga.alta
    "--carga-alta-segundos" cfg.carga.altaSegundos
    "--carga-baja" cfg.carga.baja
    "--carga-baja-segundos" cfg.carga.bajaSegundos
    "--temperatura-alta" cfg.temperatura.alta
    "--temperatura-baja" cfg.temperatura.baja
    "--temperatura-segundos" cfg.temperatura.segundos
    "--regazo" (if cfg.regazo.archivo == null then "" else cfg.regazo.archivo)
    "--regazo-salida" cfg.regazo.salidaSegundos
    "--a-mano" cfg.aManoMinutos
    "--estado" "/run/perfil-energia/pedido"
    "--busctl" "${config.systemd.package}/bin/busctl"
  ] ++ lib.optionals (sensor != null) [ "--hwmon" sensor.hwmon "--entrada" sensor.entrada ];
in {
  # El perfil de energía según el uso, no según el enchufe. tlp tiene tres perfiles (performance, balanced y
  # power-saver: sus *_ON_AC, *_ON_BAT y *_ON_SAV, que pone el host) y tlp-pd los publica con la interfaz D-Bus de
  # power-profiles-daemon (powerprofilesctl, el módulo de waybar). perfil-energia.py elige cuál según la carga propia
  # (sin nice), la temperatura del CPU (sensores.temperaturaCpu; sin ella, no mira la temperatura) y el regazo; elegir
  # uno a mano lo aparta aManoMinutos. Apagarlo (enable = false) deja tlp como estaba, con el enchufe decidiendo.
  options.perfilEnergia = {
    enable = mkEnableOption "el perfil de energía de tlp elegido por la carga, la temperatura y el regazo";
    intervalo = numero "Cada cuántos segundos mira." 2;
    carga = {
      alta = numero "Pasa a performance si la CPU propia (user + system, sin nice) supera este % de media…" 40;
      altaSegundos = numero "…en estos segundos." 15;
      baja = numero "Vuelve a balanced si la CPU propia queda debajo de este % de media…" 15;
      bajaSegundos = numero "…en estos segundos." 60;
    };
    temperatura = {
      alta = numero "power-saver si Tctl pasa de estos °C…" 90;
      baja = numero "…y sale cuando baja de éstos…" 80;
      segundos = numero "…cada cosa durante estos segundos." 30;
    };
    regazo = {
      archivo = mkOption {
        type = types.nullOr types.str;
        default = "/sys/devices/platform/thinkpad_acpi/dytc_lapmode";
        description = ''
          El archivo que da 1 en el regazo (lo calcula el firmware del ThinkPad); si no está, no cuenta. null en un
          modelo donde está pero el firmware nunca lo pone en 1: el servicio dice al arrancar que no mira el regazo.
        '';
      };
      salidaSegundos = numero "Cuántos segundos fuera del regazo para dejar power-saver (entra al instante)." 30;
    };
    aManoMinutos = numero "Cuántos minutos manda un perfil elegido a mano (waybar, powerprofilesctl set)." 30;
    powerprofilesctl = mkOption {
      type = types.package;
      # sólo el cliente: el paquete entero traería el daemon, su unidad y sus acciones de polkit, las mismas de tlp-pd
      default = pkgs.runCommand "powerprofilesctl-${pkgs.power-profiles-daemon.version}" { } ''
        mkdir -p $out/bin
        ln -s ${pkgs.power-profiles-daemon}/bin/powerprofilesctl $out/bin/
      '';
      defaultText = lib.literalExpression "powerprofilesctl de pkgs.power-profiles-daemon, sin el daemon";
      description = "El cliente powerprofilesctl, que habla con tlp-pd (tlp-pd trae también el suyo, tlpctl).";
    };
  };

  config = mkIf cfg.enable {
    services.tlp = {
      enable = true;
      pd.enable = true;
      settings = {
        # el enchufe no cambia el perfil; al arrancar (y en cada `tlp start`, como al cambiar la config), balanced
        TLP_AUTO_SWITCH = 0;
        TLP_PROFILE_DEFAULT = "BAL";
      };
    };

    # El módulo de tlp de nixpkgs pone tlp-pd en systemPackages y systemd.packages, pero no su política de D-Bus
    # (share/dbus-1/system.d, que deja a root tomar el nombre y a todos hablarle): el bus del sistema sólo lee la de
    # services.dbus.packages.
    services.dbus.packages = [ config.services.tlp.pd.package ];

    # tlpctl ya viene con tlp-pd (lo instala el módulo de tlp); powerprofilesctl, el de siempre, habla con la misma
    # interfaz. services.power-profiles-daemon queda apagado: su daemon no puede convivir con tlp-pd.
    environment.systemPackages = [ cfg.powerprofilesctl ];

    # tlp-pd deja pedir (HoldProfile) y soltar perfiles sólo a una sesión activa; el servicio no la tiene.
    security.polkit.enable = true;
    security.polkit.extraConfig = ''
      polkit.addRule(function (action, subject) {
        if (subject.user == "perfil-energia" &&
            (action.id == "org.freedesktop.UPower.PowerProfiles.hold-profile" ||
             action.id == "org.freedesktop.UPower.PowerProfiles.release-profile")) {
          return polkit.Result.YES;
        }
      });
    '';

    systemd.services.perfil-energia = {
      description = "Elige el perfil de tlp por la carga, la temperatura y el regazo";
      wants = [ "tlp-pd.service" ];
      after = [ "tlp.service" "tlp-pd.service" ];
      wantedBy = [ "graphical.target" ];
      serviceConfig = {
        ExecStart = utils.escapeSystemdExecArgs ([ pkgs.python3.interpreter ./perfil-energia.py ] ++ argumentos);
        DynamicUser = true;
        User = "perfil-energia";
        # el pedido vivo (su galleta), para soltarlo si el servicio se reinicia
        RuntimeDirectory = "perfil-energia";
        RuntimeDirectoryPreserve = true;
        Restart = "on-failure";
        RestartSec = 10;
        CapabilityBoundingSet = "";
        NoNewPrivileges = true;
        PrivateNetwork = true;
        RestrictAddressFamilies = [ "AF_UNIX" ];
        PrivateDevices = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectControlGroups = true;
        ProtectClock = true;
        ProtectHostname = true;
        LockPersonality = true;
        MemoryDenyWriteExecute = true;
        RestrictNamespaces = true;
        RestrictRealtime = true;
        SystemCallArchitectures = "native";
      };
    };
  };
}
