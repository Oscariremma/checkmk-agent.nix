{
  stdenv,
  lib,
  fetchFromGitHub,
  makeWrapper,
  callPackage,
  linkFarm,

  # Derivations for `plugins`:
  # All executables in PLUGINSDIR will simply be executed and their
  # output appended to the output of the agent. Plugins define their own
  # sections and must output headers with '<<<' and '>>>'
  plugins ? [ ],
  plugins-async ? [ ],

  # Derivations for `local`:
  # All executables in LOCALDIR will by executables and their
  # output inserted into the section <<<local>>>. Please
  # refer to online documentation for details about local checks.
  local ? [ ],
  local-async ? [ ],

  bash,
  systemd,
  procps,
  util-linux,
  gnugrep,
  perl,
  coreutils,
  findutils,
  iproute2,
  lnxSupport ? true,
  ethtool,
  multipathSupport ? false,
  multipath-tools,
  gnused,
  python3,
  encryptionSupport ? true,
  openssl,
  gawk,
  zfsSupport ? false,
  zfs,
  lvmSupport ? false,
  lvm2,
  ovsSupport ? false,
  openvswitch,
  chronySupport ? false,
  chrony,
  ipmiSupport ? false,
  ipmitool,
  freeipmi,
  dmraidSupport ? false,
  dmraid,
  megaraidSupport ? false,
  storcli,
  megacli,
  postfixSupport ? true,
  postfix,
  vinylCacheSupport ? false,
  vinyl-cache,
  ntpdSupport ? false,
  ntp,
}:
let
  version = "2.5.0p22";
  src = fetchFromGitHub {
    owner = "Checkmk";
    repo = "checkmk";
    tag = "v${version}";
    hash = "sha256-MkessWWAYsOl4D+ettyuT5wOyMTqzDX3qfGaE0vKwOw=";
  };

  executableName = p: p.meta.mainProgram or (lib.getName p);

  asyncCheckIntervals = map (check: check.interval) (plugins-async ++ local-async);

  mkChecksDirectory =
    name: checks: asyncChecks:
    linkFarm name (
      map (p: {
        name = executableName p;
        path = lib.getExe p;
      }) checks
      ++ map (
        p:
        assert builtins.isInt p.interval && p.interval > 0;
        {
          name = "${toString p.interval}/${executableName p.package}";
          path = lib.getExe p.package;
        }
      ) asyncChecks
    );

  agentLibDir =
    (linkFarm "checkmk-agent-lib" [
      {
        name = "plugins";
        path = mkChecksDirectory "checkmk-plugins" plugins plugins-async;
      }
      {
        name = "local";
        path = mkChecksDirectory "checkmk-local" local local-async;
      }
    ]).overrideAttrs
      {
        passthru = { inherit asyncCheckIntervals; };
      };

  cmk-agent-ctl = callPackage (
    {
      lib,
      rustPlatform,
      pkg-config,
      perl,
      openssl,
      ...
    }:
    rustPlatform.buildRustPackage (finalAttrs: rec {
      pname = "cmk-agent-ctl";
      inherit version src;

      strictDeps = true;
      __structuredAttrs = true;

      cargoHash = "sha256-XBS5XyN2bcrEv9/gMbQ0holEGjYOGoUkshebMcoSBwU=";
      cargoBuildFlags = [
        "-p"
        "cmk-agent-ctl"
      ];

      nativeBuildInputs = [
        pkg-config
        perl
        rustPlatform.bindgenHook
      ];

      buildInputs = [ openssl ];

      doCheck = false;

      env = {
        CMK_VERSION = version;
        OPENSSL_DIR = "${openssl.dev}";
        OPENSSL_LIB_DIR = "${openssl.out}/lib";
        OPENSSL_INCLUDE_DIR = "${openssl.dev}/include";
        PKG_CONFIG_ALLOW_CROSS = "1";
      };

      meta = {
        description = "Checkmk - Best-in-class infrastructure & application monitoring";
        homepage = "https://github.com/Checkmk/checkmk";
        changelog = "https://github.com/Checkmk/checkmk/blob/${finalAttrs.src.rev}/CHANGES";
        license = lib.licenses.gpl2;
        platforms = lib.platforms.linux;
        maintainers = [
          {
            name = "Oscar Eriksson";
            github = "Oscariremma";
          }
        ];
        mainProgram = "cmk-agent-ctl";
      };
    })
  ) { };

  waitmax = callPackage (
    { stdenv, ... }:
    stdenv.mkDerivation {
      pname = "waitmax";
      inherit version src;

      strictDeps = true;
      __structuredAttrs = true;

      buildPhase = ''
        runHook preBuild

        $CC -s -Wall -Wextra -O3 -o waitmax agents/waitmax.c

        runHook postBuild
      '';

      installPhase = ''
        runHook preInstall

        mkdir -p $out/bin
        install -D -m 0555 waitmax $out/bin

        runHook postInstall
      '';

      meta = {
        mainProgram = "waitmax";

        inherit (cmk-agent-ctl.meta)
          description
          platforms
          homepage
          changelog
          license
          maintainers
          ;
      };
    }
  ) { };
in
stdenv.mkDerivation {
  pname = "checkmk-agent";
  inherit version src;

  strictDeps = true;
  __structuredAttrs = true;

  nativeBuildInputs = [ makeWrapper ];

  buildInputs = [ bash ];

  dontBuild = true;

  installPhase = ''
    runHook preInstall

    mkdir -p $out/bin $out/lib/systemd/system

    for bin in agents/{*.linux,mk-job}; do
      install -D -m 0555 "$bin" "$out/bin/$(basename $bin .linux)"
    done

    install -D -m 0555 ${lib.getExe cmk-agent-ctl} "$out/bin"
    install -D -m 0555 ${lib.getExe waitmax} "$out/bin"

    ${lib.strings.optionalString postfixSupport ''
      substituteInPlace "$out/bin/check_mk_agent" --replace-fail /usr/sbin/ssmtp ${postfix}
    ''}

    ${lib.optionalString vinylCacheSupport ''
      substituteInPlace "$out/bin/check_mk_agent" --replace-fail varnishstat vinylstat
    ''}

    for cfg in agents/scripts/super-server/0_systemd/*.{service,socket,fallback}; do
      substitute "$cfg" "$out/lib/systemd/system/$(basename $cfg)" \
        --replace-quiet /usr/bin/waitmax $out/bin/waitmax \
        --replace-quiet /usr/bin/check_mk_agent $out/bin/check_mk_agent \
        --replace-quiet /usr/bin/check_mk_caching_agent $out/bin/check_mk_caching_agent \
        --replace-quiet /usr/bin/cmk-agent-ctl $out/bin/cmk-agent-ctl \
        --replace-quiet /usr/bin/mk-job $out/bin/mk-job
    done

    wrapProgram $out/bin/cmk-agent-ctl \
      --set PATH $out/bin \
      --set MK_TMPDIR /tmp \
      --set MK_CONFDIR /etc/check_mk \
      --set MK_VARDIR /var/lib/check_mk_agent

    wrapProgram $out/bin/mk-job \
      --set PATH ${
        lib.makeBinPath [
          coreutils
          gnugrep
          procps
        ]
      }:$out/bin

    wrapProgram $out/bin/check_mk_caching_agent \
      --set PATH ${
        lib.makeBinPath [
          coreutils
          util-linux
        ]
      }:$out/bin

    wrapProgram $out/bin/check_mk_agent \
      --set MK_BIN $out \
      --set MK_TMPDIR /tmp \
      --set MK_CONFDIR /etc/check_mk \
      --set MK_LOGDIR /var/log/check_mk_agent \
      --set MK_VARDIR /var/lib/check_mk_agent \
      --set MK_LIBDIR ${toString agentLibDir} \
      --set PATH ${
        lib.makeBinPath (
          [
            procps
            coreutils
            findutils
            perl
            systemd
            python3
            gnugrep
            gawk
            gnused
            util-linux
            iproute2
          ]
          ++ lib.optional encryptionSupport openssl
          ++ lib.optionals ipmiSupport [
            ipmitool
            freeipmi
          ]
          ++ lib.optional ovsSupport openvswitch
          ++ lib.optional vinylCacheSupport vinyl-cache
          ++ lib.optional postfixSupport postfix
          ++ lib.optionals megaraidSupport [
            megacli
            storcli
          ]
          ++ lib.optional ntpdSupport ntp
          ++ lib.optional dmraidSupport dmraid
          ++ lib.optional lnxSupport ethtool
          ++ lib.optional lvmSupport lvm2
          ++ lib.optional chronySupport chrony
          ++ lib.optional multipathSupport multipath-tools
          ++ lib.optional zfsSupport zfs
        )
      }:$out/bin

    runHook postInstall
  '';

  passthru = {
    inherit cmk-agent-ctl agentLibDir;
  };

  inherit (cmk-agent-ctl) meta;
}
