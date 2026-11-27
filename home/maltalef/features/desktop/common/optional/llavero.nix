# El llavero de la sesión (Secret Service, org.freedesktop.secrets) sobre el pass de maltalef, para lo que usa
# libsecret (secret-tool, las apps que guardan claves). Sin GNOME ni KDE no hay otro proveedor: con éste, el único.
# Las entradas van cifradas con la clave del store, en su carpeta llavero/secret_service/, aparte de las de pass.
{ config, lib, pkgs, ... }:
let
  busName = "org.freedesktop.secrets";
  ajustes = config.programs.password-store.settings;
  # pass_secret_service toma su store con pypass, que exige un .gpg-id en la raíz de lo que le dan y cifra con lo que
  # dice ése. El store de maltalef no tiene uno en la raíz (la clave va por PASSWORD_STORE_KEY), y un `pass init` ahí
  # recifraría todo: le damos una subcarpeta con su propio .gpg-id, que pass también respeta para sus entradas.
  carpeta = "${ajustes.PASSWORD_STORE_DIR}/llavero";
  clave = ajustes.PASSWORD_STORE_KEY or null;
in
{
  services.pass-secret-service = {
    enable = true;
    # el módulo de programs.password-store le pone la raíz del store
    storePath = lib.mkForce carpeta;
  };

  systemd.user.services.pass-secret-service = {
    # Se activa por D-Bus la primera vez que alguien lo pide, no al entrar: así hereda el entorno que la sesión de
    # Hyprland le pasa a systemd (WAYLAND_DISPLAY), y el pinentry de gpg puede pedir la frase.
    Install.WantedBy = lib.mkForce [ ];

    # El .gpg-id de la subcarpeta, con la clave del store, si todavía no tiene uno (no pisa el que haya, ni toca nada
    # fuera de la subcarpeta). Lo mismo que `pass init -p llavero <clave>` sobre una carpeta vacía.
    Service.ExecStartPre = lib.mkIf (clave != null) (toString (pkgs.writeShellScript "llavero-gpg-id" ''
      set -eu
      umask 077
      if [ ! -e ${lib.escapeShellArg carpeta}/.gpg-id ]; then
        mkdir -p ${lib.escapeShellArg carpeta}
        printf '%s\n' ${lib.escapeShellArg clave} > ${lib.escapeShellArg carpeta}/.gpg-id
      fi
    ''));
  };

  # El .service de D-Bus del paquete apunta a dbus-org.freedesktop.secrets.service, una unidad que el módulo de
  # home-manager no instala: con ése, la activación falla si el servicio no está corriendo
  xdg.dataFile."dbus-1/services/${busName}.service".source = lib.mkForce (pkgs.writeText "${busName}.service" ''
    [D-BUS Service]
    Name=${busName}
    Exec=${pkgs.coreutils}/bin/false
    SystemdService=pass-secret-service.service
  '');

  # secret-tool
  home.packages = [ pkgs.libsecret ];
}
