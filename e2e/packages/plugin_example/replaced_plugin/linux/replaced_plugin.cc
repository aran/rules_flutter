#include "replaced_plugin/replaced_plugin.h"

// The Linux library of `replaced_plugin`, in place of the one rules_flutter
// would generate: answers every call on the `replaced_plugin` channel.
static void handle(FlMethodChannel* channel, FlMethodCall* call, gpointer data) {
  g_autoptr(FlValue) answer = fl_value_new_string("linux replacement");
  fl_method_call_respond_success(call, answer, nullptr);
}

void replaced_plugin_register_with_registrar(FlPluginRegistrar* registrar) {
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  FlMethodChannel* channel = fl_method_channel_new(
      fl_plugin_registrar_get_messenger(registrar), "replaced_plugin",
      FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(channel, handle, nullptr, nullptr);
}
