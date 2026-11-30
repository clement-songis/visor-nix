{
  config,
  lib,
  pkgs,
  ...
}:
let
  inherit (lib) mkOption types;

  cfg = config.boot.loader.visor;
  efi = config.boot.loader.efi;

  # A copy of the package's docs/boot.conf.schema.json: reading it from the
  # package would make option checks depend on a build. The package tests
  # that both stay identical.
  schema = lib.importJSON ./boot.conf.schema.json;
  globalKeys = lib.attrNames (removeAttrs schema.properties [ "entry" ]);
  entryKeys = lib.attrNames schema.properties.entry.properties;

  value = types.oneOf [
    types.bool
    types.int
    types.str
  ];
  settingsType = types.attrsOf value;

  unknownKeys = known: attrs: lib.subtractLists known (lib.attrNames attrs);

  renderValue =
    v:
    if lib.isBool v then
      (if v then "1" else "0")
    else if lib.isString v && lib.hasInfix " " v then
      ''"${v}"''
    else
      toString v;
  renderSettings =
    indent: attrs:
    lib.concatStrings (lib.mapAttrsToList (k: v: "${indent}${k} = ${renderValue v}\n") attrs);

  entryType = types.submodule (
    { name, ... }:
    {
      freeformType = settingsType;
      options = {
        name = mkOption {
          type = types.str;
          default = name;
          description = "Label shown in the menu.";
        };
        order = mkOption {
          type = types.int;
          default = 1000;
          description = "Entries are written by ascending order, then by attribute name.";
        };
      };
    }
  );
  sortedEntries = lib.sort (a: b: if a.order == b.order then a.name < b.name else a.order < b.order) (
    lib.attrValues cfg.entries
  );
  renderEntry = entry: "entry {\n" + renderSettings "    " (removeAttrs entry [ "order" ]) + "}\n";

  # The installer puts the generation entries, when written to boot.conf,
  # between these two parts.
  bootConf = {
    settings = renderSettings "" cfg.settings;
    entries = lib.concatStringsSep "\n" (
      lib.filter (s: s != "") [
        (lib.concatMapStringsSep "\n" renderEntry sortedEntries)
        cfg.extraConfig
      ]
    );
  };

  themeFiles = lib.mapAttrs (
    name: theme:
    if lib.isAttrs theme then
      pkgs.writeText "visor-theme-${name}.conf" (renderSettings "" theme)
    else
      theme
  ) cfg.themes;

  driversPackage = cfg.drivers.package.override { drivers = cfg.drivers.names; };

  # Generations are written as entry { } blocks in boot.conf instead of BLS
  # files when a per-entry key BLS cannot carry is needed.
  entryFormat = if cfg.encryption.enable || cfg.luks.enable then "conf" else "bls";

  installConfig = pkgs.writeText "visor-install.json" (
    builtins.toJSON {
      visorPath = cfg.package;
      inherit (cfg.package) efiFile efiPlatform;
      bootConf = bootConf;
      efiMountPoint = efi.efiSysMountPoint;
      canTouchEfiVariables = efi.canTouchEfiVariables;
      efiInstallAsRemovable = cfg.efiInstallAsRemovable;
      configurationLimit = cfg.configurationLimit;
      shim = cfg.shim;
      # Only read keyFile and the like when enabled: they have no default.
      signing = if cfg.signing.enable then cfg.signing else { enable = false; };
      additionalFiles = cfg.additionalFiles;
      files =
        cfg.files // lib.mapAttrs' (name: file: lib.nameValuePair "themes/${name}.conf" file) themeFiles;
      drivers = if cfg.drivers.names == [ ] then null else "${driversPackage}/share/efifs";
      inherit entryFormat;
      bootCounting = cfg.bootCounting;
      encryption = if cfg.encryption.enable then cfg.encryption else { enable = false; };
      luks = cfg.luks;
      nixPath = config.nix.package;
      efiBootMgrPath = pkgs.efibootmgr;
      sbsignPath = pkgs.sbsigntool;
      utilLinuxPath = pkgs.util-linux;
    }
  );

  blessScript = pkgs.writeShellScript "visor-bless-boot" ''
    set -euo pipefail
    booted=$(readlink -f /run/booted-system)
    spec=""
    case "$booted" in
      */specialisation/*) spec=''${booted##*/specialisation/}; booted=''${booted%/specialisation/*} ;;
    esac
    entries=${lib.escapeShellArg efi.efiSysMountPoint}/loader/entries
    shopt -s nullglob
    for link in /nix/var/nix/profiles/system-*-link /nix/var/nix/profiles/system-profiles/*-*-link; do
      [ "$(readlink -f "$link")" = "$booted" ] || continue
      name=''${link##*/}
      profile=''${name%-*-link}
      generation=''${name#"$profile"-}
      generation=''${generation%-link}
      stem="nixos-visor-$profile-$generation''${spec:+-$spec}"
      for file in "$entries/$stem+"*.conf; do
        mv "$file" "$entries/$stem.conf"
        echo "blessed $stem"
      done
    done
  '';
in
{
  imports = [
    (lib.mkRenamedOptionModule
      [ "boot" "loader" "visor" "maxGenerations" ]
      [ "boot" "loader" "visor" "configurationLimit" ]
    )
  ];

  options.boot.loader.visor = {
    enable = lib.mkEnableOption "the Visor boot manager";

    package = mkOption {
      type = types.package;
      default = pkgs.callPackage ../pkgs/visor/package.nix {
        inherit (cfg.build)
          profile
          features
          font
          fontSize
          ;
      };
      defaultText = lib.literalMD "Visor as packaged by this flake, built with {option}`boot.loader.visor.build`";
      description = "The Visor package to install.";
    };

    build = {
      profile = mkOption {
        type = types.enum [
          "minimal"
          "standard"
          "hardened"
          "ricer"
          "full"
          "custom"
        ];
        default = "full";
        description = "Visor feature profile. `custom` needs {option}`boot.loader.visor.build.features`.";
      };
      features = mkOption {
        type = types.listOf types.str;
        default = [ ];
        example = [
          "-capture"
          "-audio"
        ];
        description = ''
          Features to add (`+name`) to or remove (`-name`) from the profile;
          bare names replace it. `visor features` lists what a binary has.
        '';
      };
      font = mkOption {
        type = types.nullOr types.path;
        default = null;
        example = lib.literalExpression ''"''${pkgs.maple-mono.NF}/share/fonts/truetype/MapleMono-NF-Regular.ttf"'';
        description = "TTF font baked into the binary in place of JetBrains Mono.";
      };
      fontSize = mkOption {
        type = types.ints.positive;
        default = 128;
        description = "Pixel size the font is baked at.";
      };
    };

    settings = mkOption {
      type = settingsType;
      default = { };
      example = {
        timeout = 5;
        quiet = true;
        theme = "nord";
        background = "\\EFI\\visor\\backgrounds\\default.png";
      };
      description = ''
        Global settings of {file}`\EFI\visor\boot.conf`, keyed as in the file.
        Every key, its type and its default are described in Visor's
        [`boot.conf.example`](https://github.com/IO-ZetZor/Visor-BootManager/blob/main/boot.conf.example)
        and `docs/boot.conf.schema.json`; unknown keys fail the evaluation.
        Booleans are written as `1`/`0`.
      '';
    };

    entries = mkOption {
      type = types.attrsOf entryType;
      default = { };
      example = lib.literalExpression ''
        {
          windows = {
            name = "Windows 11";
            kernel = "\\EFI\\Microsoft\\Boot\\bootmgfw.efi";
            uuid = "81155795-e3ba-45fe-bc06-c3ffa4e404a2";
          };
        }
      '';
      description = ''
        `entry { }` blocks of {file}`boot.conf`, with the keys of Visor's
        entry format. Any entry turns off Visor's auto-detection (Windows,
        UKIs, other kernels): list them here then. NixOS generations are
        always listed.
      '';
    };

    extraConfig = mkOption {
      type = types.lines;
      default = "";
      description = "Lines appended to {file}`boot.conf`.";
    };

    themes = mkOption {
      type = types.attrsOf (types.either types.path settingsType);
      default = { };
      example = lib.literalExpression ''
        {
          dusk = { accent = "primary"; blur = true; };
          nord = ./nord.conf;
        }
      '';
      description = ''
        Themes installed as {file}`\EFI\visor\themes\<name>.conf`, as UI
        settings or as a file. Select one with `settings.theme`.
      '';
    };

    files = mkOption {
      type = types.attrsOf types.path;
      default = { };
      example = lib.literalExpression ''
        {
          "backgrounds/wall.png" = ./wall.png;
          "icons/nixos.png" = ./nixos.png;
          "logo.png" = ./logo.png;
        }
      '';
      description = ''
        Files installed under {file}`\EFI\visor\` (backgrounds, icons, sounds,
        logo, ...), replacing the bundled ones of the same name. Refer to them
        from {option}`settings` with `\EFI\visor\...` paths.
      '';
    };

    configurationLimit = mkOption {
      type = types.nullOr types.ints.positive;
      default = null;
      example = 20;
      description = ''
        Maximum number of latest generations in the boot menu. Useful to keep
        the ESP from running out of space. `null` keeps every generation.
      '';
    };

    efiInstallAsRemovable = lib.mkEnableOption null // {
      default = !efi.canTouchEfiVariables;
      defaultText = lib.literalExpression "!config.boot.loader.efi.canTouchEfiVariables";
      description = ''
        Also install the loader to the removable media path
        {file}`\EFI\BOOT\BOOT<arch>.EFI`, for firmware that ignores boot
        entries or for a USB drive.
      '';
    };

    shim = mkOption {
      type = types.nullOr types.path;
      default = null;
      example = lib.literalExpression "./shimx64.efi";
      description = ''
        A Microsoft-signed shim to start Visor through, for Secure Boot with a
        Machine Owner Key. Visor is installed as {file}`grubx64.efi` next to
        it, and the boot entry points at shim. Put MokManager
        ({file}`mmx64.efi`) next to it with {option}`additionalFiles`.
      '';
    };

    signing = {
      enable = lib.mkEnableOption "signing Visor, its drivers and the kernels with a local key";

      keyFile = mkOption {
        type = types.str;
        example = "/etc/secureboot/MOK.key";
        description = "Private key used to sign. A string, so the key stays out of the Nix store.";
      };

      certFile = mkOption {
        type = types.str;
        example = "/etc/secureboot/MOK.crt";
        description = "PEM certificate matching {option}`keyFile`, enrolled as a MOK or in `db`.";
      };
    };

    drivers = {
      names = mkOption {
        type = types.listOf types.str;
        default = [ ];
        example = [
          "ext2"
          "btrfs"
        ];
        description = ''
          EfiFs filesystem drivers installed to {file}`\EFI\visor\drivers\`,
          so Visor reads kernels from non-FAT partitions (`ext2` also reads
          ext3 and ext4). They are signed with {option}`signing` when enabled.
        '';
      };
      package = mkOption {
        type = types.package;
        default = pkgs.callPackage ../pkgs/efifs/package.nix { };
        defaultText = lib.literalMD "EfiFs as built for Visor, packaged by this flake";
        description = "EfiFs package, overridden with `drivers = names`.";
      };
    };

    bootCounting = {
      enable = lib.mkEnableOption ''
        boot counting: a new generation gets {option}`tries` attempts, and
        Visor falls back to the previous one once they are used up. A boot
        that reaches `boot-complete.target` marks the generation good'';
      tries = mkOption {
        type = types.ints.positive;
        default = 3;
        description = "Boot attempts of a new generation.";
      };
    };

    encryption = {
      enable = lib.mkEnableOption ''
        encrypting the kernels and initrds on the ESP (Visor's VISORENC
        format); Visor asks for the password before booting a generation'';
      passwordFile = mkOption {
        type = types.str;
        example = "/etc/secureboot/visor-password";
        description = "File holding the ASCII password. A string, so it stays out of the Nix store.";
      };
      iterations = mkOption {
        type = types.ints.between 100000 5000000;
        default = 600000;
        description = "PBKDF2 iterations deriving the key from the password.";
      };
    };

    luks = {
      enable = lib.mkEnableOption ''
        asking for the LUKS passphrase in Visor and handing it to the initrd
        as a keyfile, so a single prompt unlocks both an encrypted boot and the
        root volume'';
      preset = mkOption {
        type = types.enum [
          "systemd"
          "dracut"
          "mkinitcpio"
        ];
        default = "systemd";
        description = ''
          Keyfile convention of the initrd. NixOS' initrd is systemd-based; the
          scripted initrd of older releases has no keyfile support Visor knows.
        '';
      };
      confirm = lib.mkEnableOption "asking for the passphrase twice";
      verbose = lib.mkEnableOption "dropping `quiet` and `splash` so the initrd retry prompt shows";
    };

    snapshots = {
      enable = lib.mkEnableOption ''
        writing {file}`\EFI\visor\snapshots.conf` from snapper whenever a
        snapshot is taken, so btrfs snapshots of the root are bootable'';
      snapperConfig = mkOption {
        type = types.str;
        default = "root";
        description = "snapper configuration of the root filesystem.";
      };
      limit = mkOption {
        type = types.ints.positive;
        default = 12;
        description = "Newest snapshots listed.";
      };
    };

    installCli =
      lib.mkEnableOption "the `visor` command (status, doctor, features, config validate, convert)"
      // {
        default = true;
      };

    additionalFiles = mkOption {
      type = types.attrsOf types.path;
      default = { };
      example = lib.literalExpression ''
        { "EFI/visor/mmx64.efi" = ./mmx64.efi; }
      '';
      description = ''
        Files copied to the ESP. Each attribute name is the destination path
        relative to the ESP, its value the source file.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = pkgs.stdenv.hostPlatform.isx86_64 || pkgs.stdenv.hostPlatform.isAarch64;
        message = "Visor can only be installed on x86_64 and aarch64 platforms";
      }
      {
        assertion = pkgs.stdenv.hostPlatform.isEfi;
        message = "Visor can only be installed on UEFI platforms";
      }
      {
        assertion = unknownKeys globalKeys cfg.settings == [ ];
        message = "boot.loader.visor.settings: unknown keys ${toString (unknownKeys globalKeys cfg.settings)}; see Visor's boot.conf.example.";
      }
      {
        assertion = lib.all (theme: !lib.isAttrs theme || unknownKeys globalKeys theme == [ ]) (
          lib.attrValues cfg.themes
        );
        message = "boot.loader.visor.themes: unknown keys; see Visor's boot.conf.example.";
      }
      {
        assertion = !(cfg.bootCounting.enable && entryFormat == "conf");
        message = "boot.loader.visor.bootCounting needs BLS entries, which encryption and luks replace.";
      }
      {
        assertion = cfg.build.profile != "custom" || cfg.build.features != [ ];
        message = "boot.loader.visor.build.profile = \"custom\" needs build.features.";
      }
    ]
    ++ lib.mapAttrsToList (name: entry: {
      assertion = unknownKeys (entryKeys ++ [ "order" ]) entry == [ ];
      message = "boot.loader.visor.entries.${name}: unknown keys ${
        toString (unknownKeys (entryKeys ++ [ "order" ]) entry)
      }; see Visor's boot.conf.example.";
    }) cfg.entries;

    boot.loader.visor.settings.timeout = lib.mkIf (config.boot.loader.timeout != null) (
      lib.mkDefault config.boot.loader.timeout
    );

    boot.loader.grub.enable = lib.mkDefault false;

    environment.systemPackages = lib.mkIf cfg.installCli [ cfg.package.cli ];

    systemd.services.visor-bless-boot = lib.mkIf cfg.bootCounting.enable {
      description = "Mark the booted NixOS generation good for Visor";
      wantedBy = [ "multi-user.target" ];
      requires = [ "boot-complete.target" ];
      after = [
        "boot-complete.target"
        "local-fs.target"
      ];
      unitConfig.RequiresMountsFor = [ efi.efiSysMountPoint ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = blessScript;
      };
    };

    systemd.services.visor-snapshot-sync = lib.mkIf cfg.snapshots.enable {
      description = "Write Visor's snapshot manifest";
      path = [
        pkgs.snapper
        pkgs.util-linux
        pkgs.coreutils
        pkgs.gnugrep
        pkgs.gnused
      ];
      unitConfig.RequiresMountsFor = [ efi.efiSysMountPoint ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.escapeShellArgs [
          "${cfg.package}/share/visor/tools/visor-snapshot-sync"
          "--esp"
          efi.efiSysMountPoint
          "--config"
          cfg.snapshots.snapperConfig
          "--limit"
          (toString cfg.snapshots.limit)
          "--os"
          "NixOS"
        ];
      };
    };
    systemd.paths.visor-snapshot-sync = lib.mkIf cfg.snapshots.enable {
      wantedBy = [ "multi-user.target" ];
      pathConfig.PathChanged = "/.snapshots";
    };

    system = {
      # Common attribute for boot loaders so only one of them can be set at once.
      boot.loader.id = "visor";
      build.installBootLoader = pkgs.replaceVarsWith {
        src = ./visor-install.py;
        isExecutable = true;
        replacements = {
          python3 = pkgs.python3;
          configPath = installConfig;
        };
      };
    };
  };
}
