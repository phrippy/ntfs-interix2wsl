# frozen_string_literal: true

require 'base64'
require 'fiddle'
require 'find'
require 'json'
require 'optparse'
require 'securerandom'

module NtfsInterix2Wsl
  VERSION = '0.1.0'
  ATTRIB = 'system.ntfs_attrib_be'
  REPARSE_DATA = 'system.ntfs_reparse_data'
  SYSTEM = 0x0004
  REPARSE_POINT = 0x0400
  LX_SYMLINK = 0xA000001D

  class Unsafe < StandardError; end

  # Read the final component itself, not the file pointed to by a symlink.
  class Xattrs
    def initialize
      @get = Fiddle::Function.new(
        Fiddle::Handle::DEFAULT['lgetxattr'],
        [Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP, Fiddle::TYPE_SIZE_T],
        Fiddle::TYPE_SSIZE_T
      )
    end

    def read(path, name)
      # Linux caps an xattr value at 64 KiB. One syscall also avoids size/read races.
      @buffer ||= Fiddle::Pointer.malloc(65_536, Fiddle::RUBY_FREE)
      size = @get.call(path, name, @buffer, 65_536)
      return @buffer[0, size] if size >= 0

      errno = Fiddle.last_error
      return nil if errno == Errno::ENODATA::Errno

      raise SystemCallError.new("lgetxattr #{name} on #{path.inspect}", errno)
    end
  end

  class Mounts
    SUPPORTED = %w[fuse fuseblk fuse.ntfs-3g fuse.lowntfs-3g].freeze

    def initialize(mountinfo)
      @mounts = mountinfo.lines.map do |line|
        before, after = line.split(' - ', 2)
        fields = before.split
        raise Unsafe, 'Invalid Linux mountinfo entry' unless fields.length >= 6 && after

        point = fields[4].gsub(/\\([0-7]{3})/) { [Regexp.last_match(1).to_i(8)].pack('C') }
        [point, after.split.fetch(0), fields[5].split(',')]
      end.to_h { |point, fs, flags| [point, [fs, flags]] }
    end

    def containing(path)
      current = path
      loop do
        return @mounts[current] if @mounts.key?(current)

        parent = File.dirname(current)
        raise Unsafe, 'Cannot locate the input in /proc/self/mountinfo' if parent == current

        current = parent
      end
    end

    def boundary?(path)
      @mounts.key?(path)
    end
  end

  class Journal
    def initialize(io, durable: false)
      @io = io
      @durable = durable
    end

    def emit(status, **fields)
      entry = { status: status }
      fields.each do |key, value|
        if value.is_a?(String)
          utf8 = value.dup.force_encoding(Encoding::UTF_8)
          entry[key] = utf8.scrub
          entry[:"#{key}_base64"] = Base64.strict_encode64(value) unless utf8.valid_encoding?
        else
          entry[key] = value
        end
      end
      @io.puts(JSON.generate(entry))
      @io.flush
      @io.fsync if @durable
    end
  end

  class Converter
    def initialize(root:, apply:, verbose:, journal:, xattrs:, mounts:)
      @root = root
      @apply = apply
      @verbose = verbose
      @journal = journal
      @xattrs = xattrs
      @mounts = mounts
      @counts = Hash.new(0)
    end

    def run
      fs, flags = @mounts.containing(@root)
      unless Mounts::SUPPORTED.include?(fs)
        raise Unsafe, "Expected an NTFS-3G mount exposing NTFS attributes; got #{fs.inspect}"
      end
      unless attributes(@root)
        raise Unsafe, "Expected an NTFS-3G mount exposing NTFS attributes; #{ATTRIB} is missing"
      end
      raise Unsafe, 'The NTFS-3G mount is read-only' if @apply && flags.include?('ro')

      @device = File.lstat(@root).dev
      @journal.emit('start', path: @root, mode: @apply ? 'apply' : 'dry-run')
      probe if @apply
      Find.find(@root, ignore_error: false) do |path|
        if path != @root && @mounts.boundary?(path)
          record('skipped_mount', path)
          Find.prune
        end

        stat = File.lstat(path)
        if stat.dev != @device
          record('skipped_mount', path)
          Find.prune
        end
        process(path, stat) if stat.symlink?
      end
      @journal.emit('summary', **@counts)
      @counts['error'].zero? ? 0 : 1
    end

    private

    def attributes(path)
      raw = @xattrs.read(path, ATTRIB)
      return nil unless raw
      raise Unsafe, 'Invalid NTFS attribute size' unless raw.bytesize == 4

      raw.unpack1('N')
    end

    def interix?(path)
      bits = attributes(path)
      raise Unsafe, 'Missing NTFS attributes on symlink' unless bits

      (bits & SYSTEM) != 0 && (bits & REPARSE_POINT).zero? && @xattrs.read(path, REPARSE_DATA).nil?
    end

    def verify_wsl!(path, target)
      raw = @xattrs.read(path, REPARSE_DATA)
      tag, length, _reserved, version = raw&.unpack('VvvV')
      unless raw && raw.bytesize >= 12 && tag == LX_SYMLINK && length == raw.bytesize - 8 &&
             version == 2 && File.readlink(path).b == target.b
        raise Unsafe, 'Expected a WSL symlink with the exact target; check special_files=wsl'
      end
    end

    def record(status, path, **fields)
      @counts[status] += 1
      @journal.emit(status, path: path, **fields) if @verbose || status != 'skipped_non_interix'
    end

    def process(path, stat)
      target = nil
      begin
        unless interix?(path)
          record('skipped_non_interix', path)
          return
        end
        target = File.readlink(path)
      rescue SystemCallError, Unsafe => e
        record('error', path, message: e.message)
        return
      end

      unless @apply
        record('would_convert', path, target: target)
        return
      end

      # Write intent first so an interrupted replacement can be reconciled later.
      @journal.emit('intent', path: path, target: target)
      begin
        with_temp_link(File.dirname(path), target) do |temp|
          verify_wsl!(temp, target)
          current = File.lstat(path)
          unless current.symlink? && fingerprint(current) == fingerprint(stat) &&
                 interix?(path) && File.readlink(path).b == target.b
            raise Unsafe, 'Source changed during conversion; close other writers and rerun'
          end

          File.rename(temp, path)
          verify_wsl!(path, target)
        end
      rescue SystemCallError, Unsafe => e
        record('error', path, target: target, message: e.message)
        return
      end
      record('converted', path, target: target)
    end

    def fingerprint(stat)
      [stat.dev, stat.ino, stat.mode, stat.size, stat.mtime, stat.ctime]
    end

    def probe
      target = '.ntfs-interix2wsl-probe-target'
      with_temp_link(@root, target) { |temp| verify_wsl!(temp, target) }
    end

    def with_temp_link(directory, target)
      created = false
      begin
        temp = File.join(directory, ".ntfs-interix2wsl-#{SecureRandom.hex(16)}")
        File.symlink(target, temp)
        created = true
        yield temp
      ensure
        if created
          begin
            File.unlink(temp)
          rescue Errno::ENOENT
            # Success moved the link away, or it is already absent.
          end
        end
      end
    end
  end

  def self.run(argv, out: $stdout, err: $stderr)
    options = { apply: false, verbose: false }
    parser = OptionParser.new do |p|
      p.banner = 'Usage: ntfs-interix2wsl [options] DIRECTORY'
      p.on('--apply', 'Replace links (default: read-only dry run)') { options[:apply] = true }
      p.on('--verbose', 'Also log skipped symlinks') { options[:verbose] = true }
      p.on('--journal PATH', 'Write JSONL to a new file and sync each record') { |v| options[:journal] = v }
      p.on('--version', 'Print version') { out.puts(VERSION); return 0 }
      p.on('-h', '--help', 'Show this help') { out.puts(p); return 0 }
    end
    args = parser.parse(argv)
    raise OptionParser::InvalidArgument, 'expected exactly one directory' unless args.length == 1
    raise Unsafe, 'Linux is required' unless RUBY_PLATFORM.include?('linux')

    # realpath resolves parent aliases for mount lookup; never accept a symlink as the final component.
    input = args.fetch(0).sub(%r{/+\z}, '')
    input = '/' if input.empty? && args.fetch(0).start_with?('/')
    raise Unsafe, 'Expected a real directory, not a symlink' unless !input.empty? && File.lstat(input).directory?

    root = File.realpath(input).b
    mounts = Mounts.new(File.binread('/proc/self/mountinfo'))
    xattrs = Xattrs.new
    convert = lambda do |io|
      Converter.new(root: root, apply: options[:apply], verbose: options[:verbose],
                    journal: Journal.new(io, durable: !!options[:journal]), xattrs: xattrs, mounts: mounts).run
    end
    return convert.call(out) unless options[:journal]

    File.open(options[:journal], File::WRONLY | File::CREAT | File::EXCL, 0o600, &convert)
  rescue OptionParser::ParseError => e
    err.puts("ntfs-interix2wsl: #{e.message}", 'Try --help for usage.')
    2
  rescue Unsafe, SystemCallError, IOError, Fiddle::DLError => e
    err.puts("ntfs-interix2wsl: #{e.message}")
    1
  rescue Interrupt
    err.puts('ntfs-interix2wsl: interrupted; review the journal and rerun a dry run.')
    130
  end
end
