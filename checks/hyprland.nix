# Prueba de VM del Hyprland de pirincho: nix build .#checks.x86_64-linux.hyprland
#
# Levanta el mismo Hyprland y el mismo plugin que pirincho (los toma de nixosConfigurations.pirincho, no los
# reconstruye) sobre virtio-gpu, con el mesa del sistema en /run/opengl-driver: el caso que crasheaba cuando
# Hyprland salía de un input con otra glibc. Comprueba que arranca sin errores del cargador de mesa, que el
# plugin split-monitor-workspaces carga y que sus dispatchers son válidos, y que con monitores headless desenchufados y
# reenchufados (también con el panel apagado y vuelto a prender, y con dos externos por turno) cada monitor sigue con su
# rango de workspaces, y que uno que pasa a espejar a otro deja el suyo y lo recupera, con sus ventanas, al dejar de
# espejar. Y la configuración de maltalef en pirincho:
# el hyprland.conf pasa --verify-config (curvas, animaciones con su estilo, reglas de capas), y hyprlock bloquea con
# su hyprlock.conf sin errores de configuración. Con hyprlock arriba y la pantalla apagada (dpms off), una tecla o el mouse
# la prenden, con los misc:key_press_enables_dpms y mouse_move_enables_dpms de maltalef.
{ pkgs, outputs, ... }:
let
  pirincho = outputs.nixosConfigurations.pirincho;
  plugin = pirincho.pkgs.split-monitor-workspaces;
  hm = pirincho.config.home-manager.users.maltalef;
  confMaltalef = hm.xdg.configFile."hypr/hyprland.conf".source;
  confHyprlock = hm.xdg.configFile."hypr/hyprlock.conf".source;
  hyprlock = hm.programs.hyprlock.package;
  misc = hm.wayland.windowManager.hyprland.settings.misc;
  confConErrores = pkgs.writeText "con-errores.conf" ''
    animation = windowsIn, 1, 2, default, popon
    layerrule = no_animx on, match:namespace ^(x)$
    animation = fadeIn, 1, 2, no-existe
  '';

  conf = pkgs.writeText "hyprland.conf" ''
    exec-once = ${pirincho.pkgs.hypr-merge-rogues}/bin/hypr-merge-rogues
    plugin = ${plugin}/lib/libsplit-monitor-workspaces.so
    plugin {
      split-monitor-workspaces {
        count = 10
      }
    }
    misc {
      disable_hyprland_logo = true
      key_press_enables_dpms = ${pkgs.lib.boolToString misc.key_press_enables_dpms}
      mouse_move_enables_dpms = ${pkgs.lib.boolToString misc.mouse_move_enables_dpms}
    }
  '';

  # hyprctl como alice, contra la única instancia (-i 0: sin HYPRLAND_INSTANCE_SIGNATURE no la busca).
  # Sin binds del plugin en la config: se parsea antes de cargar el .so y darían «Invalid dispatcher».
  hyprctl = "sudo -u alice env XDG_RUNTIME_DIR=/run/user/1000 hyprctl -i 0";
in
pkgs.testers.runNixOSTest {
  name = "hyprland";

  nodes.machine = {
    programs.hyprland = {
      enable = true;
      package = pirincho.config.programs.hyprland.package;
      portalPackage = pirincho.config.programs.hyprland.portalPackage;
    };

    users.users.alice = {
      isNormalUser = true;
      uid = 1000;
    };
    services.getty.autologinUser = "alice";
    # Hyprland en la tty1 al entrar alice, como lo arranca la sesión de verdad (sin el login shell de zsh)
    programs.bash.loginShellInit = ''
      if [ "$(tty)" = /dev/tty1 ]; then
        exec Hyprland --config ${conf} > /tmp/hyprland.log 2>&1
      fi
    '';

    # Sin virgl: mesa cae a render por software, pero el camino de carga del driver es el mismo
    virtualisation.qemu.options = [ "-vga none -device virtio-gpu-pci" ];
    virtualisation.memorySize = 2048;

    security.pam.services.hyprlock = { };
    # un mouse de verdad para Hyprland (uinput, por libinput): el mouse_move de QEMU no le llega
    programs.ydotool.enable = true;
    environment.systemPackages = [ pkgs.foot pkgs.jq ];
  };

  testScript = ''
    import json
    import time

    machine.wait_for_unit("multi-user.target")

    with subtest("Hyprland arranca con el mesa del sistema"):
        try:
            machine.wait_until_succeeds("${hyprctl} version", timeout=180)
        finally:
            # si no levanta, que el log diga por qué
            print(machine.execute(
                "ls -la /dev/dri /run/user/1000/hypr/*; tail -n 60 /tmp/hyprland.log; "
                + "${hyprctl} version 2>&1; echo rc=$?; "
                + "grep -iE 'plugin|error|socket' /run/user/1000/hypr/*/hyprland.log | tail -n 40"
            )[1])
        print(machine.succeed("${hyprctl} version"))
        # no `log`: es el logger del driver
        registro = machine.succeed("cat /tmp/hyprland.log")
        assert "MESA-LOADER" not in registro, registro
        assert "GLIBC_" not in registro, registro

    with subtest("el plugin carga"):
        plugins = machine.succeed("${hyprctl} plugin list")
        print(plugins)
        assert "split-monitor-workspaces" in plugins, plugins
        errores = machine.succeed("${hyprctl} configerrors").strip()
        assert errores == "", errores

    with subtest("split-workspace es un dispatcher válido"):
        salida = machine.succeed("${hyprctl} dispatch split-workspace 2").strip()
        assert salida == "ok", salida
        machine.wait_until_succeeds("${hyprctl} activeworkspace | grep -q 'workspace ID 2 '")
        # control: un dispatcher que no existe sí falla
        _, salida = machine.execute("${hyprctl} dispatch no-existe 1")
        assert "Invalid dispatcher" in salida, salida

    # Un monitor headless hace de externo: al sacarlo, sus workspaces vacíos se van y las ventanas de los otros pasan a
    # la misma posición del que queda (12 -> 2), así la barra ve sólo del 1 al 10; al volver, tiene sus 10 y sus ventanas.
    def workspaces():
        return json.loads(machine.succeed("${hyprctl} workspaces -j | jq -c '[.[] | select(.id > 0) | [.id, .monitor]] | sort'"))

    def clientes():
        return json.loads(machine.succeed("${hyprctl} clients -j | jq -c '[.[] | [.class, .workspace.id]] | sort'"))

    def esperar(f, esperado, segundos):
        for _ in range(segundos * 5):
            if f() == esperado:
                return
            time.sleep(0.2)
        assert f() == esperado, f()

    solo = [[i, "Virtual-1"] for i in range(1, 11)]
    con_ext = solo + [[i, "EXT"] for i in range(11, 21)]

    with subtest("al sacar un monitor, sus workspaces se van y sus ventanas se mudan"):
        machine.wait_until_succeeds("pgrep -f bin/hypr-merge-rogues", timeout=30)
        machine.succeed("${hyprctl} output create headless EXT")
        esperar(workspaces, con_ext, 30)
        machine.succeed("${hyprctl} dispatch focusmonitor EXT")
        for ws, clase in [(2, "dos"), (5, "cinco")]:
            machine.succeed(f"${hyprctl} dispatch split-workspace {ws}")
            machine.succeed(f"${hyprctl} dispatch exec 'foot --app-id={clase}'")
            machine.wait_until_succeeds(f"${hyprctl} clients | grep -q 'class: {clase}'", timeout=60)
        machine.succeed("${hyprctl} dispatch split-workspace 3")
        assert clientes() == [["cinco", 15], ["dos", 12]], clientes()
        # el script re-snapshotea medio segundo después de monitoradded
        machine.sleep(2)

        machine.succeed("${hyprctl} output remove EXT")
        esperar(workspaces, solo, 10)
        assert clientes() == [["cinco", 5], ["dos", 2]], clientes()

        machine.succeed("${hyprctl} output create headless EXT")
        esperar(clientes, [["cinco", 15], ["dos", 12]], 30)
        assert workspaces() == con_ext, workspaces()

        # sin ventanas en el externo
        machine.succeed("${hyprctl} dispatch closewindow class:dos; ${hyprctl} dispatch closewindow class:cinco")
        esperar(clientes, [], 10)
        machine.succeed("${hyprctl} output remove EXT")
        esperar(workspaces, solo, 10)

    # El plugin le da a cada monitor una prioridad (el orden de los rangos) y la borra al desmapearlo. Con size() como
    # prioridad nueva, después de un borrado dos monitores tomaban la misma y el que se mapeaba último se llevaba los
    # workspaces del otro: al reenchufar el externo, éste se quedaba con el 1-10 y el panel con el 11 (en su barra, dos
    # «1» más adelante). El parche del overlay da la menor libre.
    def panel_apagado():
        return machine.succeed("${hyprctl} monitors all -j | jq -r '.[] | select(.name == \"Virtual-1\") | .disabled'").strip()

    # Hyprland aplica las reglas de monitor antes del próximo cuadro, y la VM quieta no dibuja ninguno: una ventana que
    # se abre y se cierra lo fuerza
    def regla_monitor(regla):
        machine.succeed(f"${hyprctl} keyword monitor {regla}")
        machine.succeed("${hyprctl} dispatch exec 'foot --app-id=cuadro'")
        machine.wait_until_succeeds("${hyprctl} clients | grep -q 'class: cuadro'", timeout=60)
        machine.succeed("${hyprctl} dispatch closewindow class:cuadro")
        esperar(lambda: [c for c in clientes() if c[0] == "cuadro"], [], 10)

    with subtest("con el panel apagado y vuelto a prender, el externo reenchufado vuelve a su rango"):
        machine.succeed("${hyprctl} output create headless EXT")
        esperar(workspaces, con_ext, 30)
        regla_monitor("Virtual-1,disable")
        esperar(panel_apagado, "true", 10)
        regla_monitor("Virtual-1,preferred,auto,1")
        esperar(panel_apagado, "false", 10)
        esperar(workspaces, con_ext, 30)
        machine.succeed("${hyprctl} output remove EXT")
        esperar(workspaces, solo, 10)
        machine.succeed("${hyprctl} output create headless EXT")
        esperar(workspaces, con_ext, 30)
        machine.succeed("${hyprctl} output remove EXT")
        esperar(workspaces, solo, 10)

    # Sin ninguna salida, Hyprland pone el monitor FALLBACK. Si el plugin lo mapea, toma la prioridad 0 y el panel que
    # vuelve queda corrido un rango (con el 11-20, o el 21-30 si el externo volvió antes).
    with subtest("con el panel apagado y el externo desenchufado, el panel vuelve con su rango"):
        machine.succeed("${hyprctl} output create headless EXT")
        esperar(workspaces, con_ext, 30)
        regla_monitor("Virtual-1,disable")
        esperar(panel_apagado, "true", 10)
        machine.succeed("${hyprctl} output remove EXT")
        regla_monitor("Virtual-1,preferred,auto,1")
        esperar(panel_apagado, "false", 10)
        esperar(workspaces, solo, 30)
        machine.succeed("${hyprctl} output create headless EXT")
        esperar(workspaces, con_ext, 30)
        machine.succeed("${hyprctl} output remove EXT")
        esperar(workspaces, solo, 10)

    with subtest("dos externos desenchufados y reenchufados por turno siguen cada uno con su rango"):
        dos_ext = solo + [[i, "A"] for i in range(11, 21)] + [[i, "B"] for i in range(21, 31)]
        machine.succeed("${hyprctl} output create headless A")
        machine.succeed("${hyprctl} output create headless B")
        esperar(workspaces, sorted(dos_ext), 30)
        for nombre in ["A", "B"]:
            machine.succeed(f"${hyprctl} output remove {nombre}")
            machine.succeed(f"${hyprctl} output create headless {nombre}")
            esperar(workspaces, sorted(dos_ext), 30)
        machine.succeed("${hyprctl} output remove A; ${hyprctl} output remove B")
        esperar(workspaces, solo, 10)

    # Un monitor que pasa a espejar a otro no se desenchufa: Hyprland muda sus workspaces al panel sin ningún evento IPC.
    # El parche del overlay lo desmapea y avisa a hypr-merge-rogues, que muda sus ventanas (21 -> 1) y las devuelve al
    # dejar de espejar, o cuando el monitor espejado se desenchufa y el espejo vuelve a ser un monitor más. El script
    # va atrás de los eventos (cada monitoradded duerme), así que a las ventanas se les da un minuto.
    def activo(monitor):
        return int(machine.succeed(f"${hyprctl} monitors -j | jq '.[] | select(.name == \"{monitor}\") | .activeWorkspace.id'"))

    with subtest("un monitor que espeja a otro deja sus workspaces y sus ventanas vuelven al dejar de espejar"):
        dos_ext = sorted(solo + [[i, "A"] for i in range(11, 21)] + [[i, "B"] for i in range(21, 31)])
        espejando = sorted(solo + [[i, "A"] for i in range(11, 21)])
        machine.succeed("${hyprctl} output create headless A")
        machine.succeed("${hyprctl} output create headless B")
        esperar(workspaces, dos_ext, 30)
        machine.succeed("${hyprctl} dispatch focusmonitor B")
        machine.succeed("${hyprctl} dispatch split-workspace 1")
        machine.succeed("${hyprctl} dispatch exec 'foot --app-id=espejo'")
        machine.wait_until_succeeds("${hyprctl} clients | grep -q 'class: espejo'", timeout=60)
        assert clientes() == [["espejo", 21]], clientes()
        machine.succeed("${hyprctl} dispatch focusmonitor Virtual-1")

        regla_monitor("B,preferred,auto,1,mirror,A")
        esperar(workspaces, espejando, 30)
        esperar(clientes, [["espejo", 1]], 60)
        regla_monitor("B,preferred,auto,1")
        esperar(workspaces, dos_ext, 30)
        esperar(clientes, [["espejo", 21]], 60)

        # con el foco en B, su workspace activo quedaba como el activo del panel (el 21 entre el 1-10)
        machine.succeed("${hyprctl} dispatch focusmonitor B")
        assert activo("B") == 21, activo("B")
        regla_monitor("B,preferred,auto,1,mirror,A")
        esperar(workspaces, espejando, 30)
        assert activo("Virtual-1") == 1, activo("Virtual-1")
        esperar(clientes, [["espejo", 1]], 60)

        # el espejado se desenchufa: B deja de espejar antes de que A suelte su rango, y vuelve al 21-30
        machine.succeed("${hyprctl} output remove A")
        esperar(workspaces, sorted(solo + [[i, "B"] for i in range(21, 31)]), 30)
        esperar(clientes, [["espejo", 21]], 60)

        machine.succeed("${hyprctl} dispatch closewindow class:espejo")
        esperar(clientes, [], 10)
        machine.succeed("${hyprctl} keyword monitor B,preferred,auto,1; ${hyprctl} output remove B")
        esperar(workspaces, solo, 10)

    # --verify-config mira las curvas, el estilo de cada animación y el efecto de cada layerrule (hyprctl keyword no:
    # a un estilo que no existe le dice ok). Con un XDG_RUNTIME_DIR propio, no el de la instancia que corre; sale con
    # 1 si hay errores.
    def verificar(conf):
        _, salida = machine.execute(
            "install -d -o alice -m 700 /tmp/verificar && cd /tmp/verificar && "
            + f"sudo -u alice env XDG_RUNTIME_DIR=/tmp/verificar Hyprland --verify-config --config {conf} 2>&1"
        )
        assert "Config parsing result" in salida, salida
        return [l for l in salida.splitlines() if l.startswith("Config error")]

    with subtest("el hyprland.conf de maltalef en pirincho parsea"):
        # sin cargar el plugin: sus dispatchers dan «Invalid dispatcher», lo demás no puede dar error
        errores = [l for l in verificar("${confMaltalef}") if 'requested "split-' not in l]
        assert errores == [], errores
        # control: un estilo, un efecto y una curva que no existen sí dan error
        errores = verificar("${confConErrores}")
        assert len(errores) == 3, errores

    with subtest("hyprlock bloquea con su hyprlock.conf, sin errores de configuración"):
        machine.succeed("${hyprctl} dispatch exec '${hyprlock}/bin/hyprlock -c ${confHyprlock} > /tmp/hyprlock.log 2>&1'")
        machine.wait_until_succeeds("grep -q 'onLockLocked called' /tmp/hyprlock.log", timeout=60)
        registro = machine.succeed("cat /tmp/hyprlock.log")
        assert "Config has errors" not in registro, registro
        assert "does not exist" not in registro, registro

    # Con los misc:*_enables_dpms de maltalef, Hyprland prende la pantalla con una tecla o el mouse por su cuenta, sin el
    # on-resume de hypridle (que se pierde si un inhibit vuelve a 0 estando idle). Con hyprlock arriba, como en pirincho.
    def dpms():
        return machine.succeed("${hyprctl} monitors -j | jq -r '.[0].dpmsStatus'").strip()

    def apagar():
        machine.succeed("${hyprctl} dispatch dpms off")
        esperar(dpms, "false", 10)

    def tecla():
        machine.send_key("shift")

    def mouse():
        machine.succeed("YDOTOOL_SOCKET=/run/ydotoold/socket ydotool mousemove -x 20 -y 20")

    with subtest("con hyprlock arriba, una tecla o el mouse prenden la pantalla"):
        machine.wait_for_unit("ydotoold.service")
        # con el valor del hyprland.conf de maltalef
        for entrada in [tecla, mouse]:
            apagar()
            entrada()
            esperar(dpms, "true", 10)

        # control: sin la opción, no la prenden
        for opcion, entrada in [("key_press_enables_dpms", tecla), ("mouse_move_enables_dpms", mouse)]:
            machine.succeed(f"${hyprctl} keyword misc:{opcion} false")
            apagar()
            entrada()
            machine.sleep(2)
            assert dpms() == "false", opcion
            machine.succeed(f"${hyprctl} keyword misc:{opcion} true")
            machine.succeed("${hyprctl} dispatch dpms on")
  '';
}
