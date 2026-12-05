# qutebrowser, el navegador por omisión: los enlaces, xdg-open y BROWSER. Firefox (firefox.nix) sigue instalado y
# queda detrás en xdg-mime, para lo que qutebrowser no hace bien (las extensiones, Sidebery, los sitios que lo
# rechazan). El paquete, su config.py y el envoltorio están en paquete.nix.
{ config, lib, pkgs, ... }:
let
  qutebrowser = pkgs.callPackage ./paquete.nix {
    inherit (config) tema;
    # las direcciones de trabajo (el correo y el login con el ticket), del home de maestro del input infra; sin él,
    # nada de eso
    web = config.chaska.maestro.web or null;
    inherit (config.qutebrowser) descartar;
  };
  escritorio = "org.qutebrowser.qutebrowser.desktop";
in
{
  # Descartar solas las pestañas que no se usan (descartar.py; ver paquete.nix). Para apagarlo:
  # `qutebrowser.descartar.enable = false;` (o, sin rebuild, xd o `:set tabs.discard.enabled false`).
  options.qutebrowser.descartar = {
    enable = lib.mkEnableOption "descartar las pestañas de fondo que no se usan" // { default = true; };
    minutos = lib.mkOption {
      type = lib.types.numbers.nonnegative;
      default = 30;
      description = "Minutos sin mirar una pestaña de fondo hasta descartarla; 0, nunca por inactividad.";
    };
    topeMiB = lib.mkOption {
      type = lib.types.ints.unsigned;
      default = 4096;
      description = "Tope de memoria (MiB) de qutebrowser y sus procesos; al pasarlo se descartan las de fondo, de la más vieja a la más nueva. 0: sin tope.";
    };
  };

  config.home.packages = [ qutebrowser ];

  config.xdg.configFile = {
    # Un qutebrowser abierto alguna vez sin config deja un config.py vacío; éste lo reemplaza. Lo cambiado con :set
    # va a autoconfig.yml, que no se toca.
    "qutebrowser/config.py" = {
      source = qutebrowser.configPy;
      force = true;
    };
    "qutebrowser/greasemonkey/youtube-publicidad.user.js".source = ./youtube-publicidad.user.js;
    # content.autoplay no frena los videos silenciados; esto sí (en todos los sitios)
    "qutebrowser/greasemonkey/sin-autoplay-silenciado.user.js".source = ./sin-autoplay-silenciado.user.js;
  };

  config.systemd.user.sessionVariables.BROWSER = "qutebrowser";

  # adelante de los de firefox.nix: el primero de cada lista es el que se abre, y Firefox queda como alternativa
  config.xdg.mimeApps.defaultApplications = lib.genAttrs [
    "text/html"
    "text/xml"
    "x-scheme-handler/http"
    "x-scheme-handler/https"
  ] (_: lib.mkBefore [ escritorio ]);
}
