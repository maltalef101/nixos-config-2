{ pkgs, ... }: {
  # el CLI de AWS (la v2: la 1.x está rota en el nixpkgs actual) y uv, para
  # correr con uvx los servidores MCP de awslabs. Sin configuración de cuenta:
  # ~/.aws se maneja a mano.
  home.packages = [
    pkgs.awscli2
    pkgs.uv
  ];
}
