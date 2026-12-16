"""La prueba de perfil-energia.py (checks.perfil-energia, checks/perfil-energia.nix).

Corre el Selector con un reloj de mentira y entradas de mentira (un /proc/stat de 16 hilos, el dytc_lapmode del
regazo y el Tctl de un hwmon) contra el tlp-pd de verdad, en un bus de sistema propio (dbus-daemon), con dos
cambios para que corra sin root: no pregunta a polkit y loguea a stderr. Su `tlp` es uno de mentira que anota el
perfil y se lo devuelve a tlp-pd con SyncProfile, como el de verdad. Elegir a mano es lo mismo que hacen waybar y
powerprofilesctl: el Set de ActiveProfile por D-Bus.

python3 prueba.py perfil-energia.py tlp-pd (el script de tlp-pd, con su #! de Python con pygobject); en el entorno,
DBUS_DAEMON, BUSCTL, GDBUS y los dos clientes, POWERPROFILESCTL y TLPCTL.
"""

import atexit
import importlib.util
import os
import subprocess
import sys
import tempfile
import time

TMP = tempfile.mkdtemp()
ESPECIE = importlib.util.spec_from_file_location('perfil_energia', sys.argv[1])
pe = importlib.util.module_from_spec(ESPECIE)
ESPECIE.loader.exec_module(pe)
BUSCTL = os.environ['BUSCTL']
DESTINO = pe.DESTINO
# el bus y tlp-pd, que se paran al terminar (si no, quien lee la salida los espera)
HIJOS: list[subprocess.Popen] = []
# lo que el servicio manda al journal, que también va a la salida
AVISOS: list[str] = []


def avisar(texto: str) -> None:
    AVISOS.append(texto)
    print(texto, flush=True)


pe.avisar = avisar


@atexit.register
def parar_hijos() -> None:
    for hijo in reversed(HIJOS):
        hijo.terminate()
        hijo.wait()


def arrancar_bus() -> None:
    conf = os.path.join(TMP, 'bus.conf')
    with open(conf, 'w', encoding='ascii') as f:
        f.write(f'''<!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-Bus Bus Configuration 1.0//EN"
 "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">
<busconfig>
  <type>system</type>
  <listen>unix:path={TMP}/bus</listen>
  <auth>EXTERNAL</auth>
  <policy context="default">
    <allow user="*"/>
    <allow own="*"/>
    <allow send_type="method_call"/>
    <allow send_type="signal"/>
    <allow send_type="method_return"/>
    <allow send_type="error"/>
    <allow receive_type="method_call"/>
    <allow receive_type="signal"/>
    <allow receive_type="method_return"/>
    <allow receive_type="error"/>
  </policy>
</busconfig>
''')
    HIJOS.append(subprocess.Popen([os.environ['DBUS_DAEMON'], f'--config-file={conf}', '--nofork']))
    os.environ['DBUS_SYSTEM_BUS_ADDRESS'] = f'unix:path={TMP}/bus'
    esperar(lambda: os.path.exists(f'{TMP}/bus'), 'el bus no arrancó')


def arrancar_tlppd() -> None:
    with open(sys.argv[2], encoding='utf-8') as f:
        s = f.read()
    for viejo, nuevo in [
        ('    if os.geteuid() != 0:\n', '    if False:\n'),
        ('logging.handlers.SysLogHandler(address="/dev/log", facility=LOG_DAEMON)', 'logging.StreamHandler()'),
        ('    def _check_polkit_auth(self, sender: str, action_id: str) -> bool:\n',
         '    def _check_polkit_auth(self, sender: str, action_id: str) -> bool:\n        return True\n'),
    ]:
        assert s.count(viejo) == 1, f'tlp-pd cambió: no encuentro {viejo!r}'
        s = s.replace(viejo, nuevo)
    tlppd = os.path.join(TMP, 'tlp-pd')
    with open(tlppd, 'w', encoding='utf-8') as f:
        f.write(s)
    os.chmod(tlppd, 0o755)

    # el tlp de mentira: anota y avisa a tlp-pd, como notify_profile_daemon de tlp
    os.makedirs(f'{TMP}/bin')
    with open(f'{TMP}/bin/tlp', 'w', encoding='ascii') as f:
        f.write(f'''#!/bin/sh
echo "$1" >> {TMP}/tlp.log
exec {os.environ['GDBUS']} call --system -d {DESTINO[0]} -o {DESTINO[1]} \\
  -m {DESTINO[2]}.SyncProfile "$1" false > /dev/null
''')
    os.chmod(f'{TMP}/bin/tlp', 0o755)
    os.environ['PATH'] = f'{TMP}/bin:' + os.environ['PATH']
    HIJOS.append(subprocess.Popen([tlppd]))
    esperar(lambda: activo() == 'balanced', 'tlp-pd no arrancó')


def busctl(*argumentos: str) -> str:
    return subprocess.run([BUSCTL, '--system', *argumentos], capture_output=True, text=True, check=False).stdout


def activo() -> str:
    try:
        return pe.TlpPd(BUSCTL).activo()
    except Exception:
        return ''


def a_mano(perfil: str) -> None:
    busctl('set-property', *DESTINO, 'ActiveProfile', 's', perfil)


def esperar(condicion, error: str, segundos: float = 10) -> None:
    hasta = time.monotonic() + segundos
    while not condicion():
        if time.monotonic() > hasta:
            raise AssertionError(error)
        time.sleep(0.05)


def corridas_de_tlp() -> int:
    try:
        with open(f'{TMP}/tlp.log', encoding='ascii') as f:
            return len(f.readlines())
    except OSError:
        return 0


class Mundo:
    """El reloj, la CPU (16 hilos a 100 Hz), el regazo y Tctl de mentira, y el Selector que los mira."""

    def __init__(self) -> None:
        self.t = 1000.0
        self.v = [0] * 10
        self.stat = f'{TMP}/stat'
        self.regazo = f'{TMP}/dytc_lapmode'
        os.makedirs(f'{TMP}/k10temp/hwmon7')
        self.tctl = f'{TMP}/k10temp/hwmon7/temp1_input'
        self.escribir(self.regazo, '0')
        self.temperatura(60)
        self.cpu(0, 0, 0)
        self.args = pe.argumentos(['--stat', self.stat, '--regazo', self.regazo, '--hwmon', f'{TMP}/k10temp',
                                   '--estado', f'{TMP}/pedido', '--busctl', BUSCTL])
        self.selector = self.nuevo_selector()
        self.historia: list[tuple[float, str]] = []

    def nuevo_selector(self) -> 'pe.Selector':
        carga = pe.Carga(self.stat, 64)
        return pe.Selector(self.args, pe.TlpPd(BUSCTL), carga, pe.lector_temperatura(self.args.hwmon, 'temp1_input'),
                           pe.lector_regazo(self.regazo))

    @staticmethod
    def escribir(ruta: str, texto: str) -> None:
        with open(ruta, 'w', encoding='ascii') as f:
            f.write(texto + '\n')

    def temperatura(self, grados: float) -> None:
        self.escribir(self.tctl, str(int(grados * 1000)))

    def en_regazo(self, si: bool) -> None:
        self.escribir(self.regazo, '1' if si else '0')

    def cpu(self, segundos: float, propia: float, nice: float) -> None:
        jiffies = segundos * 100 * 16
        user, system, con_nice = jiffies * propia * 0.7 / 100, jiffies * propia * 0.3 / 100, jiffies * nice / 100
        for i, x in ((0, user), (1, con_nice), (2, system), (3, jiffies - user - system - con_nice)):
            self.v[i] += round(x)
        self.escribir(self.stat, 'cpu  ' + ' '.join(map(str, self.v)) + '\ncpu0 0 0 0 0 0 0 0 0 0 0')

    def pasar(self, segundos: float, propia: float = 3, nice: float = 0, paso: float = 2) -> None:
        """Pasa el tiempo con esa carga, un paso del Selector cada `paso` s; anota cada cambio de perfil."""
        for _ in range(round(segundos / paso)):
            self.t += paso
            self.cpu(paso, propia, nice)
            s = self.selector
            antes = s.galleta
            s.paso(self.t)
            # tlp-pd aplica lo pedido con un tlp aparte: se espera a que llegue, como pasa entre dos pasos de verdad
            if s.galleta is not None and s.galleta != antes:
                esperar(lambda: activo() == s.pedido, f'tlp-pd no llegó a {s.pedido}')
            self.anotar()

    def anotar(self) -> None:
        perfil = activo()
        if not self.historia or self.historia[-1][1] != perfil:
            self.historia.append((self.t, perfil))

    def desde(self, t0: float) -> list[tuple[float, str]]:
        """Los cambios desde t0, con el tiempo relativo a t0."""
        return [(t - t0, p) for t, p in self.historia if t > t0]

    def perfil(self) -> str:
        return activo()


def comprobar(nombre: str, cierto: bool, detalle: object = '') -> None:
    print(('ok    ' if cierto else 'FALLA ') + nombre + (f': {detalle}' if detalle != '' else ''), flush=True)
    if not cierto:
        raise SystemExit(1)


def clientes() -> None:
    """powerprofilesctl (sólo el cliente, sin su daemon) y tlpctl de tlp-pd hablan con tlp-pd."""
    for nombre in ('POWERPROFILESCTL', 'TLPCTL'):
        cliente = os.environ[nombre]
        get = subprocess.run([cliente, 'get'], capture_output=True, text=True, check=False)
        lista = subprocess.run([cliente, 'list'], capture_output=True, text=True, check=False)
        comprobar(f'{os.path.basename(cliente)} get y list hablan con tlp-pd',
                  get.returncode == 0 and get.stdout.strip() == activo() and lista.returncode == 0
                  and all(p in lista.stdout for p in ('performance', 'balanced', 'power-saver')),
                  get.stdout + get.stderr + lista.stdout + lista.stderr)


def main() -> None:
    arrancar_bus()
    arrancar_tlppd()
    clientes()
    m = Mundo()

    # Al arrancar dice qué sensores mira, y uno que no está o no se mira no cuenta
    lineas = pe.sensores(m.args, pe.lector_temperatura(m.args.hwmon, 'temp1_input'), pe.lector_regazo(m.regazo))
    comprobar('al arrancar, los sensores que mira', lineas == [f'Tctl: 60 °C ({TMP}/k10temp/hwmon*/temp1_input)',
                                                               f'el regazo: {m.regazo} (no)'], lineas)
    sin = pe.argumentos(['--regazo', ''])
    lineas = pe.sensores(sin, pe.lector_temperatura(None, 'temp1_input'), pe.lector_regazo(sin.regazo))
    comprobar('sin sensor de Tctl ni del regazo: lo dice, y no los mira',
              lineas == ['Tctl: sin sensor (sensores.temperaturaCpu), no miro la temperatura',
                         'el regazo: no se detecta en este modelo, no lo miro'] and pe.lector_regazo('')() is None,
              lineas)
    lineas = pe.sensores(pe.argumentos(['--regazo', f'{TMP}/no-esta']), lambda: None, pe.lector_regazo(f'{TMP}/no-esta'))
    comprobar('con el archivo del regazo ausente, lo dice', lineas[1] == f'el regazo: no está {TMP}/no-esta, no lo miro',
              lineas)

    # La carga: el trabajo con nice no cuenta; el propio, sí
    m.pasar(4)
    comprobar('arranca en balanced, con su pedido en tlp-pd', m.perfil() == 'balanced' and m.selector.galleta)
    t0 = m.t
    m.pasar(80, propia=3, nice=95)
    comprobar('CPU al 98 %, 95 de ella con nice (los workers): sigue balanced', m.desde(t0) == [], m.desde(t0))
    t0 = m.t
    m.pasar(30, propia=80)
    cambios = m.desde(t0)
    comprobar('carga propia al 80 %: performance en menos de 16 s',
              cambios and cambios[0][1] == 'performance' and cambios[0][0] <= 16, cambios)
    t0 = m.t
    m.pasar(60, propia=25)
    comprobar('entre los umbrales (25 %): sigue performance', m.desde(t0) == [], m.desde(t0))
    t0 = m.t
    m.pasar(70, propia=3)
    cambios = m.desde(t0)
    comprobar('en reposo: balanced antes de 60 s', cambios and cambios[0][1] == 'balanced' and cambios[0][0] <= 60,
              cambios)

    # El regazo: entra al instante, manda sobre la carga, sale a los 30 s
    m.en_regazo(True)
    t0 = m.t
    m.pasar(40, propia=80)
    comprobar('en el regazo, aun con carga: power-saver en el primer paso',
              m.desde(t0) == [(2.0, 'power-saver')], m.desde(t0))
    m.en_regazo(False)
    t0 = m.t
    m.pasar(40, propia=80)
    cambios = m.desde(t0)
    comprobar('fuera del regazo, con carga: performance a los 30 s',
              cambios and cambios[0][1] == 'performance' and 30 <= cambios[0][0] <= 32, cambios)
    m.pasar(70, propia=3)

    # La temperatura: arriba de 90 °C por 30 s; entre 80 y 90 sigue; debajo de 80 por 30 s, sale
    m.temperatura(95)
    t0 = m.t
    m.pasar(40)
    cambios = m.desde(t0)
    comprobar('Tctl en 95 °C: power-saver a los 30 s', cambios and cambios[0][1] == 'power-saver'
              and 30 <= cambios[0][0] <= 32, cambios)
    m.temperatura(85)
    t0 = m.t
    m.pasar(60)
    comprobar('Tctl en 85 °C: sigue power-saver', m.desde(t0) == [], m.desde(t0))
    m.temperatura(70)
    t0 = m.t
    m.pasar(40)
    cambios = m.desde(t0)
    comprobar('Tctl en 70 °C: balanced a los 30 s', cambios and cambios[0][1] == 'balanced'
              and 30 <= cambios[0][0] <= 32, cambios)

    # A mano: tlp-pd suelta el pedido; por 30 min no se toca nada, aunque la carga pida otra cosa
    a_mano('power-saver')
    esperar(lambda: activo() == 'power-saver', 'tlp-pd no aplicó lo elegido a mano')
    m.anotar()
    t0 = m.t
    m.pasar(29 * 60, propia=80, paso=10)
    comprobar('elegido a mano power-saver, con carga: 29 min sin tocarlo',
              m.desde(t0) == [] and m.selector.galleta is None, m.desde(t0))
    m.pasar(70, propia=80, paso=10)
    cambios = m.desde(t0)
    comprobar('a los 30 min vuelve a elegir: performance', cambios and cambios[0][1] == 'performance'
              and 30 * 60 <= cambios[0][0] <= 30 * 60 + 10, cambios)

    # A mano el mismo que estaba: también cuenta
    a_mano('performance')
    t0 = m.t
    m.pasar(4, propia=80)
    comprobar('elegido a mano el mismo perfil: también se aparta', m.selector.a_mano_hasta is not None
              and m.selector.galleta is None and m.perfil() == 'performance')
    m.pasar(31 * 60, propia=3, paso=10)
    comprobar('y vuelve a los 30 min: balanced', m.perfil() == 'balanced' and m.selector.galleta is not None)

    # A mano otra vez dentro del plazo (el botón de waybar pasa los perfiles de a uno): cada cambio se anota y el plazo
    # empieza de nuevo. El primero, con powerprofilesctl.
    AVISOS.clear()
    subprocess.run([os.environ['POWERPROFILESCTL'], 'set', 'performance'], check=True)
    esperar(lambda: activo() == 'performance', 'powerprofilesctl set no llegó a tlp-pd')
    m.anotar()
    t0 = m.t
    m.pasar(10 * 60, propia=3, paso=10)
    a_mano('power-saver')
    esperar(lambda: activo() == 'power-saver', 'tlp-pd no aplicó lo elegido a mano')
    m.anotar()
    m.pasar(29 * 60, propia=3, paso=10)
    comprobar('otro perfil a mano a los 10 min: se anota y el plazo vuelve a empezar',
              m.perfil() == 'power-saver' and m.selector.galleta is None
              and AVISOS == ['performance a mano: no toco nada por 30 min',
                             'power-saver a mano: no toco nada por 30 min'], AVISOS)
    m.pasar(70, propia=3, paso=10)
    cambios = m.desde(t0)
    comprobar('y a los 30 min del último, balanced', cambios[-1][1] == 'balanced'
              and 40 * 60 <= cambios[-1][0] <= 40 * 60 + 10, cambios)

    # Un `tlp <perfil>` de afuera (tlp start al reiniciar tlp, o a mano por root): a los 30 s, otra vez lo pedido
    subprocess.run(['tlp', 'performance'], check=True)
    esperar(lambda: activo() == 'performance', 'el tlp de afuera no llegó a tlp-pd')
    m.anotar()
    t0 = m.t
    m.pasar(40)
    comprobar('tras un tlp performance de afuera, vuelve a balanced en 30 s', m.perfil() == 'balanced'
              and m.selector.a_mano_hasta is None, m.desde(t0))

    # Reiniciar el servicio: toma el pedido que dejó; pararlo lo suelta
    galleta = m.selector.galleta
    corridas = corridas_de_tlp()
    m.selector = m.nuevo_selector()
    m.pasar(10)
    comprobar('al reiniciarse toma su pedido, sin pedir otro ni correr tlp',
              m.selector.galleta == galleta and corridas_de_tlp() == corridas)
    m.selector.terminar()
    pedidos = pe.TlpPd(BUSCTL).pedidos()
    comprobar('al pararse suelta su pedido', pedidos == [] and not os.path.exists(f'{TMP}/pedido'), pedidos)
    print(f'{corridas_de_tlp()} corridas de tlp: ' + ' '.join(p for _, p in m.historia))


if __name__ == '__main__':
    main()
