{
  lib,
  fetchurl,
  jq,
  stdenvNoCC,
  unzip,
}:

# The released WASM build: nixpkgs only has a builder for Go plugins, and this
# one is written in Rust. LyricsPriority refers to it by pname.
stdenvNoCC.mkDerivation (finalAttrs: {
  pname = "nd-lyrics";
  version = "9.2.0";

  src = fetchurl {
    url = "https://github.com/J0R6IT0/navidrome-lyrics-plugin/releases/download/v${finalAttrs.version}/nd-lyrics.ndp";
    hash = "sha256-UmK/7eNwAfoFpjyLvY856YbLrI3NiyV1R26PdRtK1cY=";
  };

  dontUnpack = true;
  nativeBuildInputs = [
    jq
    unzip
  ];

  installPhase = ''
    runHook preInstall
    install -Dm644 "$src" "$out/share/${finalAttrs.pname}.ndp"
    # The plugin finds nothing without a saved config. Navidrome's settings page
    # fills it in from the defaults in the plugin's schema, so do the same.
    unzip -p "$src" manifest.json | jq -cj '
      def defaults: map_values(select(has("default")) | .default);
      .config.schema.properties
      | (.providersList.items.properties | defaults) as $provider
      | defaults
      | .providersList |= map($provider + .)
    ' > "$out/share/config.json"
    runHook postInstall
  '';

  passthru.isNavidromePlugin = true;

  meta = {
    description = "Navidrome plugin that fetches lyrics from multiple sources";
    homepage = "https://github.com/J0R6IT0/navidrome-lyrics-plugin";
    license = lib.licenses.mit;
    sourceProvenance = [ lib.sourceTypes.binaryBytecode ];
  };
})
