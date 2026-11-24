"""A web integration test composed by hand from the tier-2 rules, as the macro composes it."""

load("@rules_flutter//flutter:integration_test.bzl", "flutter_application_variant", "flutter_integration_bootstrap", "flutter_web_app_integration_test")
load("@rules_flutter//flutter:web.bzl", "flutter_web_app")

def web_tier2_test(name, src, application, deps, serve_fonts = True, **kwargs):
    """Composes the program, the web app and the test rule of `src` without the macro.

    Args:
        name: The test's name.
        src: The test file.
        application: The `flutter_application` it runs as.
        deps: The test's dependencies.
        serve_fonts: Whether the program lists `@rules_flutter//flutter/integration_test:web_fonts`.
        **kwargs: Passed to the test rule.
    """
    private = {"tags": ["manual"], "testonly": True}
    flutter_integration_bootstrap(
        name = name + "_bootstrap",
        src = src,
        src_import = "relative",
        **private
    )
    flutter_application_variant(
        name = name + "_program",
        application = application,
        main = ":%s_bootstrap.dart" % name,
        srcs = [src],
        unchecked_srcs = [":%s_bootstrap" % name],
        deps = deps + (["@rules_flutter//flutter/integration_test:web_fonts"] if serve_fonts else []),
        requires_packages = ["integration_test", "flutter_test"],
        **private
    )
    flutter_web_app(
        name = name + "_app",
        application = ":%s_program" % name,
        use_local_canvaskit = True,
        **private
    )
    flutter_web_app_integration_test(
        name = name,
        src = src,
        app = ":%s_app" % name,
        **kwargs
    )
