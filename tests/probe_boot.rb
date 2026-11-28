# frozen_string_literal: true

# probe_boot.rb — injected via RUBYOPT into the failing compile (round 2).
# Installs:
#   * Dir.chdir logging (every ruby-level chdir with caller + thread)
#   * Dir.getwd wrapper: dumps on Errno::ERANGE, flags any getwd whose
#     result is suspiciously long (the shim's virtual-cwd arm returns the
#     recorded VFS cwd without a syscall)
#   * File.absolute_path wrapper: full diagnostic dump on Errno::ERANGE
# Every probe body is exception-guarded: the probe must never break the
# compile it observes.

PROBE_LOG = "/home/runner/mn-acceptance/probe-ruby.log"
PROBE_MUTEX = Mutex.new
$probe_dump_busy = false

def probe_log(msg)
  PROBE_MUTEX.synchronize do
    File.open(PROBE_LOG, "a") do |f|
      f.puts("[#{Time.now.strftime('%H:%M:%S.%L')}] #{msg}")
    end
  end
rescue Exception
  nil
end

def probe_tid
  t = Thread.current
  ntid = t.respond_to?(:native_thread_id) ? t.native_thread_id : "?"
  "pid=#{Process.pid} tid=#{t.object_id.to_s(16)} main=#{t == Thread.main} ntid=#{ntid}"
end

module ProbeDiag
  module_function

  def dump(where, err)
    return if $probe_dump_busy

    $probe_dump_busy = true
    probe_log("==== ERANGE DUMP @ #{where} (#{probe_tid}) #{err.class}: #{err.message} ====")
    begin
      w = Dir.getwd
      probe_log("Dir.getwd -> len=#{w.length} #{w.length > 200 ? w[0, 200].inspect + '...' : w.inspect}")
    rescue Exception => e
      probe_log("Dir.getwd RAISED #{e.class}: #{e.message}")
    end
    begin
      probe_log("/proc/self/cwd -> #{File.readlink('/proc/self/cwd').inspect}")
    rescue Exception => e
      probe_log("readlink(self/cwd) RAISED #{e.class}: #{e.message}")
    end
    begin
      cwds = Dir["/proc/self/task/*/cwd"].map { |p| File.readlink(p) rescue "?" }.uniq
      probe_log("task cwds -> #{cwds.inspect}")
    rescue Exception => e
      probe_log("task-cwd walk RAISED #{e.class}: #{e.message}")
    end
    begin
      require "fiddle"
      h = Fiddle.dlopen("libc.so.6")
      g = Fiddle::Function.new(h["getcwd"], [Fiddle::TYPE_VOIDP, Fiddle::TYPE_INT], Fiddle::TYPE_VOIDP)
      buf = "\0".b * 65_536
      r = g.call(buf, 65_536)
      if r.null?
        probe_log("libc getcwd(65536) -> NULL")
      else
        s = buf[0, buf.index("\0") || 0]
        probe_log("libc getcwd(65536) -> len=#{s.length} #{s.length > 200 ? s[0, 200].inspect + '...' : s.inspect}")
      end
    rescue Exception => e
      probe_log("fiddle getcwd RAISED #{e.class}: #{e.message}")
    end
    begin
      keep = ENV.select { |k, _| k.start_with?("TEBAKO_", "RUBYOPT", "GEM_", "RUBY") || %w[PWD HOME TMPDIR].include?(k) }
      probe_log("env -> #{keep.inspect}")
    rescue Exception
      nil
    end
    begin
      probe_log("Thread.list -> #{Thread.list.map { |t| [t.object_id.to_s(16), t == Thread.main, t.status].join(':') }.inspect}")
    rescue Exception
      nil
    end
    probe_log("backtrace:")
    (err.backtrace || caller).first(50).each { |l| probe_log("  #{l}") }
    probe_log("==== END DUMP ====")
  ensure
    $probe_dump_busy = false
  end
end

module ProbeChdir
  def chdir(path = nil, &block)
    probe_log("chdir(#{path.inspect}) #{probe_tid} caller=#{caller(1, 3).join(' < ')}")
    super
  rescue Exception => e
    probe_log("chdir(#{path.inspect}) RAISED #{e.class}: #{e.message}")
    raise
  end
end

Dir.singleton_class.prepend(ProbeChdir)

module ProbeGetwd
  LONG = 512

  def getwd
    r = super
    if r.length >= LONG && !$probe_long_cwd_reported
      $probe_long_cwd_reported = true
      probe_log("!!! LONG GETWD len=#{r.length} #{probe_tid}")
      probe_log("!!! VALUE=#{r.inspect}")
      probe_log("!!! caller=#{caller(1, 15).join(' < ')}")
    end
    r
  rescue Errno::ERANGE => e
    ProbeDiag.dump("Dir.getwd", e)
    raise
  end
end

Dir.singleton_class.prepend(ProbeGetwd)

module ProbeAbsPath
  def absolute_path(name, dir = nil)
    super
  rescue Errno::ERANGE => e
    ProbeDiag.dump("File.absolute_path(#{name.inspect}, #{dir.inspect})", e)
    raise
  end
end

File.singleton_class.prepend(ProbeAbsPath)

probe_log("probe_boot loaded #{probe_tid} RUBY_DESCRIPTION=#{RUBY_DESCRIPTION}")
