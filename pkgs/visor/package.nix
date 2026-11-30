{
  lib,
  stdenv,
  fetchFromGitHub,
  gnu-efi,
  imagemagick,
  nixos-icons,
  makeWrapper,
  bash,
  coreutils,
  efibootmgr,
  findutils,
  gawk,
  gnugrep,
  gnused,
  util-linux,
  python3,
  ffmpeg-headless,

  # Feature profile: minimal, standard, hardened, ricer or full.
  profile ? "full",
  # Feature adjustments on top of the profile, e.g. [ "-capture" "+audio" ];
  # bare names replace the profile. `make list-features` lists them.
  features ? [ ],
  # TTF baked into the binary in place of the bundled JetBrains Mono.
  font ? null,
  fontSize ? 128,
}:

let
  archids = {
    x86_64-linux = {
      arch = "x86_64";
      efiPlatform = "x64";
    };
    aarch64-linux = {
      arch = "aarch64";
      efiPlatform = "aa64";
    };
  };

  inherit
    (archids.${stdenv.hostPlatform.system}
      or (throw "unsupported system: ${stdenv.hostPlatform.system}")
    )
    arch
    efiPlatform
    ;

  pythonForTools = python3.withPackages (ps: [
    ps.pillow
    ps.numpy
  ]);
in

stdenv.mkDerivation (finalAttrs: {
  pname = "visor";
  version = "1.6.2";

  src = fetchFromGitHub {
    owner = "IO-ZetZor";
    repo = "Visor-BootManager";
    tag = "v${finalAttrs.version}";
    hash = "sha256-VBdax3xWyr5VLEILtbBSkuPIHRrZsebOs5OK0sp+qiw=";
  };

  outputs = [
    "out"
    "cli"
  ];

  nativeBuildInputs = [
    imagemagick
    makeWrapper
  ]
  ++ lib.optional (font != null) pythonForTools;

  buildInputs = [ gnu-efi ];

  hardeningDisable = [ "all" ];

  # Visor picks an entry's icon from a fixed list of distribution names and
  # falls back to linux.png; add NixOS to it.
  postPatch = ''
    substituteInPlace src/config/config_util.c \
      --replace-fail '{ L"void",       L"void.png" },' \
                     '{ L"void",       L"void.png" },
        { L"nixos",      L"nixos.png" },'
  '';

  preBuild = lib.optionalString (font != null) ''
    python3 tools/bake_font.py ${font} ${toString fontSize} jetbrains src/gui/font_jetbrains.c
  '';

  makeFlags = [
    "ARCH=${arch}"
    "CC=${stdenv.cc.targetPrefix}cc"
    "OBJCOPY=${stdenv.cc.targetPrefix}objcopy"
    "VISOR_VERSION=${finalAttrs.version}"
    "GNU_EFI_INC=${gnu-efi}/include/efi"
    "CRT0=${gnu-efi}/lib/crt0-efi-${arch}.o"
    "GNU_EFI_LIB=${gnu-efi}/lib/"
    "PROFILE=${profile}"
  ]
  ++ lib.optional (features != [ ]) "FEATURES=${lib.concatStringsSep "," features}";

  installPhase = ''
    runHook preInstall

    share=$out/share/visor
    install -Dm644 visor_${efiPlatform}.efi $share/visor_${efiPlatform}.efi
    install -Dm644 boot.conf.example $share/boot.conf.example
    install -Dm644 docs/boot.conf.schema.json $share/boot.conf.schema.json
    install -Dm644 -t $share/icons assets/icons/*.png
    install -Dm644 -t $share/backgrounds assets/backgrounds/*.png
    install -Dm644 assets/logo.png $share/logo.png
    magick ${nixos-icons}/share/icons/hicolor/256x256/apps/nix-snowflake.png \
      -resize 300x300 -background none -gravity center -extent 320x320 \
      -depth 8 PNG32:$share/icons/nixos.png

    install -Dm755 -t $share/tools tools/visor_encrypt.py tools/vbg_encode.py tools/visor-snapshot-sync
    install -Dm644 -t $share/tools tools/check_config_keys.py tools/filter_config.py

    sed 's/^CLI_VERSION="@VISOR_CLI_VERSION@"$/CLI_VERSION="${finalAttrs.version}"/' visor > visor-cli
    install -Dm755 visor-cli $cli/bin/visor
    wrapProgram $cli/bin/visor \
      --set-default VISOR_LIB_DIR $share \
      --set-default VISOR_DATA_DIR $share \
      --prefix PATH : ${
        lib.makeBinPath [
          bash
          coreutils
          efibootmgr
          findutils
          gawk
          gnugrep
          gnused
          util-linux
          pythonForTools
          ffmpeg-headless
        ]
      }

    runHook postInstall
  '';

  passthru = {
    inherit efiPlatform;
    efiFile = "share/visor/visor_${efiPlatform}.efi";
  };

  meta = {
    description = "Minimal, fast, graphical UEFI boot manager";
    homepage = "https://github.com/IO-ZetZor/Visor-BootManager";
    license = lib.licenses.bsd2;
    platforms = builtins.attrNames archids;
    mainProgram = "visor";
  };
})
