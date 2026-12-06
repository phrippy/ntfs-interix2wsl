# frozen_string_literal: true

require 'fileutils'
require 'minitest/autorun'
require 'open3'
require 'rbconfig'
require 'stringio'
require 'tmpdir'
require_relative '../lib/ntfs_interix2wsl'

class ConverterTest < Minitest::Test
  Tool = NtfsInterix2Wsl

  class FixtureXattrs
    attr_accessor :bad_probe, :denied, :corrupt_temp

    def initialize
      @originals = {}
    end

    def mark(path, bits)
      @originals[[path, File.lstat(path).ino]] = bits
    end

    def read(path, name)
      raise Errno::EACCES, path if path == denied

      stat = File.lstat(path)
      bits = stat.directory? ? 0x10 : @originals.fetch([path, stat.ino], 0x420)
      return [bits].pack('N') if name == Tool::ATTRIB

      target = File.readlink(path)
      return nil if (bits & Tool::REPARSE_POINT).zero?
      return nil if bad_probe && target == '.ntfs-interix2wsl-probe-target'

      tag = corrupt_temp && target == 'malformed' ? 0xA000000C : Tool::LX_SYMLINK
      [tag, 4 + target.bytesize, 0, 2].pack('VvvV') + target.b
    end
  end

  def setup
    @root = Dir.mktmpdir('converter test ')
    @xattrs = FixtureXattrs.new
    @extra_mount = false
  end

  def teardown
    FileUtils.remove_entry(@root)
  end

  def make_link(name, target, bits = 0x24)
    path = File.join(@root, name)
    File.symlink(target, path)
    @xattrs.mark(path, bits)
    path
  end

  def run_converter(apply: false, verbose: false, fs: 'fuseblk', flags: 'rw')
    point = @root.gsub(' ') { '\\040' }
    mountinfo = "31 12 7:0 / #{point} #{flags} - #{fs} /dev/loop0 #{flags}\n"
    mountinfo += "32 31 7:0 /hidden #{point}/bind rw - fuseblk /dev/loop0 rw\n" if @extra_mount
    out = StringIO.new
    code = Tool::Converter.new(root: @root, apply: apply, verbose: verbose,
                               journal: Tool::Journal.new(out), xattrs: @xattrs,
                               mounts: Tool::Mounts.new(mountinfo)).run
    [code, out.string.lines.map { |line| JSON.parse(line) }]
  end

  def test_dry_run_leaves_original_and_regular_files_untouched
    original = make_link('old', 'nonexistent')
    inode = File.lstat(original).ino
    plain = File.join(@root, 'plain')
    File.write(plain, "IntxLNK\x01")
    code, events = run_converter
    assert_equal 0, code
    assert_equal %w[start would_convert summary], events.map { |e| e.fetch('status') }
    assert_equal 'nonexistent', events[1]['target']
    assert_equal inode, File.lstat(original).ino
    assert_equal "IntxLNK\x01", File.read(plain)
    assert_equal %w[old plain], Dir.children(@root).sort
  end

  def test_apply_preserves_targets_and_is_idempotent
    targets = { 'absolute' => '/does/not/exist', 'relative' => '../missing',
                'line' => "space and\nnewline", 'unicode' => 'папка/🎮' }
    targets.each { |path, target| make_link(path, target) }
    native = make_link('native', '/native', 0x424)
    native_inode = File.lstat(native).ino
    code, events = run_converter(apply: true)
    assert_equal 0, code, events.inspect
    assert_equal targets.length, events.count { |e| e['status'] == 'intent' }
    assert_equal targets.length, events.last['converted']
    targets.each { |name, target| assert_equal target, File.readlink(File.join(@root, name)) }
    assert_equal native_inode, File.lstat(native).ino
    assert_equal [0, targets.length + 1], run_converter(apply: true).then { |rc, es| [rc, es.last['skipped_non_interix']] }
    refute Dir.children(@root).any? { |name| name.start_with?('.ntfs-interix2wsl-') }
  end

  def test_refuses_bad_mount_probe_without_touching_original
    original = make_link('old', '/missing')
    inode = File.lstat(original).ino
    @xattrs.bad_probe = true
    assert_raises(Tool::Unsafe) { run_converter(apply: true) }
    assert_equal inode, File.lstat(original).ino
    assert_equal ['old'], Dir.children(@root)
  end

  def test_failed_candidate_verification_leaves_original
    original = make_link('old', 'malformed')
    inode = File.lstat(original).ino
    @xattrs.corrupt_temp = true
    code, events = run_converter(apply: true)
    assert_equal 1, code
    assert_equal %w[start intent error summary], events.map { |e| e['status'] }
    assert_equal inode, File.lstat(original).ino
    assert_equal ['old'], Dir.children(@root)
  end

  def test_denied_xattr_is_not_treated_as_missing
    @xattrs.denied = make_link('old', 'missing')
    code, events = run_converter
    assert_equal 1, code
    assert_match(/Permission denied/, events.find { |e| e['status'] == 'error' }['message'])
  end

  def test_skips_mount_boundary_even_with_same_device_and_does_not_follow_links
    Dir.mkdir(File.join(@root, 'bind'))
    make_link('bind/hidden', '/hidden')
    @extra_mount = true
    make_link('directory_alias', 'bind', 0x420)
    code, events = run_converter(verbose: true)
    assert_equal 0, code
    assert_equal %w[start skipped_mount skipped_non_interix summary], events.map { |e| e['status'] }
  end

  def test_allows_generic_fuse_if_ntfs_attributes_are_present
    make_link('old', 'missing')
    assert_equal 1, run_converter(fs: 'fuse').last.last.fetch('would_convert')
  end

  def test_rejects_kernel_ntfs_and_read_only_apply
    assert_raises(Tool::Unsafe) { run_converter(fs: 'ntfs3') }
    assert_raises(Tool::Unsafe) { run_converter(apply: true, flags: 'ro') }
  end

  def test_jsonl_preserves_non_utf8_bytes
    out = StringIO.new
    Tool::Journal.new(out).emit('record', path: "x\xff".b)
    result = JSON.parse(out.string)
    assert_equal "x\xff".b, Base64.strict_decode64(result.fetch('path_base64'))
    assert result.fetch('path').valid_encoding?
  end

  def test_cli_help_and_non_ntfs_refusal
    exe = File.expand_path('../bin/ntfs-interix2wsl', __dir__)
    out, err, status = Open3.capture3(RbConfig.ruby, exe, '--help')
    assert status.success?, err
    assert_includes out, 'dry run'
    _out, err, status = Open3.capture3(RbConfig.ruby, exe, '--apply', @root)
    assert_equal 1, status.exitstatus
    assert_match(/Expected an NTFS-3G mount/, err)
    assert_empty Dir.children(@root)
  end

  def test_real_xattr_absence_on_non_ntfs
    assert_nil Tool::Xattrs.new.read(@root, 'user.ntfs-interix2wsl-test-no-such-attribute')
  end
end
