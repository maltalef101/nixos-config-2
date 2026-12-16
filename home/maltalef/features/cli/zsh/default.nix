{ pkgs, config, lib, ... }: {

	config = { 
		home.file.".config/zsh/completion.zsh".source = ./completion.zsh;

		programs.zsh = {
			enable = true;

			dotDir = "${config.xdg.configHome}/zsh";

			enableCompletion = true;
			defaultKeymap = "viins";
			autocd = true;

			dirHashes = {
				dv = "$HOME/dev";
				d = "${config.xdg.userDirs.documents}";
				D = "${config.xdg.userDirs.download}";
				pp = "${config.xdg.userDirs.pictures}";
				vv = "${config.xdg.userDirs.videos}";
				mm = "${config.xdg.userDirs.music}";
			};

			# Cada orden va al archivo al darla (INC_APPEND_HISTORY), con su hora: una terminal nueva ve lo último de
			# todas, y lo de una terminal que muere sin salir no se pierde. Sin append ni inc, cada shell reescribía
			# el archivo entero con lo suyo al salir, y la última en cerrarse pisaba lo de las demás. Sin share: la
			# flecha arriba de una terminal abierta sigue siendo la suya.
			history = {
				path = "${config.xdg.dataHome}/zsh/history";
				share = false;
				append = true;
				extended = true;
				size = 100000;
				save = 100000;
			};
			setOptions = [ "INC_APPEND_HISTORY" ];

			shellAliases = rec {
				ls = "eza --group-directories-first";
				ll = "eza --group-directories-first -al";
    	  		la = "eza --group-directories-first -a";
    	  		vim = "nvim";
    	  		v = "nvim";
			};

			autosuggestion.enable = true;
			zprof.enable = false;

			plugins = [
				{
					name = "fast-syntax-highlighting";
					src = pkgs.fetchFromGitHub {
						owner = "zdharma-continuum";
						repo = "fast-syntax-highlighting";
						rev = "v1.55";
						sha256 = "DWVFBoICroKaKgByLmDEo4O+xo6eA8YO792g8t8R7kA=";
					};
				}
			];

			initContent = let 
				extraFirst = lib.mkOrder 500 "stty stop undef"; 
				extraBeforeCompInit = lib.mkOrder 550 '' 
					zstyle ':completion:*' menu select
					zmodload zsh/complist
				'';
				zshConfig = lib.mkOrder 1000 ''
					_comp_options+=(globdots)
					source $ZDOTDIR/completion.zsh
	
					bindkey -M menuselect 'h' vi-backward-char
					bindkey -M menuselect 'k' vi-up-line-or-history
					bindkey -M menuselect 'l' vi-forward-char
					bindkey -M menuselect 'j' vi-down-line-or-history
					bindkey -v '^?' backward-delete-char
					bindkey '^ ' accept-line # accept suggestions
	
					autoload edit-command-line; zle -N edit-command-line
					bindkey '^e' edit-command-line

					# búsqueda incremental estilo vim: / y ? en modo normal;
					# ^R/^S saltan entre matches dentro del minibuffer (los keymaps
					# vi no traen esos bindings como emacs, e isearch está vacío)
					bindkey -M vicmd '/' history-incremental-pattern-search-backward
					bindkey -M vicmd '?' history-incremental-pattern-search-forward
					bindkey -M isearch '^R' history-incremental-search-backward
					bindkey -M isearch '^S' history-incremental-search-forward

					setopt correct

					# refresca el tty/display que gpg-agent usa para pinentry en
					# peticiones ssh-agent (si queda stale, "agent refused operation")
					gpg-connect-agent updatestartuptty /bye >/dev/null 2>&1
				'';
			in 
			    lib.mkMerge [ extraFirst extraBeforeCompInit zshConfig ];

			envExtra = ''
				export KEYTIMEOUT=1
			'';
		};
	};
}
