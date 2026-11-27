# El llavero de la sesión (Secret Service, org.freedesktop.secrets) sobre el pass de maltalef, para lo que usa
# libsecret (secret-tool, las apps que guardan claves). Sin GNOME ni KDE no hay otro proveedor: con éste, el único.
# Las entradas van cifradas con la clave del store, en su carpeta secret_service/, aparte de las de pass.
{ config, lib, pkgs, ... }:
let
  busName = "org.freedesktop.secrets";
in
{
  services.pass-secret-service = {
    enable = true;
    # el módulo no lo toma de programs.password-store: sin esto usaría ~/.password-store
    storePath = config.programs.password-store.settings.PASSWORD_STORE_DIR;
  };

  # Se activa por D-Bus la primera vez que alguien lo pide, no al entrar: así hereda el entorno que la sesión de
  # Hyprland le pasa a systemd (WAYLAND_DISPLAY), y el pinentry de gpg puede pedir la frase.
  systemd.user.services.pass-secret-service.Install.WantedBy = lib.mkForce [ ];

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
