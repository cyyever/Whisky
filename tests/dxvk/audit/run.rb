#!/usr/bin/env ruby
# Standalone diagnostic. Exit 1 means one or more behavior contracts failed.
require 'tmpdir'
root = File.expand_path('../../../vendor/dxvk', __dir__)
def section(root, file, pattern)
  text = File.read(File.join(root, 'src', file))
  matches = text.scan(pattern)
  abort "Expected exactly one matching source section in #{file}" unless matches.size == 1
  matches.first.fetch(0)
end
parts = {}
parts['wait'] = section(root, 'util/thread.h', /(    template<typename Clock, typename Duration>\n    std::cv_status wait_until.*?)(?=    template<typename Rep, typename Period>\n    std::cv_status wait_for)/m)
parts['seek'] = section(root, 'util/util_file.cpp', /(    bool seek\(size_t offset, DWORD method\).*?^    \})/m)
parts['edid'] = section(root, 'wsi/win32/wsi_monitor_win32.cpp', /WsiEdidData Win32WsiDriver::(getMonitorEdid\(HMONITOR hMonitor\).*?^  \})/m)
parts['swizzle'] = section(root, 'd3d8/d3d8_shader.cpp', /(            if \([^\n]*token & D3DVS_.*?^            \})/m)
file = 'd3d9/d3d9_device.cpp'
parts['args'] = section(root, file, /(      D3D9SwvpShaderArgs args = \{ \};.*?args\.viewportH = [^;]+;)/m)
# Retain the command's actual capture list so capturing a viewport snapshot
# by value in production changes the behavior of this probe too.
parts['capture'] = section(root, file, /ProcessVertices\(.*?EmitCs\((\[this,.*?\])\(DxvkContext\* ctx\) mutable/m)
Dir.mktmpdir('dxvk-audit') do |tmp|
  parts.each { |name, code| File.write(File.join(tmp, name + '.inc'), code) }
  exe = File.join(tmp, 'probe')
  cc = ENV.fetch('CXX', '/opt/homebrew/opt/llvm/bin/clang++')
  abort 'compile failed' unless system(cc, '-std=c++26', '-I'+tmp, '-I'+root+'/include/native/windows',
    '-I'+root+'/include/native/directx', File.join(__dir__, 'probe.cpp'), '-o', exe)
  exit(system(exe) ? 0 : 1)
end
