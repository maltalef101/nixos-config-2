{
  # Los AppImage esperan las bibliotecas en /lib y /usr/lib: appimage-run los corre en un entorno FHS. Con binfmt,
  # ./Programa.AppImage pasa por appimage-run solo.
  programs.appimage = {
    enable = true;
    binfmt = true;
  };
}
