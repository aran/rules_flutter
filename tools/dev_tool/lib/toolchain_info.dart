/// Extracts Flutter toolchain paths from Bazel.
///
/// Two sources, answering two different questions:
///
///  * [resolveToolchainPaths] finds the Flutter host toolchain repo in a
///    workspace's Bazel output base and takes the `dart` a run starts DevTools
///    and the e2e harness with out of it. It answers before anything is built,
///    which is why it is here and not read off a build.
///  * [parseDevConfig] reads the `_dev_config.json` a `flutter_application` or
///    `flutter_web_bundle` emits, which is what the *build* resolved. Every
///    compiler input — `dartaotruntime`, the frontend server snapshot, the
///    patched SDK — comes from there and never from the output base: a
///    workspace can declare several SDKs and custom engines, and only the
///    build knows which one an app is compiled with.
import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io';

import 'package:path/path.dart' as p;

import 'dev_tool_exception.dart';
import 'web_bundle_facts.dart' show NotAWebBundle;

/// Toolchain paths resolved from Bazel.
class ToolchainPaths {
  final String dart;

  ToolchainPaths({required this.dart});
}

/// How [resolveToolchainPaths] reaches bazel.
///
/// Required, with no default that spawns `bazel` itself: in the dev tool this
/// is `Bazel.run`, so the analysis that fetches the toolchain — minutes, on a
/// fresh output base — is one a stopped run can stop. A default would be a way
/// to run bazel that nothing stops. It is also the seam a test here needs: a
/// test target runs inside a Bazel sandbox, where nesting a `bazel` invocation
/// is not possible (see the comment on the analysis targets in this package's
/// BUILD file), so the failures below cannot be provoked without one.
typedef BazelRunner = Future<ProcessResult> Function(
  List<String> args, {
  required String workingDirectory,
});

/// What the Flutter host toolchain repo for [platform] is called inside an
/// output base, in each of the two positions `rules_flutter` can occupy.
///
/// A module extension's repos are named `<canonical repo of the module that
/// DEFINES the extension>+<extension>+<repo>`. This extension is defined in
/// `rules_flutter`, whose own canonical repo name is `''` when it is the root
/// module and `rules_flutter+` when it is a dependency — so there are exactly
/// two possible names, a workspace resolves `rules_flutter` in one position or
/// the other, and never both. This is an enumeration of a two-valued fact, not
/// a search: at most one of these exists in any one output base.
List<String> flutterToolchainRepoNames(String platform) => [
  'rules_flutter++flutter+flutter_$platform',
  '+flutter+flutter_$platform',
];

/// Resolve Flutter toolchain paths from Bazel for a given target.
///
/// [workspace] must be the consumer's workspace root — it's used as the spawned
/// bazel process's `workingDirectory` so the call works under `bazel run`
/// (where `Directory.current` is the runfiles execroot).
///
/// Runs before anything is built, because the run needs its `dart` before the
/// build has said anything. That is
/// what makes the analysis below load-bearing rather than incidental: on a
/// workspace whose output base has never been built there is no external repo
/// to find yet, and this is the call that creates it.
///
/// [buildFlags] are the configuration flags the run's own build uses. The
/// analysis has to see that configuration: an iOS simulator app is refused at
/// analysis outside `-c dbg`.
///
/// It is `bazel build --nobuild` rather than `bazel fetch`, so that it is the
/// same command as the build after it: a wrapper that adds options to builds
/// (an execution platform, say) adds them here too, and Bazel keeps this
/// analysis for that build. `bazel fetch` gets neither, and an execution
/// platform missing from it once made the same tool compile twice, a
/// conflict that failed the run before it built anything.
Future<ToolchainPaths> resolveToolchainPaths(
  String target, {
  required String workspace,
  required BazelRunner runBazel,
  List<String> buildFlags = const [],
}) async {
  final info = await runBazel([
    'info',
    'output_base',
  ], workingDirectory: workspace);
  if (info.exitCode != 0) {
    throw DevToolException(
      'Could not read the Bazel output base for $workspace.\n'
      '  cd $workspace && bazel info output_base\n'
      '  exit ${info.exitCode}\n'
      '${_tail(info.stderr as String)}',
    );
  }
  final outputBase = (info.stdout as String).trim();

  final platform = detectHostPlatform();
  final externalBase = p.join(outputBase, 'external');
  final candidates = flutterToolchainRepoNames(platform);

  var externalDir = _existingRepo(externalBase, candidates);
  if (externalDir == null) {
    // Analysing the target is what resolves the
    // Flutter toolchain and materializes its repo. Its result is checked: this
    // is the first bazel command a run makes, so every way the workspace is
    // unusable surfaces here, and discarding it would turn all of them into
    // "could not find Flutter toolchain".
    final analysis = await runBazel([
      'build',
      '--nobuild',
      target,
      ...buildFlags,
    ], workingDirectory: workspace);
    if (analysis.exitCode != 0) {
      throw DevToolException(
        'Could not analyse $target, so the Flutter toolchain was never '
        'materialized.\n'
        '  cd $workspace && bazel build --nobuild '
        '${[target, ...buildFlags].join(' ')}\n'
        '  exit ${analysis.exitCode}\n'
        '${_tail(analysis.stderr as String)}',
      );
    }
    externalDir = _existingRepo(externalBase, candidates);
  }
  if (externalDir == null) {
    throw DevToolException(
      '`bazel build --nobuild $target` succeeded but left no Flutter '
      'toolchain in '
      '$externalBase.\n'
      'Looked for: ${candidates.join(', ')}.\n'
      'That means $target resolves no rules_flutter toolchain — check that '
      'rules_flutter is a dependency of the workspace and that $target '
      'is a Flutter target.',
    );
  }

  final dartBin = Platform.isWindows ? 'dart.exe' : 'dart';
  return ToolchainPaths(dart: p.join(externalDir, 'dart-sdk', 'bin', dartBin));
}

/// Whichever of [candidates] exists under [externalBase], or null.
///
/// At most one can: see [flutterToolchainRepoNames].
String? _existingRepo(String externalBase, List<String> candidates) {
  for (final name in candidates) {
    final dir = p.join(externalBase, name);
    if (Directory(dir).existsSync()) return dir;
  }
  return null;
}

/// The last few lines of [output], so a failure names its own cause without
/// pasting a whole Bazel run into one exception message.
///
/// Bazel writes its diagnostics — `ERROR:` lines included — to stderr, which is
/// what every caller here passes.
String _tail(String output, {int lines = 40}) {
  final trimmed = output.trimRight();
  // Said rather than left blank: a message that trails off after "exit 2" reads
  // as truncated output, when what happened is that bazel explained nothing.
  if (trimmed.isEmpty) return '(bazel wrote nothing to stderr)';
  final all = trimmed.split('\n');
  if (all.length <= lines) return trimmed;
  return all.sublist(all.length - lines).join('\n');
}

String detectHostPlatform() {
  final os = Platform.operatingSystem;
  final arch = detectArch();

  switch (os) {
    case 'macos':
      return 'darwin-$arch';
    case 'linux':
      return 'linux-$arch';
    case 'windows':
      return 'windows-$arch';
    default:
      throw UnsupportedError('Unsupported OS: $os');
  }
}

String detectArch() {
  final abi = Abi.current();
  if (abi == Abi.macosArm64 ||
      abi == Abi.linuxArm64 ||
      abi == Abi.windowsArm64) {
    return 'arm64';
  }
  return 'x64';
}

/// Paths to web SDK artifacts for DDC dev mode.
class WebToolchainPaths {
  final String ddcOutlineDill;
  final String librariesSpec;
  final String dartSdkJs;
  final String ddcModuleLoaderJs;
  final String stackTraceMapperJs;
  final String dartSdkRoot;

  WebToolchainPaths({
    required this.ddcOutlineDill,
    required this.librariesSpec,
    required this.dartSdkJs,
    required this.ddcModuleLoaderJs,
    required this.stackTraceMapperJs,
    required this.dartSdkRoot,
  });
}

/// Dev config parsed from `_dev_config.json` emitted by `flutter_web_bundle`
/// in debug mode.
///
/// Contains engine revision, version, host toolchain paths, and dart-sdk root.
class DevConfig {
  final String engineRevision;
  final String flutterVersion;
  final String dartSdkRoot;
  final String dartaotruntime;
  final String frontendServer;
  final String patchedSdkRoot;

  /// The app's entrypoint as a package: URI (e.g. `package:my_app/main.dart`)
  /// or exec-root-relative path if package_name was not set.
  final String appEntrypoint;

  /// Absolute path to the hot-reload package_config (distinct from the build
  /// one): for a source-assembled app its rootUri uses [filesystemScheme] so it
  /// resolves across the live source tree + generated bazel-out roots. Empty
  /// when the build did not emit one (e.g. web dev configs).
  final String devPackageConfig;

  /// Absolute path to the **build** package_config — the one whose `rootUri`s
  /// are ordinary paths, so a `package:` URI resolved through it can be opened
  /// as a file. Web only; empty for a native config.
  ///
  /// Deliberately a second field rather than a second use of
  /// [devPackageConfig]. The two answer different questions and a
  /// source-assembled app is where they diverge: the dev config's `rootUri` is
  /// `<filesystemScheme>:///<package_root>`, which the frontend_server resolves
  /// through `--filesystem-root` and `Uri.toFilePath()` refuses outright. The
  /// compiler wants the dev one (live sources); DWDS wants this one, because
  /// its job is to read the source off disk and show it. Handed the dev one it
  /// throws `Cannot extract a file path from a org-dartlang-app URI` on every
  /// first-party library and the debugger shows a blank pane.
  final String buildPackageConfig;

  /// Absolute `--filesystem-root` dirs the frontend_server searches for
  /// [filesystemScheme] URIs (live source roots, then generated bazel-out
  /// roots). Empty unless the app package is source-assembled.
  final List<String> filesystemRoots;

  /// The `--filesystem-scheme` paired with [filesystemRoots] (e.g.
  /// `org-dartlang-app`). Empty when [filesystemRoots] is empty.
  final String filesystemScheme;

  /// Absolute paths of the generated files in the app package; re-stat'd after
  /// a rebuild to add changed ones to the reload invalidation set. Parallel to
  /// [generatedSourceUris].
  final List<String> generatedSourcePaths;

  /// The `package:` URIs of the generated files, parallel to
  /// [generatedSourcePaths] (so the dev tool invalidates the right library
  /// without inferring a URI from a path).
  final List<String> generatedSourceUris;

  /// The workspace-relative directory each package's first-party assets come
  /// from, by the archive path prefix they are bundled under: `''` for the
  /// application, `packages/<name>/` for a library.
  ///
  /// Declared by the build: an asset is bundled under its path in its package
  /// (`assets/a.png`), which says nothing of where in the workspace the
  /// package is. Pub packages' and the SDK's assets are not here: no workspace
  /// file feeds them.
  final Map<String, String> assetRoots;

  /// Every shader the bundle carries, by archive path, with the
  /// workspace-relative files it is compiled from (the shader and what it may
  /// `#include`; none for a shader from another repository).
  ///
  /// Declared by the build: a package's shader is bundled at
  /// `packages/<pkg>/…`, a path no workspace file has, so the bundle cannot
  /// say what to watch for it, nor which of its entries are shaders at all.
  final Map<String, List<String>> shaders;

  /// Absolute paths of the loose native libraries (`native_deps`) this build
  /// wrote, declared by the build rather than found by searching the outputs.
  ///
  /// These are the files a running app has `dlopen`ed, which no reload can
  /// replace — see `NativeLibsWatch`, which re-stats them after a rebuild to
  /// catch an increment about to be injected over stale machine code. Empty for
  /// an app with no `native_deps`, and always empty on web, whose rules have no
  /// such attribute.
  final List<String> nativeLibs;

  /// Per library in [nativeLibs], the files its bindings were generated from —
  /// whatever its build declared through `flutter_native_library`.
  ///
  /// Every entry of [nativeLibs] is a key, so an empty list means "nothing
  /// describes this library's bindings" rather than "this library is not
  /// bundled". The dev tool needs to tell those apart: the first makes a
  /// rebuilt library withhold a reload, the second would mean there is nothing
  /// to check.
  final Map<String, List<String>> nativeLibContracts;

  /// Per library in [nativeLibs], the first-party sources it is built from,
  /// workspace-relative.
  ///
  /// What lets a reload see a native edit in an app that runs no build of its
  /// own. Empty for a library whose sources all live in other repositories — a
  /// pub package's prebuilt — which no edit between reloads can move.
  final Map<String, List<String>> nativeLibSources;

  /// First-party source packages (app + local deps) as `{name, packageRoot}`,
  /// where `packageRoot` is workspace-relative. Drives the [SourceUriResolver]
  /// so a live edit in any of these packages maps to its `package:` URI. Empty
  /// for web dev configs only if the build emitted none.
  final List<({String name, String packageRoot})> sourcePackages;

  /// The sources outside every package that the app compiles under
  /// [filesystemScheme], as `{path, uri}` with `path` workspace-relative: a
  /// `main` outside its package's `lib/`, and the `srcs` beside it.
  ///
  /// Declared by the build rather than discovered, because the build's compile
  /// can read nothing it does not declare — so this is every such file there
  /// is. Without it an edit to one maps to no package and a reload drops it.
  /// Empty for an app whose `main` has a `package:` URI.
  final List<({String path, String uri})> appSources;

  /// Merged user defines (target `defines` attr + the extra_dart_defines
  /// flag) the app was built with. Replayed as -D launch flags on the
  /// resident frontend_server so hot reload/restart recompiles see the same
  /// String.fromEnvironment values as the initial build.
  final List<String> dartDefines;

  /// Per-platform generated plugin registrants (`_PluginRegistrant`), keyed
  /// by Flutter platform (`android`, `ios`, `linux`, `macos`, `windows`).
  ///
  /// A map rather than one file because the dev build runs in the HOST
  /// configuration while the app can be running on a different platform:
  /// `generate_dart_plugin_registrant` filters plugins by platform, so the
  /// host-config registrant is filtered for the host — on an iOS run from a
  /// macOS host that registers the macOS plugin set after a hot restart,
  /// silently. The rules emit one registrant per platform and the dev tool
  /// picks the entry matching [BuildInfo.targetPlatform] via [registrantFor].
  ///
  /// The chosen file is compiled into the dev tool's dills via `--source` and
  /// advertised with `-Dflutter.dart_plugin_registrant` so the engine's
  /// pre-main hook keeps firing after hot restart. An empty value states that
  /// platform has no Dart plugins and no agent to register. Values are
  /// absolutized by [parseDevConfig].
  final Map<String, String> dartPluginRegistrants;

  /// Absolute path to the generated Flutter **web** plugin registrant
  /// (`registerPlugins()`), or `''` when the app has no web plugins.
  ///
  /// Distinct from [dartPluginRegistrants]: the native registrant is injected
  /// into the isolate via `--source` + `-Dflutter.dart_plugin_registrant` and
  /// invoked by the engine before `main()`, while the web registrant is
  /// imported by the synthetic web entrypoint and called from
  /// `ui_web.bootstrapEngine(registerPlugins: …)`.
  final String webPluginRegistrant;

  /// Absolute path to the staged AI-agent service extensions
  /// (`registerRulesFlutterAgentExtensions()`), or `''` for a config that
  /// predates them.
  ///
  /// Web only, and for the DDC dev loop: the dev tool imports it from the
  /// synthetic entrypoint it generates and reaches it through DWDS. The native
  /// rules compile the same source into the app's kernel; a debug web bundle
  /// compiles it in too, behind the bridge that serves it without a VM service
  /// (`dev_tool_support/web_bridge.dart`), and needs nothing from this field.
  final String agentExtensions;

  /// Absolute path to the bootstrap the dev server answers
  /// `/flutter_bootstrap.js` with. `''` for a native config, which has no page
  /// to boot.
  ///
  /// The build substitutes it, from the same `bootstrap_js` template the bundle
  /// ships, with the DDC build config a `-d chrome` run compiles under. A
  /// bootstrap generated by the dev tool instead would ignore the target's
  /// template and every `web_defines` entry that referenced it, so a define
  /// would work on `bazel build` and silently do nothing on `run`.
  final String flutterBootstrapJs;

  /// Language experiments the app was built with, as bare names (`records`),
  /// not as flags.
  ///
  /// The build spells them one way and the frontend server another, so the
  /// spelling belongs to whoever writes the command line — [CompilerConfig],
  /// which turns each into `--enable-experiment=<name>`. They go on the
  /// resident compiler's own argv, which is what makes them apply to the
  /// initial compile and to every recompile after it: an experiment is a
  /// property of the process, not of a request.
  ///
  /// Without them a source using an experiment fails in the frontend server
  /// with a parse error pointing at the syntax rather than at the missing
  /// flag.
  final List<String> enableExperiments;

  /// Whether DDC's native null assertions are on — `nativeNonNullAsserts` in
  /// the generated main module.
  ///
  /// True unless the build says otherwise, matching the rules' attr default
  /// (which in turn matches `flutter build web`). Read rather than assumed
  /// because the dev loop generates `main_module.bootstrap.js` itself: a build
  /// that turned this off would otherwise get it silently back on under the dev
  /// loop.
  final bool nativeNullAssertions;

  DevConfig({
    required this.engineRevision,
    required this.flutterVersion,
    required this.dartSdkRoot,
    required this.dartaotruntime,
    required this.frontendServer,
    required this.patchedSdkRoot,
    required this.appEntrypoint,
    this.devPackageConfig = '',
    this.buildPackageConfig = '',
    this.filesystemRoots = const [],
    this.filesystemScheme = '',
    this.generatedSourcePaths = const [],
    this.generatedSourceUris = const [],
    this.assetRoots = const {},
    this.shaders = const {},
    this.nativeLibs = const [],
    this.nativeLibContracts = const {},
    this.nativeLibSources = const {},
    this.sourcePackages = const [],
    this.appSources = const [],
    this.dartDefines = const [],
    this.dartPluginRegistrants = const {},
    this.webPluginRegistrant = '',
    this.agentExtensions = '',
    this.flutterBootstrapJs = '',
    this.enableExperiments = const [],
    this.nativeNullAssertions = true,
  });

  /// The registrant for the platform the app is running on, from
  /// [BuildInfo.targetPlatform].
  ///
  /// A missing key is rules/dev-tool version skew or an unknown platform
  /// string, and it fails by name — falling back to another platform's
  /// registrant is exactly the silent wrong-plugin-set bug the map exists to
  /// prevent. An empty value is a real answer: no registrant on this platform.
  String registrantFor(String platform) {
    final registrant = dartPluginRegistrants[platform];
    if (registrant == null) {
      throw DevToolException(
        'the dev config carries no plugin registrant for platform '
        '"$platform" (it has: ${dartPluginRegistrants.keys.join(', ')}). '
        'The app and this dev tool were built from different revisions of '
        'rules_flutter.',
      );
    }
    return registrant;
  }

  /// Generated files as `{package: URI → absolute path}` for reload
  /// invalidation, zipped from the parallel [generatedSourceUris] /
  /// [generatedSourcePaths].
  Map<String, String> get generatedFileUris => {
    for (
      var i = 0;
      i < generatedSourceUris.length && i < generatedSourcePaths.length;
      i++
    )
      generatedSourceUris[i]: generatedSourcePaths[i],
  };

  /// Parse from the JSON content of a `_dev_config.json` file. The native
  /// (`flutter_application`) config carries the hot-reload multi-root fields;
  /// the web (`flutter_web_bundle`) config omits them, so they default empty.
  factory DevConfig.fromJson(Map<String, dynamic> json) {
    List<String> strList(String key) =>
        ((json[key] as List?) ?? const []).cast<String>();
    return DevConfig(
      engineRevision: json['engineRevision'] as String,
      flutterVersion: json['flutterVersion'] as String,
      dartSdkRoot: json['dartSdkRoot'] as String,
      dartaotruntime: json['dartaotruntime'] as String,
      frontendServer: json['frontendServer'] as String,
      patchedSdkRoot: json['patchedSdkRoot'] as String,
      appEntrypoint: json['appEntrypoint'] as String,
      devPackageConfig: (json['devPackageConfig'] as String?) ?? '',
      buildPackageConfig: (json['buildPackageConfig'] as String?) ?? '',
      filesystemRoots: strList('filesystemRoots'),
      filesystemScheme: (json['filesystemScheme'] as String?) ?? '',
      generatedSourcePaths: strList('generatedSourcePaths'),
      generatedSourceUris: strList('generatedSourceUris'),
      assetRoots: {
        for (final MapEntry(:key, :value)
            in ((json['assetRoots'] as Map?) ?? const {}).entries)
          key as String: value as String,
      },
      shaders: {
        for (final MapEntry(:key, :value)
            in ((json['shaders'] as Map?) ?? const {}).entries)
          key as String: (value as List).cast<String>(),
      },
      nativeLibs: strList('nativeLibs'),
      nativeLibContracts: {
        for (final entry
            in ((json['nativeLibContracts'] as Map?) ?? const {}).entries)
          entry.key as String: ((entry.value as List?) ?? const [])
              .cast<String>(),
      },
      nativeLibSources: {
        for (final entry
            in ((json['nativeLibSources'] as Map?) ?? const {}).entries)
          entry.key as String: ((entry.value as List?) ?? const [])
              .cast<String>(),
      },
      dartDefines: strList('dartDefines'),
      dartPluginRegistrants:
          ((json['dartPluginRegistrants'] as Map?) ?? const {})
              .cast<String, String>(),
      webPluginRegistrant: (json['webPluginRegistrant'] as String?) ?? '',
      agentExtensions: (json['agentExtensions'] as String?) ?? '',
      flutterBootstrapJs: (json['flutterBootstrapJs'] as String?) ?? '',
      enableExperiments: strList('enableExperiments'),
      // Absent means the build's attr default, which is on. Only an explicit
      // `false` turns it off.
      nativeNullAssertions: (json['nativeNullAssertions'] as bool?) ?? true,
      sourcePackages: [
        for (final e in (json['sourcePackages'] as List?) ?? const [])
          (
            name: (e as Map)['name'] as String,
            packageRoot: e['packageRoot'] as String,
          ),
      ],
      appSources: [
        for (final e in (json['appSources'] as List?) ?? const [])
          (path: (e as Map)['path'] as String, uri: e['uri'] as String),
      ],
    );
  }
}

/// Find `_dev_config.json` in build output files.
///
/// [files] are one target's outputs in one configuration (see
/// `Bazel.build`), so they hold at most one dev config. More than one is a
/// listing that spans configurations, which says nothing about which of them
/// the app runs, so it is refused rather than picked from. A listing that
/// spans them on purpose is read with [devConfigOfApp].
String? findDevConfig(List<String> files) {
  final candidates = [
    for (final f in files)
      if (f.endsWith('_dev_config.json')) f,
  ];
  if (candidates.length > 1) {
    throw DevToolException(
      'The build listed more than one _dev_config.json, so which one '
      'describes this build is unknown:\n  ${candidates.join('\n  ')}',
    );
  }
  return candidates.firstOrNull;
}

/// The `_dev_config.json` of the application that is running.
///
/// [files] are the dev files the launch target's aspect collected (see
/// `devFilesAspect`): the outputs of every application its graph reaches, in
/// every configuration it reaches them in. An Android app reaches its
/// application once per ABI, and a launch target can reach a sibling
/// application of its package beside its own, in the same configuration.
/// A dev config records the assets directory it describes (`assetsDir`) and
/// the app reports its own, so the dev config is the one that records
/// [assetsDir].
///
/// Throws [DevToolException] when no dev config among [files] records it, or
/// more than one does, naming the ones there are.
String devConfigOfApp(List<String> files, {required String assetsDir}) {
  final candidates = [
    for (final f in files)
      if (f.endsWith('_dev_config.json')) f,
  ];
  final matching = [
    for (final c in candidates)
      if (_recordedAssetsDir(c) == assetsDir) c,
  ];
  if (matching.length != 1) {
    final listed = [
      for (final c in candidates) '  $c (assets: ${_recordedAssetsDir(c)})',
    ];
    throw DevToolException(
      'The app reports its assets at "$assetsDir", and the build of its launch '
      'target has ${matching.isEmpty ? 'no' : 'more than one'} _dev_config.json '
      'recording that assets directory.'
      '${listed.isEmpty ? '' : '\nDev configs it has:\n${listed.join('\n')}'}',
    );
  }
  return matching.single;
}

/// The `assetsDir` a `_dev_config.json` records, or null for one that
/// records none.
String? _recordedAssetsDir(String devConfigPath) {
  final json = jsonDecode(File(devConfigPath).readAsStringSync());
  return json is Map ? json['assetsDir'] as String? : null;
}

/// Parse dev config JSON from a file path, resolving symlinks.
///
/// Paths in the JSON are execution-root-relative (e.g. `external/repo/...`).
/// We derive the execution root from the dev_config.json file's resolved
/// location (`.../execroot/_main/bazel-out/.../dev_config.json` → strip
/// from `/bazel-out/` onward) and prepend it to make all paths absolute.
DevConfig parseDevConfig(String path) {
  final resolved = File(path).resolveSymbolicLinksSync();
  final json =
      jsonDecode(File(resolved).readAsStringSync()) as Map<String, dynamic>;

  // Derive the execution root: the resolved path contains
  // `.../execroot/_main/bazel-out/...`. Split it into path components
  // (separator-agnostic, so it works on Windows, where
  // File.resolveSymbolicLinksSync returns '\'-separated paths) and strip from
  // the 'bazel-out' segment onward.
  final parts = p.split(resolved);
  final bazelOutIdx = parts.indexOf('bazel-out');
  final execRoot = bazelOutIdx > 0
      ? p.joinAll(parts.sublist(0, bazelOutIdx))
      : null;

  if (execRoot != null) {
    String abs(String value) =>
        p.isAbsolute(value) ? value : p.join(execRoot, value);

    // Make execution-root-relative path strings absolute.
    for (final key in [
      'dartSdkRoot',
      'dartaotruntime',
      'frontendServer',
      'patchedSdkRoot',
      'devPackageConfig',
      'buildPackageConfig',
      'webPluginRegistrant',
      'agentExtensions',
      'flutterBootstrapJs',
    ]) {
      final value = json[key];
      if (value is String && value.isNotEmpty) json[key] = abs(value);
    }
    // The per-platform registrant map: absolutize each path value. Empty
    // values mean "no registrant on that platform" and stay empty.
    final registrants = json['dartPluginRegistrants'] as Map?;
    if (registrants != null) {
      json['dartPluginRegistrants'] = {
        for (final e in registrants.entries)
          e.key as String: (e.value as String).isEmpty
              ? ''
              : abs(e.value as String),
      };
    }
    // Absolutize the exec-relative path LISTS (roots incl. "" → execroot,
    // generated output paths, and the built native libraries).
    // `generatedSourcesTarget` holds bazel labels, not paths — leave it
    // untouched.
    for (final key in [
      'filesystemRoots',
      'generatedSourcePaths',
      'nativeLibs',
    ]) {
      final list = json[key] as List?;
      if (list != null) {
        json[key] = [for (final v in list.cast<String>()) abs(v)];
      }
    }
    // Keys *and* values, for both per-library maps: the keys are the same
    // library paths `nativeLibs` carries and are matched against them — and
    // against each other, so a map left relative here would look up nothing.
    // The values are paths the watch stats; a contract or a source file is
    // exec-relative the same way a build output is, because the execroot
    // symlinks the workspace into itself.
    for (final key in ['nativeLibContracts', 'nativeLibSources']) {
      final byLibrary = json[key] as Map?;
      if (byLibrary == null) continue;
      json[key] = {
        for (final entry in byLibrary.entries)
          abs(entry.key as String): [
            for (final v in (entry.value as List).cast<String>()) abs(v),
          ],
      };
    }
  }

  return DevConfig.fromJson(json);
}

/// Fail naming a file the build declared and did not write.
///
/// Every path here is one the build put in `_dev_config.json` and this tool
/// then reads or hands to the frontend_server. Present in the config and
/// absent on disk means a build reported success without materializing an
/// output, which otherwise surfaces far from its cause — a compiler exiting
/// with no file named.
///
/// Called by the pipeline assemblers rather than by [parseDevConfig]: parsing
/// a config and requiring its contents to exist are separate concerns, and a
/// unit test may legitimately parse one whose paths were never built.
void requireDeclaredFilesExist(DevConfig config) {
  final missing = <String>[];

  for (final entry in {
    'devPackageConfig': config.devPackageConfig,
    'buildPackageConfig': config.buildPackageConfig,
  }.entries) {
    if (entry.value.isNotEmpty && !File(entry.value).existsSync()) {
      missing.add('${entry.key}: ${entry.value}');
    }
  }

  for (final path in config.generatedSourcePaths) {
    if (!File(path).existsSync()) missing.add('generatedSourcePaths: $path');
  }

  for (final path in config.nativeLibs) {
    if (!File(path).existsSync()) missing.add('nativeLibs: $path');
  }

  // Sources are not checked here: they are the app's own files, and one deleted
  // between the build and this read is the user's edit in flight, not a build
  // that lied about what it wrote. The watch reports it as a moved source.
  for (final entry in config.nativeLibContracts.entries) {
    for (final path in entry.value) {
      if (!File(path).existsSync()) missing.add('nativeLibContracts: $path');
    }
  }

  if (missing.isEmpty) return;

  throw DevToolException(
    'the build declared files it did not write:\n'
    '  ${missing.join('\n  ')}\n'
    'These paths come from _dev_config.json, so the build produced them as '
    'declarations and something served the actions from cache without '
    'materializing the outputs. Bazel writes an output to this machine when '
    'it belongs to a target named on the command line; being an input to an '
    'action is not enough. If you are seeing this after changing what the dev '
    'tool asks bazel to build, the request no longer covers everything the '
    'config points at.',
  );
}

/// Find DDC dev files in build outputs and construct [WebToolchainPaths].
///
/// Looks for files by suffix pattern in the output list.
WebToolchainPaths buildWebToolchainFromOutputs(
  List<String> outputFiles,
  DevConfig devConfig,
) {
  String? ddcOutlineDill;
  String? librariesSpec;
  String? dartSdkJs;
  String? ddcModuleLoaderJs;
  String? stackTraceMapperJs;

  for (final f in outputFiles) {
    if (f.endsWith('_ddc_outline.dill')) {
      ddcOutlineDill = _resolve(f);
    } else if (f.endsWith('_ddc_libraries.json')) {
      librariesSpec = _resolve(f);
    } else if (f.endsWith('_ddc_dart_sdk.js')) {
      dartSdkJs = _resolve(f);
    } else if (f.endsWith('_ddc_module_loader.js')) {
      ddcModuleLoaderJs = _resolve(f);
    } else if (f.endsWith('_ddc_stack_trace_mapper.js')) {
      stackTraceMapperJs = _resolve(f);
    }
  }

  final missing = <String>[];
  if (ddcOutlineDill == null) missing.add('_ddc_outline.dill');
  if (librariesSpec == null) missing.add('_ddc_libraries.json');
  if (dartSdkJs == null) missing.add('_ddc_dart_sdk.js');
  if (ddcModuleLoaderJs == null) missing.add('_ddc_module_loader.js');
  if (stackTraceMapperJs == null) missing.add('_ddc_stack_trace_mapper.js');
  if (missing.isNotEmpty) {
    throw StateError(
      'Missing DDC dev files in build outputs: ${missing.join(', ')}.\n'
      'Ensure the target is a flutter_web_bundle built with -c dbg.',
    );
  }

  return WebToolchainPaths(
    ddcOutlineDill: ddcOutlineDill!,
    librariesSpec: librariesSpec!,
    dartSdkJs: dartSdkJs!,
    ddcModuleLoaderJs: ddcModuleLoaderJs!,
    stackTraceMapperJs: stackTraceMapperJs!,
    dartSdkRoot: devConfig.dartSdkRoot,
  );
}

/// Find the web output directory in build outputs.
///
/// The web output dir ends with `_web` and is a directory. Outputs without one
/// are not a web bundle's: [NotAWebBundle], which the run turns into the
/// answer naming the web targets over the application.
String findWebOutputDir(List<String> outputFiles) {
  for (final f in outputFiles) {
    if (f.endsWith('_web') && FileSystemEntity.isDirectorySync(f)) {
      return f;
    }
  }
  throw NotAWebBundle();
}

/// Resolve a build output to the path the DDC toolchain is handed.
///
/// No catch: `resolveSymbolicLinksSync` throws exactly when the path does not
/// resolve, and answering that with the unresolved path produces a file that
/// fails at open time, several steps later, in whichever of `frontend_server`,
/// DWDS or the browser got there first, naming none of this. Letting the
/// [FileSystemException] out reports the missing file where the toolchain
/// claimed to have found it.
String _resolve(String path) => File(path).resolveSymbolicLinksSync();
