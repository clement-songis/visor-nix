{
  lib,
  stdenvNoCC,
  fetchurl,
  binutils-unwrapped,
  gawk,

  # Filesystem drivers to ship, by EfiFs name (ext2 also reads ext3/ext4).
  drivers ? [
    "ext2"
    "btrfs"
  ],
}:

let
  release = lib.importJSON ./drivers.json;

  efiPlatform =
    {
      x86_64-linux = "x64";
      aarch64-linux = "aa64";
    }
    .${stdenvNoCC.hostPlatform.system}
      or (throw "unsupported system: ${stdenvNoCC.hostPlatform.system}");

  fetchDriver =
    name:
    let
      hash =
        release.drivers.${name}.${efiPlatform}
          or (throw "EfiFs has no ${name} driver for ${efiPlatform}; available: ${lib.concatStringsSep ", " (lib.attrNames release.drivers)}");
    in
    fetchurl {
      url = "https://github.com/IO-ZetZor/EfiFs/releases/download/${release.tag}/${name}_${efiPlatform}.efi";
      inherit hash;
    };
in

# Visor's build of EfiFs, which adds a firmware read cache on top of upstream.
# Its releases are only binaries.
stdenvNoCC.mkDerivation {
  pname = "visor-efifs";
  version = release.tag;

  dontUnpack = true;

  nativeBuildInputs = [
    binutils-unwrapped
    gawk
  ];

  # shim refuses images without an .sbat section, and EfiFs ships none: add
  # one at the first free 4 KiB-aligned address, as upstream's shim guide does.
  buildPhase = ''
    runHook preBuild

    printf 'sbat,1,SBAT Version,sbat,1,https://github.com/rhboot/shim/blob/main/SBAT.md\nefifs,1,EfiFs,efifs,1,https://github.com/pbatard/efifs\n' > sbat.csv
    mkdir drivers
    ${lib.concatMapStrings (name: ''
      src=${fetchDriver name}
      dest=drivers/${name}_${efiPlatform}.efi
      end=$(objdump -h "$src" | awk '/^ *[0-9]+ /{v=strtonum("0x"$4)+strtonum("0x"$3); if(v>m)m=v} END{printf "0x%x", int((m+4095)/4096)*4096}')
      objcopy --add-section .sbat=sbat.csv \
        --set-section-flags .sbat=contents,alloc,load,readonly,data \
        --change-section-address .sbat="$end" "$src" "$dest"
    '') drivers}

    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    install -Dm644 -t $out/share/efifs drivers/*.efi
    runHook postInstall
  '';

  meta = {
    description = "EFI filesystem drivers, as built for Visor";
    homepage = "https://github.com/IO-ZetZor/EfiFs";
    license = lib.licenses.gpl3Plus;
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
    platforms = [
      "x86_64-linux"
      "aarch64-linux"
    ];
  };
}
