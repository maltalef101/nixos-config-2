"""Elegir solo el perfil de energía de tlp según el uso, y no según el enchufe.

Lo pide a tlp-pd (la interfaz de power-profiles-daemon que trae tlp) con HoldProfile, por busctl, y tlp-pd lo aplica
con `tlp <perfil>`. Elige:

- power-saver en el regazo (dytc_lapmode del ThinkPad en 1) o con el CPU caliente (Tctl arriba de --temperatura-alta
  durante --temperatura-segundos); vuelve cuando deja el regazo (--regazo-salida segundos) y Tctl queda debajo de
  --temperatura-baja durante --temperatura-segundos. Manda sobre la carga;
- performance cuando la CPU propia (user + system de /proc/stat, sin la columna nice: el trabajo con nice no cuenta)
  pasa de --carga-alta % de media en --carga-alta-segundos;
- balanced cuando queda debajo de --carga-baja % de media en --carga-baja-segundos. Entre los dos umbrales, sigue el
  que estaba.

Elegir un perfil a mano (waybar, powerprofilesctl set) hace que tlp-pd suelte todos los pedidos: al ver que el suyo no
está, éste no toca nada durante --a-mano minutos; otro perfil elegido a mano en ese tiempo se anota y el plazo empieza
otra vez. Al pararlo, suelta su pedido, y tlp-pd vuelve al último perfil elegido a mano (o al de arranque de tlp).
Cada cambio va al journal, y al arrancar, qué sensores mira.
"""

import argparse
import glob
import json
import os
import signal
import subprocess
import sys
import time
from collections import deque
from typing import Callable, Optional

APLICACION = 'perfil-energia'
DESTINO = ['org.freedesktop.UPower.PowerProfiles', '/org/freedesktop/UPower/PowerProfiles',
           'org.freedesktop.UPower.PowerProfiles']
# si tlp-pd dice otro perfil que el pedido pasado este tiempo (tlp se reinició, o un `tlp <perfil>`), se pide de nuevo
_REAFIRMAR_SEGUNDOS = 30


def ahora() -> float:
    """Segundos desde el arranque, con lo suspendido: los 30 minutos a mano son de reloj, no de uso."""
    return time.clock_gettime(time.CLOCK_BOOTTIME)


def avisar(texto: str) -> None:
    print(texto, flush=True)


class Carga:
    """La CPU propia (user + system, sin nice) de /proc/stat, en medias por ventanas de tiempo."""

    def __init__(self, ruta: str, guardar: float) -> None:
        self.ruta = ruta
        self.guardar = guardar
        self.muestras: deque[tuple[float, int, int]] = deque()

    def leer(self, t: float) -> None:
        with open(self.ruta, encoding='ascii') as f:
            campos = f.readline().split()
        # cpu user nice system idle iowait irq softirq steal (guest y guest_nice ya están en user y nice)
        v = [int(x) for x in campos[1:9]]
        self.muestras.append((t, v[0] + v[2], sum(v)))
        while len(self.muestras) > 2 and self.muestras[1][0] <= t - self.guardar:
            self.muestras.popleft()

    def media(self, t: float, segundos: float) -> Optional[float]:
        """El porcentaje ocupado de los últimos `segundos`, o None si todavía no hay tanta historia."""
        previa = None
        for m in self.muestras:
            if m[0] > t - segundos:
                break
            previa = m
        _, ocupada, total = self.muestras[-1]
        if previa is None or total == previa[2]:
            return None
        return 100 * (ocupada - previa[1]) / (total - previa[2])


class Elector:
    """Qué perfil va, con la carga, la temperatura y el regazo de cada momento. Sin efectos: se prueba solo."""

    def __init__(self, a: argparse.Namespace) -> None:
        self.a = a
        self.regazo = False
        self.caliente = False
        self.perfil = 'balanced'
        self._desde: dict[str, float] = {}

    def _sostenido(self, clave: str, cierto: bool, t: float, segundos: float) -> bool:
        """Si `cierto` vale, sin cortarse, desde hace `segundos` o más."""
        if not cierto:
            self._desde.pop(clave, None)
            return False
        return t - self._desde.setdefault(clave, t) >= segundos

    def elegir(self, t: float, carga: Carga, temperatura: Optional[float], regazo: Optional[bool]) -> tuple[str, str]:
        a = self.a
        if regazo:
            self.regazo = True
        if self._sostenido('fuera del regazo', regazo is False, t, a.regazo_salida):
            self.regazo = False
        if self._sostenido('caliente', temperatura is not None and temperatura > a.temperatura_alta, t,
                           a.temperatura_segundos):
            self.caliente = True
        if self._sostenido('fresca', temperatura is not None and temperatura < a.temperatura_baja, t,
                           a.temperatura_segundos):
            self.caliente = False

        alta = carga.media(t, a.carga_alta_segundos)
        baja = carga.media(t, a.carga_baja_segundos)
        if self.regazo or self.caliente:
            self.perfil = 'power-saver'
            motivo = 'en el regazo' if self.regazo else f'Tctl arriba de {a.temperatura_alta:g} °C'
        elif alta is not None and alta > a.carga_alta:
            self.perfil = 'performance'
            motivo = f'carga propia {alta:.1f} % en {a.carga_alta_segundos:g} s'
        elif (baja is not None and baja < a.carga_baja) or self.perfil == 'power-saver':
            self.perfil = 'balanced'
            motivo = f'carga propia {baja:.1f} % en {a.carga_baja_segundos:g} s' if baja is not None else 'sin historia'
        else:
            motivo = 'entre los umbrales: sigue' if baja is not None else 'recién empieza: sigue'
        return self.perfil, motivo


class TlpPd:
    """tlp-pd por busctl. Un perfil se pide con HoldProfile y se suelta con ReleaseProfile; elegirlo a mano (Set de
    ActiveProfile) suelta todos los pedidos."""

    def __init__(self, busctl: str) -> None:
        self.busctl = busctl

    def _llamar(self, *argumentos: str) -> dict:
        r = subprocess.run([self.busctl, '--system', '--json=short', *argumentos], capture_output=True, text=True,
                           timeout=15, check=True)
        return json.loads(r.stdout)

    def activo(self) -> str:
        return self._llamar('get-property', *DESTINO, 'ActiveProfile')['data']

    def pedidos(self) -> list[dict[str, str]]:
        datos = self._llamar('get-property', *DESTINO, 'ActiveProfileHolds')['data']
        return [{k: v['data'] for k, v in pedido.items()} for pedido in datos]

    def pedir(self, perfil: str, motivo: str) -> int:
        return self._llamar('call', *DESTINO, 'HoldProfile', 'sss', perfil, motivo, APLICACION)['data'][0]

    def soltar(self, galleta: int) -> None:
        subprocess.run([self.busctl, '--system', 'call', *DESTINO, 'ReleaseProfile', 'u', str(galleta)],
                       capture_output=True, timeout=15, check=False)


class Selector:
    """Lleva el perfil elegido a tlp-pd, y se aparta cuando alguien elige uno a mano."""

    def __init__(self, a: argparse.Namespace, tlppd: TlpPd, carga: Carga, temperatura: Callable[[], Optional[float]],
                 regazo: Callable[[], Optional[bool]]) -> None:
        self.a = a
        self.tlppd = tlppd
        self.carga = carga
        self.temperatura = temperatura
        self.regazo = regazo
        self.elector = Elector(a)
        self.galleta: Optional[int] = None
        self.pedido: Optional[str] = None
        self.desde = 0.0
        self.a_mano_hasta: Optional[float] = None
        self.a_mano_perfil: Optional[str] = None
        # el pedido de una vuelta anterior (un reinicio del servicio), si tlp-pd todavía lo tiene
        try:
            with open(a.estado, encoding='ascii') as f:
                galleta, perfil = f.read().split()
            if any(p['ApplicationId'] == APLICACION and p['Profile'] == perfil for p in tlppd.pedidos()):
                self.galleta, self.pedido = int(galleta), perfil
        except (OSError, ValueError, subprocess.SubprocessError):
            pass

    def _guardar(self) -> None:
        if self.galleta is None:
            try:
                os.remove(self.a.estado)
            except OSError:
                pass
            return
        with open(self.a.estado, 'w', encoding='ascii') as f:
            f.write(f'{self.galleta} {self.pedido}\n')

    def _pedir(self, perfil: str, motivo: str, t: float) -> None:
        # primero el nuevo y después soltar el viejo: sin pedidos, tlp-pd pondría un momento el elegido a mano
        galleta = self.tlppd.pedir(perfil, motivo)
        if self.galleta is not None:
            self.tlppd.soltar(self.galleta)
        self.galleta, self.pedido, self.desde = galleta, perfil, t
        self._guardar()
        avisar(f'{perfil}: {motivo}')

    def _a_mano(self, perfil: str, t: float) -> None:
        self.a_mano_perfil = perfil
        self.a_mano_hasta = t + 60 * self.a.a_mano
        avisar(f'{perfil} a mano: no toco nada por {self.a.a_mano:g} min')

    def paso(self, t: float) -> None:
        self.carga.leer(t)
        perfil, motivo = self.elector.elegir(t, self.carga, self.temperatura(), self.regazo())

        if self.galleta is not None and not any(p['ApplicationId'] == APLICACION for p in self.tlppd.pedidos()):
            self.galleta = None
            self._guardar()
            self._a_mano(self.tlppd.activo(), t)
        if self.a_mano_hasta is not None:
            # otro perfil elegido a mano mientras tanto (waybar los pasa de a uno): se anota y el plazo empieza otra vez.
            # El mismo perfil elegido otra vez no se ve: sin pedidos, tlp-pd no cambia nada que se pueda mirar.
            activo = self.tlppd.activo()
            if activo != self.a_mano_perfil:
                self._a_mano(activo, t)
            if t < self.a_mano_hasta:
                return
            self.a_mano_hasta = None
            avisar('se terminó lo elegido a mano')

        if self.galleta is None or perfil != self.pedido:
            self._pedir(perfil, motivo, t)
        elif t - self.desde >= _REAFIRMAR_SEGUNDOS and self.tlppd.activo() != perfil:
            self._pedir(perfil, f'{motivo} (otra vez: tlp-pd decía otro)', t)

    def terminar(self) -> None:
        if self.galleta is not None:
            self.tlppd.soltar(self.galleta)
            self.galleta = None
            self._guardar()


def lector_temperatura(hwmon: Optional[str], entrada: str) -> Callable[[], Optional[float]]:
    """Tctl en °C, del directorio hwmon del dispositivo (su hwmonN cambia entre arranques), o None."""
    def leer() -> Optional[float]:
        if hwmon is None:
            return None
        for ruta in glob.glob(os.path.join(hwmon, 'hwmon*', entrada)):
            try:
                with open(ruta, encoding='ascii') as f:
                    return int(f.read()) / 1000
            except (OSError, ValueError):
                pass
        return None
    return leer


def lector_regazo(ruta: Optional[str]) -> Callable[[], Optional[bool]]:
    """dytc_lapmode del ThinkPad (lo calcula el firmware): True en el regazo, None si no está o no se mira."""
    def leer() -> Optional[bool]:
        if not ruta:
            return None
        try:
            with open(ruta, encoding='ascii') as f:
                return f.read().strip() == '1'
        except OSError:
            return None
    return leer


def sensores(a: argparse.Namespace, temperatura: Callable[[], Optional[float]],
             regazo: Callable[[], Optional[bool]]) -> list[str]:
    """Qué mira, para el journal al arrancar: un sensor que no está no cuenta, y tiene que verse."""
    t = temperatura()
    if a.hwmon is None:
        lineas = ['Tctl: sin sensor (sensores.temperaturaCpu), no miro la temperatura']
    elif t is None:
        lineas = [f'Tctl: no puedo leer {a.hwmon}/hwmon*/{a.entrada}, no miro la temperatura hasta que se pueda']
    else:
        lineas = [f'Tctl: {t:g} °C ({a.hwmon}/hwmon*/{a.entrada})']
    r = regazo()
    if not a.regazo:
        lineas.append('el regazo: no se detecta en este modelo, no lo miro')
    elif r is None:
        lineas.append(f'el regazo: no está {a.regazo}, no lo miro')
    else:
        lineas.append(f'el regazo: {a.regazo} ({"en el regazo" if r else "no"})')
    return lineas


def argumentos(lista: Optional[list[str]] = None) -> argparse.Namespace:
    p = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    p.add_argument('--intervalo', type=float, default=2)
    p.add_argument('--carga-alta', type=float, default=40)
    p.add_argument('--carga-alta-segundos', type=float, default=15)
    p.add_argument('--carga-baja', type=float, default=15)
    p.add_argument('--carga-baja-segundos', type=float, default=60)
    p.add_argument('--temperatura-alta', type=float, default=90)
    p.add_argument('--temperatura-baja', type=float, default=80)
    p.add_argument('--temperatura-segundos', type=float, default=30)
    p.add_argument('--regazo-salida', type=float, default=30)
    p.add_argument('--a-mano', type=float, default=30, help='minutos')
    p.add_argument('--hwmon', help='el directorio hwmon del sensor del CPU (el que contiene hwmonN)')
    p.add_argument('--entrada', default='temp1_input')
    p.add_argument('--regazo', default='/sys/devices/platform/thinkpad_acpi/dytc_lapmode')
    p.add_argument('--stat', default='/proc/stat')
    p.add_argument('--estado', default='/run/perfil-energia/pedido')
    p.add_argument('--busctl', default='busctl')
    return p.parse_args(lista)


def main() -> None:
    a = argumentos()
    carga = Carga(a.stat, max(a.carga_alta_segundos, a.carga_baja_segundos) + 2 * a.intervalo)
    temperatura, regazo = lector_temperatura(a.hwmon, a.entrada), lector_regazo(a.regazo)
    for linea in sensores(a, temperatura, regazo):
        avisar(linea)
    selector = Selector(a, TlpPd(a.busctl), carga, temperatura, regazo)

    def salir(*_) -> None:
        selector.terminar()
        sys.exit(0)
    signal.signal(signal.SIGTERM, salir)
    signal.signal(signal.SIGINT, salir)

    fallando = False
    while True:
        try:
            selector.paso(ahora())
            fallando = False
        except (OSError, ValueError, KeyError, subprocess.SubprocessError) as e:
            # tlp-pd todavía no está, o se reinicia: se sigue intentando
            if not fallando:
                avisar(f'no pude hablar con tlp-pd: {e}')
            fallando = True
        time.sleep(a.intervalo)


if __name__ == '__main__':
    main()
