# Prueba de VM del llavero de maltalef en pirincho (home/maltalef/features/desktop/common/optional/llavero.nix):
# nix build .#checks.x86_64-linux.llavero
#
# Toma la unidad de usuario y el .service de D-Bus de pass-secret-service que genera su home-manager (las rutas son
# las de maltalef: el usuario de la VM se llama igual) y los pone en su home, con un gpg y un pass de prueba (una
# clave sin frase). Comprueba que el servicio no arranca solo, que org.freedesktop.secrets se activa por D-Bus en el
# primer pedido, y que secret-tool guarda (la clave por la entrada estándar), busca con --all, lee y borra, como lo
# usan las apps; que la entrada queda cifrada en secret_service/ del store, y que se lee de nuevo después de parar el
# servicio (lo vuelve a activar el pedido).
{ pkgs, outputs, ... }:
let
  pirincho = outputs.nixosConfigurations.pirincho;
  hm = pirincho.config.home-manager.users.maltalef;
  unidad = hm.xdg.configFile."systemd/user/pass-secret-service.service".source;
  dbus = hm.xdg.dataFile."dbus-1/services/org.freedesktop.secrets.service".source;
  gnupghome = hm.programs.gpg.homedir;
  store = hm.programs.password-store.settings.PASSWORD_STORE_DIR;
  pass = hm.programs.password-store.package;
in
pkgs.testers.runNixOSTest {
  name = "llavero";

  nodes.machine = {
    users.users.maltalef = {
      isNormalUser = true;
      uid = 1000;
    };
    environment.systemPackages = [ pass pkgs.gnupg pkgs.libsecret ];
  };

  testScript = ''
    def como(orden, **kw):
        return machine.succeed(
            "sudo -u maltalef env XDG_RUNTIME_DIR=/run/user/1000 "
            "DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus "
            "GNUPGHOME=${gnupghome} PASSWORD_STORE_DIR=${store} "
            f"sh -c '{orden}'", **kw)

    def falla(orden):
        machine.fail(
            "sudo -u maltalef env XDG_RUNTIME_DIR=/run/user/1000 "
            "DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus "
            f"sh -c '{orden}'")

    atributos = "servicio prueba servidor correo.example.invalid"

    machine.wait_for_unit("multi-user.target")

    with subtest("los archivos de home-manager, antes de que arranque el systemd del usuario"):
        machine.succeed(
            "sudo -u maltalef mkdir -p ~maltalef/.config/systemd/user ~maltalef/.local/share/dbus-1/services",
            "sudo -u maltalef ln -s ${unidad} ~maltalef/.config/systemd/user/pass-secret-service.service",
            "sudo -u maltalef ln -s ${dbus} ~maltalef/.local/share/dbus-1/services/org.freedesktop.secrets.service",
        )
        machine.succeed("loginctl enable-linger maltalef")
        machine.wait_for_unit("user@1000.service")

    with subtest("un gpg y un pass de prueba"):
        como("mkdir -p -m 700 $GNUPGHOME && gpg --batch --pinentry-mode loopback --passphrase \"\" "
             "--quick-gen-key \"prueba <prueba@example.invalid>\" default default never")
        fpr = como("gpg --with-colons --list-secret-keys | awk -F: \"/^fpr/ {print \\$10; exit}\"").strip()
        como(f"pass init {fpr}")

    with subtest("no arranca solo: lo activa el primer pedido por D-Bus"):
        falla("systemctl --user is-active pass-secret-service")
        como(f"printf %s secreto-de-prueba | secret-tool store --label=\"prueba (correo)\" {atributos} "
             "correo yo@example.invalid")
        como("systemctl --user is-active pass-secret-service")

    with subtest("lookup y search --all"):
        assert como(f"secret-tool lookup {atributos}").strip() == "secreto-de-prueba"
        busqueda = como(f"secret-tool search --all {atributos} 2>&1")
        assert "secret = secreto-de-prueba" in busqueda, busqueda
        assert "attribute.correo = yo@example.invalid" in busqueda, busqueda

    with subtest("cifrada en secret_service/ del store, y pass sigue igual"):
        como("ls $PASSWORD_STORE_DIR/secret_service/*/*.gpg")
        falla("grep -r secreto-de-prueba ${store}")
        como("echo hola | pass insert -m otra && test \"$(pass show otra)\" = hola")

    with subtest("después de pararlo, el pedido lo vuelve a activar y la lee del store"):
        como("systemctl --user stop pass-secret-service")
        falla("systemctl --user is-active pass-secret-service")
        assert como(f"secret-tool lookup {atributos}").strip() == "secreto-de-prueba"

    with subtest("clear"):
        como(f"secret-tool clear {atributos}")
        falla(f"secret-tool lookup {atributos}")
  '';
}
