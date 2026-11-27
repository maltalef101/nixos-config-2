# Prueba de los parches del qutebrowser de maltalef en pirincho (home/maltalef/features/desktop/common/optional/
# qutebrowser/paquete.nix): nix build .#checks.x86_64-linux.qutebrowser
#
# Corre las pruebas de urlutils de qutebrowser (tests/unit/utils/test_urlutils.py, con pytest y Qt offscreen) sobre
# su fuente con los mismos parches que el paquete. https-por-omision.patch cambia esas pruebas (lo escrito sin
# esquema, que antes quedaba en http://foo) y suma las suyas: https para una dirección sin esquema, http con un
# http:// explícito, un puerto, localhost o una IP, y las búsquedas como estaban. Como conftest.py importa la
# aplicación entera, también dice que los otros parches (el árbol y los grupos) no la rompen al importarla.
{ pkgs, inputs, outputs }:
let
  inherit (pkgs) lib;
  pirincho = outputs.nixosConfigurations.pirincho;

  # el paquete de paquete.nix, del home de maltalef (su passthru tiene el qutebrowser parchado)
  paquete = lib.findFirst (p: p ? qutebrowserArbol) (throw "checks.qutebrowser: no está el qutebrowser de paquete.nix")
    pirincho.config.home-manager.users.maltalef.home.packages;
  qutebrowser = paquete.qutebrowserArbol;
  qt = pirincho.pkgs.qt6Packages;

  # el Python del paquete, con sus dependencias y los plugins que pide pytest.ini (required_plugins y su opción de
  # pytest-xvfb, que --strict-config no deja pasar)
  python = pirincho.pkgs.python3.withPackages (ps: qutebrowser.dependencies ++ (with ps; [
    pytest
    pytest-qt
    pytest-mock
    pytest-bdd
    pytest-benchmark
    pytest-instafail
    pytest-rerunfailures
    pytest-xvfb
    hypothesis
  ]));
in
pkgs.stdenvNoCC.mkDerivation {
  name = "qutebrowser-pruebas-urlutils";
  inherit (qutebrowser) src patches;
  nativeBuildInputs = [ python ];
  dontConfigure = true;
  dontInstall = true;
  buildPhase = ''
    runHook preBuild
    export HOME=$TMPDIR XDG_RUNTIME_DIR=$TMPDIR/run
    mkdir -p -m 700 $XDG_RUNTIME_DIR
    export QT_QPA_PLATFORM=offscreen
    export QT_PLUGIN_PATH=${qt.qtbase}/${qt.qtbase.qtPluginPrefix}
    export QTWEBENGINE_DISABLE_SANDBOX=1
    # pytest-xvfb sólo porque pytest.ini tiene su opción (xvfb_colordepth); con offscreen no hace falta Xvfb
    if ! python -m pytest -p no:cacheprovider --no-xvfb -v tests/unit/utils/test_urlutils.py > salida 2>&1; then
      cat salida
      exit 1
    fi
    # el resumen, y las pruebas del parche una por una
    grep -E 'test_address_https|test_search_not_https|[0-9]+ passed' salida | tee $out
    runHook postBuild
  '';
}
