# frozen_string_literal: true

# probe_quick.rb — RUBYOPT mini-battery run at the boot of a plain
# `metanorma version` (round 2, leg R-Q). Exercises the shim's virtual-cwd
# arm directly: getcwd before/after a VFS chdir, fresh-thread getcwd,
# thread+mktmpdir, and a sassc render — then exit!s before metanorma runs.

require "tmpdir"

LOGF = "/home/runner/mn-acceptance/probe-quick.log"

def qlog(m)
  File.open(LOGF, "a") { |f| f.puts("[#{Time.now.strftime('%H:%M:%S.%L')}] #{m}") }
rescue Exception
  nil
end

def tgetwd(tag)
  begin
    w = Dir.getwd
    qlog("#{tag}: getwd len=#{w.length} #{w.inspect}")
  rescue Exception => e
    qlog("#{tag}: getwd RAISED #{e.class}: #{e.message}")
  end
  begin
    qlog("#{tag}: absolute_path('stdin')=#{File.absolute_path('stdin').inspect}")
  rescue Exception => e
    qlog("#{tag}: absolute_path RAISED #{e.class}: #{e.message}")
  end
  begin
    qlog("#{tag}: /proc/self/cwd=#{File.readlink('/proc/self/cwd').inspect}")
  rescue Exception => e
    qlog("#{tag}: readlink RAISED #{e.class}: #{e.message}")
  end
end

qlog("quick probe boot #{RUBY_DESCRIPTION} pid=#{Process.pid}")
tgetwd("main")
Thread.new { tgetwd("fresh-thread") }.join

begin
  Dir.chdir("/__tfs__")
  qlog("chdir(/__tfs__) OK")
  tgetwd("main-after-vfs-chdir")
rescue Exception => e
  qlog("chdir(/__tfs__) RAISED #{e.class}: #{e.message}")
end

begin
  Dir.chdir("/home/runner/mn-acceptance")
  qlog("chdir(host) OK")
  tgetwd("main-back-host")
rescue Exception => e
  qlog("chdir(host) RAISED #{e.class}: #{e.message}")
end

# Round 3: the vfork-poison probe. ruby's spawn uses vfork() on linux when
# unprivileged; the vfork child shares memory with this thread, and the
# exe-embedded shim's chdir arm (a VFS target) records the thread-local
# virtual cwd as a PLAIN MEMORY WRITE — so a spawn with chdir: <in-VFS dir>
# poisons THIS thread's virtual cwd and every later getcwd(NULL,0)-based
# caller (Dir.getwd / File.absolute_path) raises Errno::ERANGE.
require "open3"

def spawn_poison(tag)
  qlog("#{tag}-pre: getwd=#{getwd_status}")
  begin
    Open3.popen3("/bin/true", chdir: "/__tfs__") { |_i, _o, _e, t| t.value }
    qlog("#{tag}: spawn OK")
  rescue Exception => e
    qlog("#{tag}: spawn RAISED #{e.class}: #{e.message}")
  end
  qlog("#{tag}-post: getwd=#{getwd_status}")
  begin
    Dir.chdir("/home/runner/mn-acceptance")
    qlog("#{tag}-cleared: getwd=#{getwd_status}")
  rescue Exception => e
    qlog("#{tag}: clear-chdir RAISED #{e.class}: #{e.message}")
  end
end

def getwd_status
  w = Dir.getwd
  "OK len=#{w.length} #{w.inspect}"
rescue Exception => e
  "RAISED #{e.class}: #{e.message}"
end

spawn_poison("main")
Thread.new { spawn_poison("sibling") }.join
qlog("main-after-sibling: getwd=#{getwd_status}")

Thread.new do
  Dir.mktmpdir do |_d|
    tgetwd("thread+mktmpdir")
    begin
      require "sassc-embedded"
      out = SassC::Engine.new("body { color: #333; }").render
      qlog("thread+sassc OK #{out.bytesize} bytes")
    rescue Exception => e
      qlog("thread+sassc RAISED #{e.class}: #{e.message}")
      qlog((e.backtrace || []).first(8).join("\n"))
    end
  end
end.join

qlog("quick probe done — exit!")
exit!(0)
