"""Descartar solas las pestañas de fondo que no se usan.

Componente propio del qutebrowser de maltalef: paquete.nix lo copia a qutebrowser/components/ (qutebrowser carga
solo todo lo que hay ahí, después de crear la aplicación) y suma sus opciones, tabs.discard.*, a configdata.yml
(descartar.yml), así que se cambian con :set como cualquier otra.

Usa el ciclo de vida de las páginas de QtWebEngine (QWebEnginePage.LifecycleState): una pestaña de fondo pasa a
Frozen (no corre JavaScript, sigue en memoria) y de ahí, si QtWebEngine lo recomienda (recommendedState), a
Discarded: se libera su proceso y queda sólo su historia. Al mostrarla, QtWebEngine la vuelve a Active y la recarga.
recommendedState es Active, y entonces no se toca, para la visible, una que suena o sonó hace poco, una que todavía
carga, una con DevTools, cámara, micrófono o pantalla compartida, o una abierta por otra (window.open); y es Frozen,
y entonces se congela pero no se descarta, para una con un formulario tocado o un PDF. Acá se suma: nunca las fijadas
(pinned) ni las páginas qute://.

- Por inactividad: tabs.discard.timeout minutos sin mirarla (0: nunca por inactividad).
- Por memoria: si qutebrowser y sus procesos hijos (los de QtWebEngine) pasan tabs.discard.memory_limit MiB (0: sin
  tope), se descartan de a una, de la que hace más que no se mira a la más reciente, hasta bajar del tope.
- :tab-discard descarta ya todas las de fondo, aunque tabs.discard.enabled esté apagado.

Cada cambio de estado queda en el log de qutebrowser (info, «descartar: …»).
"""

import os
import time
from typing import Optional

from qutebrowser.qt.core import QTimer
from qutebrowser.qt.webenginecore import QWebEnginePage

from qutebrowser.api import cmdutils, hook, message
from qutebrowser.config import config
from qutebrowser.utils import log, objreg


Estado = QWebEnginePage.LifecycleState
_NOMBRES = {Estado.Active: 'Active', Estado.Frozen: 'Frozen', Estado.Discarded: 'Discarded'}

# cada cuánto se mira, como mucho (con un timeout corto, más seguido: un cuarto del timeout)
_INTERVALO_MAXIMO = 30.0
# después de descartar una por memoria, cuánto esperar a que terminen sus procesos antes de volver a medir
_ESPERA_MEMORIA_MS = 3000


def _pagina(tab) -> Optional[QWebEnginePage]:
    vista = getattr(tab, '_widget', None)
    return vista.page() if vista is not None else None


def _kib_de(pid: int) -> int:
    """La memoria de un proceso en KiB: su PSS si se puede leer, si no su RSS.

    Los procesos de QtWebEngine con sandbox no dejan leer su smaps_rollup; su RSS cuenta entera la memoria
    compartida, así que el total puede quedar algo por arriba de lo real.
    """
    try:
        with open(f'/proc/{pid}/smaps_rollup', encoding='ascii') as f:
            for linea in f:
                if linea.startswith('Pss:'):
                    return int(linea.split()[1])
    except (OSError, ValueError):
        pass
    try:
        with open(f'/proc/{pid}/statm', encoding='ascii') as f:
            return int(f.read().split()[1]) * os.sysconf('SC_PAGE_SIZE') // 1024
    except (OSError, ValueError, IndexError):
        return 0


def memoria_mib() -> int:
    """La memoria de qutebrowser y todos sus procesos descendientes, en MiB."""
    hijos: dict[int, list[int]] = {}
    for nombre in os.listdir('/proc'):
        if not nombre.isdigit():
            continue
        try:
            with open(f'/proc/{nombre}/stat', 'rb') as f:
                datos = f.read()
            # el nombre del proceso va entre paréntesis y puede tener espacios: después del último ')' vienen el
            # estado y el pid del padre
            ppid = int(datos[datos.rindex(b')') + 1:].split()[1])
        except (OSError, ValueError, IndexError):
            continue
        hijos.setdefault(ppid, []).append(int(nombre))
    total = 0
    pendientes = [os.getpid()]
    while pendientes:
        pid = pendientes.pop()
        total += _kib_de(pid)
        pendientes.extend(hijos.get(pid, []))
    return total // 1024


class _Descarte:

    def __init__(self) -> None:
        # tab_id -> time.monotonic() de la última vez que se la vio (la visible, o al dejarla)
        self._visto: dict[int, float] = {}
        # win_id -> tab_id de la pestaña actual, de las ventanas con current_tab_changed conectado
        self._actual: dict[int, Optional[int]] = {}
        self._avisado = False
        self._reloj = QTimer()
        self._reloj.timeout.connect(self.mirar)
        self._otra_vez = QTimer()
        self._otra_vez.setSingleShot(True)
        self._otra_vez.timeout.connect(self._por_memoria)

    def configurar(self) -> None:
        """Prende, apaga o ajusta el reloj según tabs.discard.*, y mira ya."""
        if not config.val.tabs.discard.enabled:
            self._reloj.stop()
            self._otra_vez.stop()
            return
        segundos = _INTERVALO_MAXIMO
        minutos = config.val.tabs.discard.timeout
        if minutos > 0:
            segundos = min(_INTERVALO_MAXIMO, max(1.0, minutos * 60 / 4))
        self._reloj.start(int(segundos * 1000))
        self.mirar()

    def _todas(self):
        """Las pestañas de todas las ventanas, también las de los grupos colapsados (fuera de la barra)."""
        for win_id, ventana in list(objreg.window_registry.items()):
            navegador = ventana.tabbed_browser
            if win_id not in self._actual:
                self._actual[win_id] = None
                navegador.current_tab_changed.connect(
                    lambda tab, win_id=win_id: self._cambio(win_id, tab))
            if hasattr(navegador, 'tabs'):
                yield from navegador.tabs(include_hidden=True)
            else:
                yield from navegador.widgets()

    def _cambio(self, win_id: int, tab) -> None:
        ahora = time.monotonic()
        anterior = self._actual.get(win_id)
        if anterior is not None:
            self._visto[anterior] = ahora
        self._actual[win_id] = tab.tab_id
        self._visto[tab.tab_id] = ahora

    def _marcar(self) -> list:
        """Anota las visibles (y las nuevas) como vistas ahora; devuelve todas las pestañas."""
        ahora = time.monotonic()
        todas = list(self._todas())
        ids = set()
        for tab in todas:
            ids.add(tab.tab_id)
            if tab.tab_id not in self._visto or tab.isVisible():
                self._visto[tab.tab_id] = ahora
        for tab_id in set(self._visto) - ids:
            del self._visto[tab_id]
        return todas

    @staticmethod
    def _se_puede(tab) -> bool:
        pagina = _pagina(tab)
        return (pagina is not None
                and not tab.isVisible()
                and not pagina.isVisible()
                and not tab.data.pinned
                and tab.url().scheme() != 'qute'
                and pagina.lifecycleState() != Estado.Discarded
                and pagina.recommendedState() != Estado.Active)

    @staticmethod
    def descartar(tab, motivo: str) -> Estado:
        """Lleva la pestaña a Frozen y, si QtWebEngine lo recomienda, a Discarded. Devuelve su estado."""
        pagina = _pagina(tab)
        antes = pagina.lifecycleState()
        if antes == Estado.Active:
            pagina.setLifecycleState(Estado.Frozen)
        if pagina.lifecycleState() == Estado.Frozen and pagina.recommendedState() == Estado.Discarded:
            pagina.setLifecycleState(Estado.Discarded)
        despues = pagina.lifecycleState()
        if despues != antes:
            log.extensions.info(f"descartar: {tab.url().toDisplayString()} pasó de {_NOMBRES[antes]} a "
                                f"{_NOMBRES[despues]} ({motivo})")
        return despues

    def mirar(self) -> None:
        todas = self._marcar()
        if not config.val.tabs.discard.enabled:
            return
        minutos = config.val.tabs.discard.timeout
        if minutos > 0:
            limite = time.monotonic() - minutos * 60
            for tab in todas:
                if self._visto[tab.tab_id] <= limite and self._se_puede(tab):
                    self.descartar(tab, f"{minutos:g} min sin mirarla")
        self._por_memoria()

    def _por_memoria(self) -> None:
        tope = config.val.tabs.discard.memory_limit
        if not config.val.tabs.discard.enabled or not tope:
            return
        usada = memoria_mib()
        if usada <= tope:
            self._avisado = False
            return
        todas = self._marcar()
        for tab in sorted(filter(self._se_puede, todas), key=lambda t: self._visto[t.tab_id]):
            if self.descartar(tab, f"memoria: {usada} MiB, tope {tope} MiB") == Estado.Discarded:
                # se vuelve a medir cuando hayan terminado sus procesos
                self._otra_vez.start(_ESPERA_MEMORIA_MS)
                return
        if not self._avisado:
            log.extensions.info(f"descartar: memoria {usada} MiB, tope {tope} MiB, y no queda pestaña para descartar")
            self._avisado = True

    def todas_ya(self) -> tuple[int, int]:
        """Para :tab-discard: todas las de fondo, sin mirar el tiempo. Devuelve (descartadas, congeladas)."""
        descartadas = congeladas = 0
        for tab in self._marcar():
            if self._se_puede(tab):
                estado = self.descartar(tab, ":tab-discard")
                if estado == Estado.Discarded:
                    descartadas += 1
                elif estado == Estado.Frozen:
                    congeladas += 1
        return descartadas, congeladas


_descarte: Optional[_Descarte] = None


@hook.init()
def init(_context) -> None:
    global _descarte
    _descarte = _Descarte()
    _descarte.configurar()


@hook.config_changed('tabs.discard')
def _on_config_changed() -> None:
    if _descarte is not None:
        _descarte.configurar()


@cmdutils.register()
def tab_discard() -> None:
    """Descartar ya todas las pestañas de fondo (no las fijadas ni las que suenan).

    Las que tienen un formulario tocado o un PDF quedan congeladas, sin descartar. Al volver a una, se recarga.
    """
    if _descarte is None:
        raise cmdutils.CommandError("descartar: todavía no arrancó")
    descartadas, congeladas = _descarte.todas_ya()
    texto = f"descartadas: {descartadas}"
    if congeladas:
        texto += f"; congeladas (formulario o PDF): {congeladas}"
    message.info(texto)
