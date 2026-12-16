# Prueba del perfil de energía de pirincho (hosts/common/optional/perfil-energia): nix build
# .#checks.x86_64-linux.perfil-energia
#
# prueba.py corre el servicio (perfil-energia.py) con un reloj, un /proc/stat, un dytc_lapmode y un Tctl de mentira
# contra el tlp-pd de pirincho en un bus de sistema propio, sin root ni polkit, con un tlp de mentira: los clientes
# (powerprofilesctl y tlpctl) hablan con tlp-pd, la carga con nice no cuenta, la propia sube a performance y baja a
# balanced, el regazo y el calor mandan power-saver (con su histéresis), elegir a mano (el Set de ActiveProfile, como
# waybar) aparta al servicio 30 minutos y otro elegido a mano en ese tiempo se anota y vuelve a empezar el plazo, un
# `tlp` de afuera se corrige, al arrancar dice qué sensores mira, y reiniciar el servicio retoma su pedido y pararlo
# lo suelta. La salida queda en $out.
{ pkgs, inputs, outputs }:
let
  pirincho = outputs.nixosConfigurations.pirincho;
  p = pirincho.pkgs;
  dir = ../hosts/common/optional/perfil-energia;
in
pkgs.runCommand "perfil-energia-prueba" { } ''
  export DBUS_DAEMON=${p.dbus}/bin/dbus-daemon
  export BUSCTL=${pirincho.config.systemd.package}/bin/busctl
  export GDBUS=${p.glib.bin}/bin/gdbus
  export POWERPROFILESCTL=${pirincho.config.perfilEnergia.powerprofilesctl}/bin/powerprofilesctl
  export TLPCTL=${pirincho.config.services.tlp.pd.package}/bin/tlpctl
  ${p.python3.interpreter} ${dir}/prueba.py ${dir}/perfil-energia.py \
    ${pirincho.config.services.tlp.pd.package}/bin/.tlp-pd-wrapped 2>&1 | tee salida
  test "''${PIPESTATUS[0]}" = 0
  cp salida $out
''
