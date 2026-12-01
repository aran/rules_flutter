import 'package:flutter/widgets.dart';
import 'package:replaced_plugin/replaced_plugin.dart';

/// An app whose only plugin is `replaced_plugin`, whose Android, macOS and
/// Linux libraries are the root module's (`flutter_pub.annotation`).
void main() {
  runApp(Text(replacedPluginChannel.name, textDirection: TextDirection.ltr));
}
