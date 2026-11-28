// ==UserScript==
// @name         Sin autoplay silenciado (nixos-config-2)
// @description  Frena los videos silenciados que arrancan solos, sin que se los haya tocado.
// @match        *://*/*
// @run-at       document-start
// ==/UserScript==

// content.autoplay = False (config.py) frena el audio y el video con sonido, pero QtWebEngine deja arrancar
// siempre los silenciados (los de los diarios, las vistas previas de YouTube al pasar el puntero), y ninguna
// opción ni flag de Qt cambia eso. Esto hace lo mismo para ellos, en cada página y cada marco:
//
// 1. play() de un medio silenciado sin un gesto reciente (un clic o una tecla en el marco, la activación
//    transitoria de Chromium) devuelve la misma promesa rechazada (NotAllowedError) que el navegador da a los
//    que tienen sonido, así que los reproductores muestran su botón como con ésos.
// 2. Lo que arranca sin play() (el atributo autoplay) se pausa en el evento play.
//
// Un medio que se arrancó con un gesto queda libre para siempre (el siguiente de una lista, el play() después
// de adelantar). Si una página insiste en arrancar el mismo medio (4 veces en 3 s), el script se rinde con ése y
// lo deja andar, en vez de pelear y parpadear. No ve los medios dentro de un shadow DOM que arrancan con el
// atributo autoplay (el evento play no sale de ahí); sí los que arrancan con play().
//
// Si rompe un sitio: sumar arriba `// @exclude https://sitio.example/*` y volver a construir, o sacar el script de
// home/maltalef/features/desktop/common/optional/qutebrowser/default.nix (en ~/.config/qutebrowser/greasemonkey).
// Lo que hace va a la consola (qutebrowser --debug --logfilter js).
(function () {
  "use strict";
  const aviso = (texto) => console.info("sin-autoplay-silenciado " + location.host + ": " + texto);

  // el último gesto en este marco; la activación transitoria de Chromium dura unos 5 s y también cuenta los
  // clics en los marcos de adentro
  let ultimoGesto = 0;
  for (const tipo of ["pointerdown", "mousedown", "keydown", "touchstart"]) {
    window.addEventListener(tipo, (e) => { if (e.isTrusted) ultimoGesto = Date.now(); }, { capture: true, passive: true });
  }
  const conGesto = () =>
    (navigator.userActivation && navigator.userActivation.isActive) || Date.now() - ultimoGesto < 5000;

  const silenciado = (m) => m.muted || m.volume === 0;
  const libres = new WeakSet();   // arrancados con un gesto, o con los que el script se rindió
  const intentos = new WeakMap(); // medio → momentos de los arranques frenados

  // true si hay que frenarlo
  function frenar(m, como) {
    if (libres.has(m) || !silenciado(m)) return false;
    if (conGesto()) {
      libres.add(m);
      return false;
    }
    const ahora = Date.now();
    const recientes = (intentos.get(m) || []).filter((t) => ahora - t < 3000);
    recientes.push(ahora);
    intentos.set(m, recientes);
    if (recientes.length >= 4) {
      libres.add(m);
      aviso("me rindo con " + (m.currentSrc || m.src || m.tagName) + " (insiste)");
      return false;
    }
    aviso("frenado (" + como + ") " + (m.currentSrc || m.src || m.tagName));
    return true;
  }

  const play = HTMLMediaElement.prototype.play;
  HTMLMediaElement.prototype.play = function () {
    if (frenar(this, "play()")) {
      return Promise.reject(new DOMException("sin un gesto del usuario (sin-autoplay-silenciado)", "NotAllowedError"));
    }
    return play.apply(this, arguments);
  };

  // el atributo autoplay (y un medio silenciado después de su play()): el evento play no burbujea, pero pasa por
  // la captura del documento. Lo que play() dejó pasar ya está libre o tiene sonido, y no se vuelve a contar.
  document.addEventListener("play", (e) => {
    const m = e.target;
    if (m instanceof HTMLMediaElement && frenar(m, "autoplay")) m.pause();
  }, true);
})();
