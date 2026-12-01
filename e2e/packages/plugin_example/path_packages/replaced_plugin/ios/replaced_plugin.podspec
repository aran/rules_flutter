# The library rules_flutter would generate from this plugin's Swift cannot be
# built: a script phase runs in its CocoaPods build.
Pod::Spec.new do |s|
  s.name             = 'replaced_plugin'
  s.version          = '0.0.1'
  s.summary          = 'A plugin whose iOS library the root module replaces.'
  s.source_files     = 'Classes/**/*'
  s.dependency 'Flutter'
  s.script_phase     = { :name => 'Build native code', :script => 'make', :execution_position => :before_compile }
  s.platform         = :ios, '13.0'
end
