# Prueba de VM del descarte de pestañas del qutebrowser de maltalef en pirincho (descartar.py y descartar.yml, en
# home/maltalef/features/desktop/common/optional/qutebrowser): nix build .#checks.x86_64-linux.qutebrowser-descartar
#
# Arranca el qutebrowser del home de maltalef (el envoltorio, con su sesión de fijadas, y el config.py de su
# home-manager) en Xvfb, con páginas locales servidas por http.server, cuyo log dice cuántas veces se pidió cada una.
# Los tiempos y el tope se cambian con :set, por IPC, como lo haría Rulo. Comprueba:
# - por inactividad (timeout de 15 segundos): las de fondo se descartan y la visible no; al volver a una, se recarga;
# - por memoria (un tope de 1 MiB, que siempre se pasa): las de fondo activas se descartan de a una, de la que hace
#   más que no se mira a la más reciente;
# - apagado (tabs.discard.enabled false), no se descarta nada aunque pase el tiempo; :tab-discard sí, a mano;
# - las fijadas nunca, y el componente no tira errores.
{ pkgs, outputs, ... }:
let
  inherit (pkgs) lib;
  pirincho = outputs.nixosConfigurations.pirincho;
  hm = pirincho.config.home-manager.users.maltalef;
  paquete = lib.findFirst (p: p ? qutebrowserArbol) (throw "checks.qutebrowser-descartar: no está el qutebrowser de paquete.nix")
    hm.home.packages;
  configPy = hm.xdg.configFile."qutebrowser/config.py".source;

  paginas = pkgs.runCommand "paginas" { } ''
    mkdir $out
    for p in a b c d e f; do
      echo "<!doctype html><title>pagina $p</title><p>pagina $p</p>" > $out/$p.html
    done
  '';
  # http.server con Cache-Control: no-store, así una pestaña que se recarga siempre pide la página (si no, al volver a
  # una descartada, QtWebEngine la puede sacar de su caché y el log no lo ve); cada pedido queda en su log
  servidor = pkgs.writeText "servidor.py" ''
    import functools, http.server
    class Manejador(http.server.SimpleHTTPRequestHandler):
        def end_headers(self):
            self.send_header("Cache-Control", "no-store")
            super().end_headers()
    http.server.ThreadingHTTPServer(("127.0.0.1", 8000),
        functools.partial(Manejador, directory="${paginas}")).serve_forever()
  '';
  entorno = {
    DISPLAY = ":99";
    XDG_RUNTIME_DIR = "/run/user/1000";
    QT_QPA_PLATFORM = "xcb";
    # sin GL en Xvfb: Qt Quick (la vista de QtWebEngine) dibuja por software
    QT_QUICK_BACKEND = "software";
    QTWEBENGINE_CHROMIUM_FLAGS = "--disable-gpu";
    HOME = "/home/maltalef";
  };
in
pkgs.testers.runNixOSTest {
  name = "qutebrowser-descartar";

  nodes.machine = {
    virtualisation.memorySize = 4096;
    virtualisation.cores = 4;
    users.users.maltalef = {
      isNormalUser = true;
      uid = 1000;
    };
    fonts.enableDefaultPackages = true;

    systemd.services.xvfb.serviceConfig.ExecStart = "${pkgs.xvfb}/bin/Xvfb :99 -screen 0 1280x800x24 -nolisten tcp";
    systemd.services.paginas.serviceConfig.ExecStart = "${pkgs.python3}/bin/python3 ${servidor}";
    systemd.services.qb = {
      requires = [ "xvfb.service" ];
      after = [ "xvfb.service" ];
      environment = entorno;
      serviceConfig.User = "maltalef";
      serviceConfig.ExecStart = lib.getExe paquete;
    };
  };

  testScript = ''
    import json
    import re
    import time

    entorno = "${lib.concatStringsSep " " (lib.mapAttrsToList (k: v: "${k}=${v}") entorno)}"

    def orden(cmd):
        """Un comando al qutebrowser que corre, por IPC (el binario sin el envoltorio)."""
        machine.succeed(f"sudo -u maltalef env {entorno} ${paquete.qutebrowserArbol}/bin/qutebrowser '{cmd}' 2>&1")

    def pedidos(p):
        return int(machine.succeed(f"journalctl -u paginas --no-pager | grep -c 'GET /{p}.html' || true").strip())

    def descartes():
        return [l for l in machine.succeed("journalctl -u qb --no-pager -o cat").splitlines() if "descartar: " in l]

    def descartadas(p, motivo=""):
        return [l for l in descartes() if f"/{p}.html pasó de" in l and "a Discarded" in l and motivo in l]

    def abrir(p):
        n = pedidos(p)
        orden(f":open -t http://127.0.0.1:8000/{p}.html")
        machine.wait_until_succeeds(f"test $(journalctl -u paginas --no-pager | grep -c 'GET /{p}.html') -gt {n}")
        # que termine de cargar (recommendedState es Active mientras carga)
        time.sleep(2)

    def volver(p):
        n = pedidos(p)
        orden(f":tab-select 8000/{p}.html")
        machine.wait_until_succeeds(f"test $(journalctl -u paginas --no-pager | grep -c 'GET /{p}.html') -gt {n}", timeout=30)
        time.sleep(2)

    machine.wait_for_unit("multi-user.target")
    machine.succeed("loginctl enable-linger maltalef")
    machine.wait_for_unit("user@1000.service")
    machine.succeed(
        "sudo -u maltalef mkdir -p ~maltalef/.config/qutebrowser",
        "sudo -u maltalef ln -s ${configPy} ~maltalef/.config/qutebrowser/config.py",
    )
    machine.succeed("systemctl start paginas xvfb")
    machine.wait_for_open_port(8000)
    machine.wait_for_file("/tmp/.X11-unix/X99")

    with subtest("arranca con las fijadas y las opciones del config.py"):
        machine.succeed("systemctl start qb")
        machine.wait_until_succeeds("ls /run/user/1000/qutebrowser/ipc-*", timeout=120)
        time.sleep(5)
        config = machine.succeed("cat ~maltalef/.config/qutebrowser/config.py")
        assert "c.tabs.discard.enabled = True" in config, config

    # además de las fijadas está la de quickstart, que qutebrowser abre en su primer arranque (y se descarta también)
    with subtest("por inactividad: las de fondo se descartan, la visible no"):
        orden(":set tabs.discard.timeout 0.25")
        for p in "abc":
            abrir(p)
        machine.wait_until_succeeds("journalctl -u qb -o cat | grep -q '/a.html pasó de Active a Discarded (0.25 min'", timeout=60)
        machine.wait_until_succeeds("journalctl -u qb -o cat | grep -q '/b.html pasó de Active a Discarded (0.25 min'", timeout=60)
        time.sleep(20)
        assert not [l for l in descartes() if "/c.html" in l], descartes()

    with subtest("al volver a una descartada, se recarga"):
        assert pedidos("a") == 1 and pedidos("b") == 1
        # sin inactividad desde acá: c, que queda de fondo, se descarta después por memoria
        orden(":set tabs.discard.timeout 0")
        volver("a")
        assert pedidos("a") == 2 and pedidos("b") == 1

    with subtest("por memoria: de la que hace más que no se mira a la más reciente"):
        # c se dejó al volver a a; a, al abrir d; d, al abrir e (la visible)
        abrir("d")
        abrir("e")
        assert not descartadas("c") and not descartadas("d")
        orden(":set tabs.discard.memory_limit 1")
        machine.wait_until_succeeds("journalctl -u qb -o cat | grep -q 'no queda pestaña para descartar'", timeout=60)
        por_memoria = [m.group(1) for l in descartes() if "memoria:" in l and "a Discarded" in l
                       if (m := re.search(r"/(.)\.html", l))]
        assert por_memoria == ["c", "a", "d"], descartes()
        assert not descartadas("e"), descartes()
        orden(":set tabs.discard.memory_limit 0")

    with subtest("apagado no descarta; :tab-discard sí, a mano"):
        orden(":set tabs.discard.enabled false")
        orden(":set tabs.discard.timeout 0.1")
        abrir("f")
        time.sleep(20)
        assert not descartadas("e") and not descartadas("f"), descartes()
        orden(":tab-discard")
        machine.wait_until_succeeds("journalctl -u qb -o cat | grep -q '/e.html pasó de Active a Discarded (:tab-discard)'", timeout=30)
        assert not descartadas("f"), descartes()

    with subtest("las fijadas nunca, y sin errores"):
        # las URL de la sesión inicial, la de las fijadas
        with open("${paquete.sesion}") as f:
            fijadas = [t["history"][0]["url"] for t in json.load(f)["windows"][0]["tabs"]]
        assert fijadas
        assert not [l for l in descartes() for u in fijadas if f"descartar: {u} " in l], descartes()
        salida = machine.succeed("journalctl -u qb --no-pager -o cat")
        # (los Traceback de :adblock-update sin red son de qutebrowser)
        assert "components/descartar.py" not in salida, salida
        assert "setLifecycleState: failed" not in salida, salida
        machine.succeed("systemctl is-active qb")
  '';
}
