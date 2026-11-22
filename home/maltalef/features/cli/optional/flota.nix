{ inputs, pkgs, ... }: {
  # flota en la terminal (del flake del input flota) y node: el plugin de
  # Claude Code de flota corre sus hooks y su lanzador de ~/.local/bin con el
  # `node` del PATH, y necesita 23.6 o más (corre los .ts sin compilar).
  home.packages = [
    inputs.flota.packages.${pkgs.stdenv.hostPlatform.system}.flota
    pkgs.nodejs
  ];
}
