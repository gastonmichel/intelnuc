{
  config,
  lib,
  pkgs,
  tstack,
  ...
}:

let
  user = "gaston";
  # Work account, isolated from gaston: its own logins and no sudo.
  workUser = "concrete";
  # Checkout of this repo on the server, owned by root so only root (managed
  # over `ssh root@intelnuc`) can change what the daily upgrade builds.
  repoDir = "/root/intelnuc";
  t3codePort = 3773;
  workT3codePort = 3774;
  # Tailscale Serve HTTPS ports in front of them, for phones and app.t3.codes.
  t3codeServePort = 443;
  workT3codeServePort = 8443;

  # Agent tooling (Claude Code, Codex, T3 Code) comes from nixos-unstable-small,
  # which picks up upstream releases days before nixos-unstable.
  t3code = t3codeBase.override {
    enableClaude = true;
    inherit codex claude-code;
  };

  # T3 Code newer than nixpkgs ships. Its releases need packaging changes a version
  # pin can't express, so pkgs/t3code is NixOS/nixpkgs#589125 bumped to a newer
  # release. Used only while nixpkgs is older, so it retires itself; delete
  # pkgs/t3code once nixpkgs catches up.
  t3codeVendored = pkgs.unstable-small.callPackage ./pkgs/t3code/package.nix { };
  t3codeBase =
    if lib.versionOlder t3codePkgs.t3code.version t3codeVendored.version then
      t3codeVendored
    else
      t3codePkgs.t3code.override { t3code-unwrapped = t3codeUnwrapped; };

  # Claude Code newer than nixpkgs ships, from Anthropic's release manifest
  # (https://downloads.claude.ai/claude-code-releases/<version>/manifest.zst.json).
  # Only applies while nixpkgs is older, so the pin retires itself.
  claudeCodePin = {
    version = "2.1.346";
    linuxX64Checksum = "1f7663578db0a763a9cc295f4176fdcf9c680c019345f4925a77e35f43a3553e";
  };
  claude-code =
    let
      upstream = pkgs.unstable-small.claude-code;
    in
    if lib.versionOlder upstream.version claudeCodePin.version then
      upstream.override {
        manifest = {
          inherit (claudeCodePin) version;
          platforms.linux-x64 = {
            binary = "claude.zst";
            checksum = claudeCodePin.linuxX64Checksum;
          };
        };
      }
    else
      upstream;

  # Codex newer than nixpkgs ships (hashes from NixOS/nixpkgs#601122). Only applies
  # while nixpkgs is older, so the pin retires itself.
  codexPin = {
    version = "0.177.3";
    buildCommit = "58a34cdec07973026e933ce8ee6d436df11d22b9";
    srcHash = "sha256-+F6+o65JDjYEDPFZ0GNbDdnQuarpK1mVULhpjVS+3P0=";
    cargoHash = "sha256-VhI0Y14sF+WoMW8TF6tJe1/Km1qcJ0P582tU1Z3zsqs=";
  };

  # unstable-small often ships a T3 Code whose Electron Hydra hasn't built yet,
  # which would compile here for hours. Use nixos-unstable's build when it has
  # the same version (usually cached), and unstable-small only when it's newer.
  t3codePkgs =
    if
      lib.versionOlder pkgs.unstable.t3code.unwrapped.version pkgs.unstable-small.t3code.unwrapped.version
    then
      pkgs.unstable-small
    else
      pkgs.unstable;

  # nixpkgs' cargo setup hook now makes Rust builds link the system AWS-LC,
  # which codex doesn't depend on yet (fixed upstream in NixOS/nixpkgs@16b463698a),
  # so unstable-small's codex fails to build. Fall back to nixos-unstable's,
  # which is prebuilt in the binary cache, until the fix lands; this retires itself.
  codex =
    let
      upstream = pkgs.unstable-small.codex;
      pinned =
        if lib.versionOlder upstream.version codexPin.version then
          upstream.overrideAttrs (old: {
            inherit (codexPin) version buildCommit cargoHash;
            src = old.src.override { hash = codexPin.srcHash; };
          })
        else
          upstream;
    in
    if lib.any (p: lib.getName p == "aws-lc") upstream.buildInputs then
      pinned
    else
      pkgs.unstable.codex;

  # Pin a newer T3 Code than nixpkgs ships. Only applies while nixpkgs is older,
  # so the pin retires itself once unstable-small catches up.
  t3codePin = {
    version = "0.1.3";
    srcHash = "sha256-xxmwaHPkXzR0CAtknCc6raAzcnPtmw8wxF3YO3WcbE4=";
    pnpmDepsHash = "sha256-ZLWw3MSdx0nnK88cm2asDvDXG4vCJOY+1NKF3ugMEGc=";
  };
  t3codeUnwrapped =
    let
      upstream = t3codePkgs.t3code.unwrapped;
    in
    if lib.versionOlder upstream.version t3codePin.version then
      upstream.overrideAttrs (
        finalAttrs: old: {
          inherit (t3codePin) version;
          src = old.src.override {
            tag = "v${t3codePin.version}";
            hash = t3codePin.srcHash;
          };
          pnpmDeps = old.pnpmDeps.overrideAttrs {
            inherit (finalAttrs) version src;
            outputHash = t3codePin.pnpmDepsHash;
          };
        }
      )
    else
      upstream;

  # Newer npm than the one bundled with Node.js; takes priority over it on PATH.
  # Drop it once nodejs_26 bundles this version or later.
  npmPin = {
    version = "12.2.1";
    hash = "sha256-IovWSq7yMnDb29LPPV71xGdgLvOMQGYkbO8ZhK2rmmc=";
  };
  npm = lib.hiPrio (
    pkgs.stdenvNoCC.mkDerivation {
      pname = "npm";
      inherit (npmPin) version;
      src = pkgs.fetchurl {
        url = "https://registry.npmjs.org/npm/-/npm-${npmPin.version}.tgz";
        inherit (npmPin) hash;
      };
      nativeBuildInputs = [ pkgs.makeBinaryWrapper ];
      installPhase = ''
        mkdir -p $out/lib/node_modules/npm
        cp -r . $out/lib/node_modules/npm
        for cmd in npm npx; do
          makeWrapper ${pkgs.nodejs_26}/bin/node $out/bin/$cmd \
            --add-flags $out/lib/node_modules/npm/bin/$cmd-cli.js
        done
      '';
    }
  );

  # Bitwarden Secrets Manager CLI. The access token is kept encrypted with the
  # TPM and host key via systemd-creds; store it once per user with `bws-set-token`.
  bwsTokenCred = "$HOME/.config/bws/token.cred";
  systemdCreds = "${config.systemd.package}/bin/systemd-creds";
  bws = pkgs.symlinkJoin {
    name = "bws-wrapped";
    paths = [
      (pkgs.writeShellScriptBin "bws" ''
        if [ -z "''${BWS_ACCESS_TOKEN:-}" ] && [ -f ${bwsTokenCred} ]; then
          BWS_ACCESS_TOKEN=$(${systemdCreds} --user decrypt --name=bws-token ${bwsTokenCred} -) || exit 1
          export BWS_ACCESS_TOKEN
        fi
        exec ${pkgs.bws}/bin/bws "$@"
      '')
      (pkgs.writeShellScriptBin "bws-set-token" ''
        set -euo pipefail
        install -d -m 700 "$(dirname ${bwsTokenCred})"
        read -rsp "Bitwarden access token: " token; echo
        printf '%s' "$token" | ${systemdCreds} --user encrypt --with-key=host+tpm2 \
          --name=bws-token - ${bwsTokenCred}
        chmod 600 ${bwsTokenCred}
        echo "Saved to ${bwsTokenCred}"
      '')
    ];
  };

  # Lets native builds (Rust's openssl-sys, ...) find system libraries through
  # pkg-config. Set for shells and for the T3 Code servers' agents.
  buildEnv = {
    PKG_CONFIG_PATH = "${pkgs.openssl.dev}/lib/pkgconfig";
  };

  # One T3 Code server per user, so agents run with that user's logins.
  # Links every tstack skill into a user's Claude Code and Codex skill folders,
  # next to the skills they install themselves.
  tstackSkills = builtins.attrNames (
    lib.filterAttrs (_: type: type == "directory") (builtins.readDir "${tstack}/skills")
  );
  tstackSkillLinks =
    name:
    let
      account = config.users.users.${name};
    in
    lib.concatMap
      (dir: [
        "d ${account.home}/${dir} 0755 ${name} ${account.group} -"
      ]
      ++ map (skill: "L+ ${account.home}/${dir}/${skill} - - - - ${tstack}/skills/${skill}") tstackSkills)
      [
        ".claude/skills"
        ".codex/skills"
      ];

  # Global agent instructions for concrete (Claude Code and Codex), managed here.
  workAgentInstructions = pkgs.writeText "concrete-agent-instructions.md" ''
    # Council

    The council has three members, all at high reasoning effort:

    - Claude Opus (latest)
    - GPT Astra (latest), through Codex (currently `gpt-6.2-astra`)
    - Gemini Neon, through Cursor

    In T3 Code, use the Cursor provider for Gemini Neon. Elsewhere, run it with
    the Cursor CLI in read-only mode: `cursor-agent --print --mode ask --model <id>`,
    taking the Gemini Neon id from `cursor-agent --list-models`.
  '';

  t3codeService = user: port: {
    description = "T3 Code server (${user})";
    after = [
      "network-online.target"
      "tailscaled.service"
      "user@${toString config.users.users.${user}.uid}.service"
    ];
    wants = [ "network-online.target" ];
    wantedBy = [ "multi-user.target" ];
    # Agents spawned by the server need the same tools as an interactive shell.
    path = [
      "/run/wrappers"
      "/etc/profiles/per-user/${user}"
      "/run/current-system/sw"
    ];
    environment = buildEnv // {
      HOME = "/home/${user}";
      # The user's rootless Docker daemon, kept running by linger.
      XDG_RUNTIME_DIR = "/run/user/${toString config.users.users.${user}.uid}";
      DOCKER_HOST = "unix:///run/user/${toString config.users.users.${user}.uid}/docker.sock";
    };
    serviceConfig = {
      User = user;
      Group = "users";
      WorkingDirectory = "/home/${user}";
      ExecStart = "${t3code}/bin/t3 serve --host 0.0.0.0 --port ${toString port}";
      Restart = "always";
      RestartSec = 5;
    };
  };

  # No browser on a headless box: CLIs that open one (wrangler login, ...) print
  # the URL instead of failing.
  xdgOpen = pkgs.writeShellScriptBin "xdg-open" ''
    echo "Open in your browser: $1" >&2
  '';
in
{
  networking.hostName = "intelnuc";
  time.timeZone = "America/Argentina/Buenos_Aires";
  i18n.defaultLocale = "en_US.UTF-8";

  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;

  # ---------------------------------------------------------------------------
  # Availability: never sleep, recover from crashes.
  # Booting after a power cut is a firmware setting, see README.md.
  # ---------------------------------------------------------------------------
  systemd.targets = {
    sleep.enable = false;
    suspend.enable = false;
    hibernate.enable = false;
    hybrid-sleep.enable = false;
  };

  services.logind.settings.Login = {
    HandleSuspendKey = "ignore";
    HandleHibernateKey = "ignore";
    HandleLidSwitch = "ignore";
    HandleLidSwitchExternalPower = "ignore";
    HandleLidSwitchDocked = "ignore";
    IdleAction = "ignore";
  };

  # Reboot 10s after a kernel panic instead of hanging.
  boot.kernel.sysctl = {
    "kernel.panic" = 10;
    "kernel.panic_on_oops" = 1;
  };

  # ---------------------------------------------------------------------------
  # Networking: everything is reached over Tailscale.
  # ---------------------------------------------------------------------------
  # Wi-Fi via NetworkManager: `nmtui` or `nmcli device wifi connect <ssid> password <pass>`.
  networking.networkmanager = {
    enable = true;
    # Power saving causes latency spikes and dropped connections on an always-on box.
    wifi.powersave = false;
  };

  services.tailscale = {
    enable = true;
    openFirewall = true;
    # Only applied automatically with an authKeyFile; otherwise run
    # `sudo tailscale up --ssh` once after install.
    extraUpFlags = [ "--ssh" ];
  };

  networking.firewall = {
    enable = true;
    # Nothing is exposed on the LAN; tailnet peers can reach every port.
    trustedInterfaces = [ "tailscale0" ];
  };

  # Fallback if Tailscale SSH is unavailable; reachable over the tailnet only.
  services.openssh = {
    enable = true;
    openFirewall = false;
    settings = {
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
      PermitRootLogin = "no";
    };
  };

  # ---------------------------------------------------------------------------
  # User
  # ---------------------------------------------------------------------------
  users.users.${user} = {
    isNormalUser = true;
    uid = 1000;
    description = "Gastón Michel";
    extraGroups = [
      "wheel"
      "networkmanager"
    ];
    # Change with `passwd` on first login.
    initialPassword = "changeme";
    openssh.authorizedKeys.keys = [ ];
    # Starts the user's systemd instance (rootless Docker) at boot.
    linger = true;
  };

  # Log in with `ssh concrete@intelnuc` (Tailscale SSH). Not in wheel, and home
  # directories are 700, so its logins stay separate from gaston's.
  users.users.${workUser} = {
    isNormalUser = true;
    uid = 1001;
    description = "Concrete (work)";
    linger = true;
    # Cursor Agent CLI (`cursor-agent`) and uv, for this account only.
    packages = [
      pkgs.unstable-small.cursor-cli
      pkgs.uv
    ];
  };

  # Agent skills from tstack (see flake.nix), for both users.
  systemd.tmpfiles.rules =
    tstackSkillLinks user
    ++ tstackSkillLinks workUser
    ++ [
      # concrete's council adds Gemini Neon (see workAgentInstructions).
      "L+ /home/${workUser}/.claude/CLAUDE.md - - - - ${workAgentInstructions}"
      "L+ /home/${workUser}/.codex/AGENTS.md - - - - ${workAgentInstructions}"
    ];

  # Rootless Docker per user: the docker group would be root-equivalent and
  # break the isolation between users.
  virtualisation.docker.rootless = {
    enable = true;
    setSocketVariable = true;
  };

  # ---------------------------------------------------------------------------
  # Packages
  # ---------------------------------------------------------------------------
  nixpkgs.config.allowUnfree = true;

  environment.systemPackages = [
    claude-code
    codex
    t3code
    pkgs.gh
    pkgs.git
    pkgs.nodejs_26
    npm
    pkgs.vim
    pkgs.tmux
    pkgs.htop
    pkgs.curl
    pkgs.wget
    pkgs.ripgrep
    pkgs.fd
    pkgs.jq
    pkgs.unstable-small.wrangler
    pkgs.unstable-small.doppler
    pkgs.unstable-small.sentry-cli
    pkgs.openssl
    pkgs.google-cloud-sdk
    pkgs.python3
    pkgs.pnpm
    pkgs.bun
    # Rust toolchains are per user (`rustup default stable`), so projects can pin
    # theirs with rust-toolchain.toml. gcc is the linker cargo needs.
    pkgs.rustup
    pkgs.gcc
    # Native dependencies of common crates (openssl-sys, prost-build).
    pkgs.pkg-config
    pkgs.openssl.dev
    pkgs.protobuf
    pkgs.terraform
    bws
    xdgOpen
  ];

  # Nix manages Doppler's version; its self-updater can't write to the store.
  environment.variables.DOPPLER_ENABLE_VERSION_CHECK = "false";
  # Same for sentry-cli's update check.
  environment.variables.SENTRY_DISABLE_UPDATE_CHECK = "true";
  environment.variables.PKG_CONFIG_PATH = buildEnv.PKG_CONFIG_PATH;

  # Forward OSC 52 clipboard writes (e.g. Claude Code's /copy) to the SSH
  # client's terminal so copies land on the local machine.
  programs.tmux = {
    enable = true;
    extraConfig = ''
      set -s set-clipboard on
      set -g allow-passthrough on
    '';
  };

  # Git over HTTPS authenticates with each user's gh login. Calls gh by name:
  # `gh auth setup-git` writes a store path that breaks once gh updates and the
  # old path is garbage-collected, so don't run it.
  programs.git = {
    enable = true;
    config.credential = lib.genAttrs [ "https://github.com" "https://gist.github.com" ] (_: {
      helper = [
        ""
        "!gh auth git-credential"
      ];
    });
  };

  # Lets agents run prebuilt binaries pulled in by npm, MCP servers, etc.
  programs.nix-ld.enable = true;
  # T3 Code's headless browser (chrome-headless-shell, downloaded to ~/.t3/tools).
  # `t3 browser setup` only knows apt; these are the libraries it would install.
  programs.nix-ld.libraries = [
    pkgs.glib
    pkgs.nspr
    pkgs.nss
    pkgs.at-spi2-core
    pkgs.dbus
    pkgs.libx11
    pkgs.libxcb
    pkgs.libxcomposite
    pkgs.libxdamage
    pkgs.libxext
    pkgs.libxfixes
    pkgs.libxrandr
    pkgs.libxkbcommon
    pkgs.libgbm
    pkgs.alsa-lib
    pkgs.expat
  ];

  # ---------------------------------------------------------------------------
  # T3 Code servers, reachable over the tailnet at http://intelnuc:3773 (gaston)
  # and http://intelnuc:3774 (concrete). Pair a phone over HTTPS below.
  # ---------------------------------------------------------------------------
  systemd.services.t3code = t3codeService user t3codePort;
  systemd.services.t3code-concrete = t3codeService workUser workT3codePort;

  # Tailnet-only HTTPS in front of both servers (https://intelnuc.<tailnet>.ts.net
  # for gaston, :8443 for concrete). Root sets it up so concrete needs no Tailscale
  # rights: `t3 pair --tailscale` (concrete: `--tailscale-serve-port 8443`) finds
  # the existing mapping and only prints the pairing QR.
  systemd.services.tailscale-serve-t3code = {
    description = "Publish the T3 Code servers over Tailscale Serve HTTPS";
    after = [ "tailscaled.service" ];
    wants = [ "tailscaled.service" ];
    wantedBy = [ "multi-user.target" ];
    path = [ config.services.tailscale.package ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      TimeoutStartSec = "2min";
    };
    script = ''
      # Serve needs tailscaled to be up and logged in.
      until tailscale status --peers=false >/dev/null 2>&1; do sleep 1; done
      tailscale serve --bg --https=${toString t3codeServePort} http://127.0.0.1:${toString t3codePort}
      tailscale serve --bg --https=${toString workT3codeServePort} http://127.0.0.1:${toString workT3codePort}
    '';
  };

  # ---------------------------------------------------------------------------
  # Daily updates: bump flake.lock, push it, rebuild, reboot if the kernel changed.
  # ---------------------------------------------------------------------------
  nix.settings = {
    experimental-features = [
      "nix-command"
      "flakes"
    ];
    auto-optimise-store = true;
    # Safety net between weekly GCs (bytes): when a build or store copy leaves
    # less than 500 GB free, delete unused paths until 1 TB is free.
    min-free = 500 * 1000 * 1000 * 1000;
    max-free = 1000 * 1000 * 1000 * 1000;
  };

  nix.gc = {
    automatic = true;
    dates = "weekly";
    options = "--delete-older-than 14d";
  };

  systemd.services.flake-update = {
    description = "Update intelnuc flake inputs";
    path = [
      pkgs.git
      pkgs.openssh
      pkgs.gh
      config.nix.package
    ];
    # Runs as root; pushes with the repo's deploy key (core.sshCommand).
    environment.HOME = "/root";
    serviceConfig = {
      Type = "oneshot";
      WorkingDirectory = repoDir;
    };
    script = ''
      git pull --ff-only || echo "warning: git pull failed, updating local checkout anyway"
      nix flake update
      if ! git diff --quiet -- flake.lock; then
        git -c user.name=intelnuc -c user.email=intelnuc@localhost \
          commit -m "flake.lock: daily update" -- flake.lock
        git push || echo "warning: git push failed"
      fi
    '';
  };

  # Lets root push flake.lock over SSH without a trust-on-first-use prompt.
  programs.ssh.knownHosts."github.com".publicKey =
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl";

  # A failed flake update still lets the upgrade run with the current lock.
  systemd.services.nixos-upgrade = {
    wants = [ "flake-update.service" ];
    after = [ "flake-update.service" ];
  };

  system.autoUpgrade = {
    enable = true;
    flake = "${repoDir}#intelnuc";
    flags = [ "-L" ];
    dates = "04:00";
    randomizedDelaySec = "30min";
    allowReboot = true;
    rebootWindow = {
      lower = "03:30";
      upper = "06:00";
    };
  };

  system.stateVersion = "26.05";
}
