{ inputs, pkgs, lib, ... }:
let
  # La raíz de la PKI de OpenPGP del trabajo. Con trusted-key, gpg la toma como
  # de confianza absoluta (sin tocar el trustdb): sus firmas, y las tsign sobre
  # las claves maestras, dan validez a las claves que certifica.
  huella = "40C7B93600E897783FE8270F90D145BDB99C1FE7";

  # Su pública, del input infra (la única .asc de pki/keys/enterprise).
  # trusted-key no la importa: va a publicKeys, sin trust.
  dir = "${inputs.infra.sourceInfo.outPath}/pki/keys/enterprise";
  ascs = lib.filter (lib.hasSuffix ".asc") (lib.attrNames (builtins.readDir dir));
  fuente =
    if lib.length ascs == 1 then "${dir}/${lib.head ascs}"
    else throw "pki-raiz: se esperaba una sola .asc en pki/keys/enterprise del input infra, hay ${toString (lib.length ascs)}";

  # Se construye sólo si el archivo trae una sola clave y es la de la huella.
  publica = pkgs.runCommand "pki-raiz.asc" { nativeBuildInputs = [ pkgs.gnupg ]; } ''
    export GNUPGHOME=$(mktemp -d)
    claves=$(gpg --show-keys --with-colons ${fuente} | grep -c '^pub:')
    primera=$(gpg --show-keys --with-colons ${fuente} | awk -F: '$1 == "fpr" { print $10; exit }')
    if [ "$claves" != 1 ] || [ "$primera" != ${huella} ]; then
      echo "pki-raiz: la pública del input infra no es la raíz ${huella} ($claves claves, la primera $primera)" >&2
      exit 1
    fi
    cp ${fuente} $out
  '';
in
{
  programs.gpg = {
    settings.trusted-key = "0x${huella}";
    publicKeys = [ { source = publica; } ];
  };
}
