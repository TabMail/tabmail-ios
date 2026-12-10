# frozen_string_literal: true

# Tests for the preserved-block check in compact_companion_docs.rb. Run: ruby Scripts/test_compact_companion_docs.rb
require "digest"
require "fileutils"
require "minitest/autorun"
require "tmpdir"
require_relative "compact_companion_docs"

class PreservedBlockTest < Minitest::Test
  BEGIN_LINE = "<!-- preserved-block-begin -->\n"
  END_LINE = "<!-- preserved-block-end -->\n"

  def block_of(text)
    preserved_block(text.b)
  end

  def test_returns_the_bytes_between_the_marker_lines
    assert_equal "kept\ntext\n", block_of("# Title\n#{BEGIN_LINE}kept\ntext\n#{END_LINE}after\n")
  end

  def test_an_empty_block_is_a_block
    assert_equal "", block_of("#{BEGIN_LINE}#{END_LINE}")
  end

  def test_an_end_marker_at_the_end_of_the_file_without_a_newline_counts
    assert_equal "kept\n", block_of("#{BEGIN_LINE}kept\n<!-- preserved-block-end -->")
  end

  def test_a_marker_that_is_not_a_whole_line_is_no_marker
    ["  #{BEGIN_LINE}kept\n#{END_LINE}",                    # indented begin
     "#{BEGIN_LINE}kept\n  #{END_LINE}",                    # indented end
     "Use `<!-- preserved-block-begin -->`\nkept\n#{END_LINE}", # quoted in prose
     "<!-- preserved-block-begin -->\r\nkept\n#{END_LINE}", # CRLF begin
     "<!-- preserved-block-begin -->kept\n#{END_LINE}",     # begin with text after it
     "#{BEGIN_LINE}kept\n<!-- preserved-block-end --> more\n"] # end with text after it
      .each { |text| assert_nil block_of(text), text.inspect }
  end

  def test_needs_exactly_one_begin_followed_by_one_end
    assert_nil block_of("kept\n")
    assert_nil block_of("#{BEGIN_LINE}kept\n")
    assert_nil block_of("kept\n#{END_LINE}")
    assert_nil block_of("#{BEGIN_LINE}#{BEGIN_LINE}kept\n#{END_LINE}")
    assert_nil block_of("#{BEGIN_LINE}kept\n#{END_LINE}#{END_LINE}")
    assert_nil block_of("#{END_LINE}kept\n#{BEGIN_LINE}")
  end
end

class VerifyPreservedBlocksTest < Minitest::Test
  MANIFEST = "Companion/Test/manifest.tsv"
  HEADER = "order\tstatus\tsha256_preserved_block\tpath\ttitle"
  KEPT = "the preserved text\n"

  def setup
    @root = Dir.mktmpdir
    write("Companion/Test/kept.md", "# Kept\n<!-- preserved-block-begin -->\n#{KEPT}<!-- preserved-block-end -->\n")
    write("Companion/Test/edited.md", "# Edited before the markers existed\n")
  end

  def teardown
    FileUtils.remove_entry(@root)
  end

  def write(path, text)
    FileUtils.mkdir_p(File.dirname(File.join(@root, path)))
    File.binwrite(File.join(@root, path), text)
  end

  def manifest(*rows, header: HEADER)
    write(MANIFEST, ([header] + rows).join("\n") + "\n")
  end

  def kept_row(sha = Digest::SHA256.hexdigest(KEPT))
    "0\tcurrent\t#{sha}\tCompanion/Test/kept.md\tKept"
  end

  def provenance_row(path = "Companion/Test/edited.md")
    "1\tprovenance\t#{'0' * 64}\t#{path}\tEdited"
  end

  # The verifier aborts (SystemExit) with its message on stderr; returns that message, or nil when it passed.
  def failure
    _out, err = capture_io { verify_preserved_blocks(@root, [MANIFEST]) }
    assert_empty err
    nil
  rescue SystemExit => e
    refute e.success?
    e.message
  end

  def test_an_intact_block_and_a_present_provenance_row_pass
    manifest(kept_row, provenance_row)
    assert_nil failure
  end

  def test_a_one_byte_change_inside_the_block_fails
    manifest(kept_row)
    write("Companion/Test/kept.md", "# Kept\n<!-- preserved-block-begin -->\nthe preserved texT\n<!-- preserved-block-end -->\n")
    assert_match(/preserved block hash mismatch: Companion\/Test\/kept\.md/, failure)
  end

  def test_a_wrong_pin_fails
    manifest(kept_row("f" * 64))
    assert_match(/hash mismatch/, failure)
  end

  def test_an_edit_outside_the_markers_passes
    manifest(kept_row)
    write("Companion/Test/kept.md", "Note above.\n# Kept\n<!-- preserved-block-begin -->\n#{KEPT}<!-- preserved-block-end -->\nAddendum below.\n")
    assert_nil failure
  end

  def test_a_checked_row_whose_file_lost_its_markers_fails
    manifest(kept_row)
    write("Companion/Test/kept.md", "# Kept\n#{KEPT}")
    assert_match(/kept\.md: needs exactly one preserved-block-begin line/, failure)
  end

  def test_a_provenance_row_is_not_hash_checked_but_its_file_must_exist
    manifest(provenance_row)
    assert_nil failure
    manifest(provenance_row("Companion/Test/gone.md"))
    assert_match(/missing Companion\/Test\/gone\.md/, failure)
  end

  def test_a_checked_row_whose_file_is_missing_fails
    FileUtils.rm(File.join(@root, "Companion/Test/kept.md"))
    manifest(kept_row)
    assert_match(/missing Companion\/Test\/kept\.md/, failure)
  end

  def test_a_row_with_the_wrong_column_count_fails
    manifest(kept_row + "\textra")
    assert_match(/a row has 6 columns, the header 5/, failure)
    manifest(provenance_row.sub(/\tEdited\z/, ""))
    assert_match(/a row has 4 columns, the header 5/, failure)
  end

  def test_a_header_without_the_block_hash_column_fails
    manifest(kept_row, header: HEADER.sub("sha256_preserved_block", "sha256"))
    assert_match(/no sha256_preserved_block column/, failure)
  end
end

# The check runs, in script mode, over every manifest of its kind in this checkout.
class PreservedBlocksLiveTest < Minitest::Test
  def summary_lines(text)
    text.scan(/^(Companion\/\S+\.tsv): (\d+) preserved blocks hash-verified, (\d+) provenance rows present$/)
  end

  def test_the_live_manifests_pass_and_each_is_reported
    out, _err = capture_io { verify_preserved_blocks }
    assert_equal PRESERVED_BLOCK_MANIFESTS.sort, summary_lines(out).map(&:first).sort
  rescue SystemExit => e
    flunk(e.message)
  end

  def test_the_manifest_list_is_every_tracked_manifest_with_a_preserved_block_hash
    tracked, status = Open3.capture2("git", "ls-files", "Companion", chdir: ROOT)
    assert status.success?
    with_column = tracked.split("\n").select do |path|
      path.end_with?(".tsv") && File.open(File.join(ROOT, path), &:readline).split("\t").include?("sha256_preserved_block")
    end
    assert_equal with_column.sort, PRESERVED_BLOCK_MANIFESTS.sort
  end

  def test_verify_commit_runs_the_check_when_run_as_a_script
    out, status = Open3.capture2e("ruby", "Scripts/compact_companion_docs.rb", "verify-commit", chdir: ROOT)
    assert status.success?, out
    assert_equal PRESERVED_BLOCK_MANIFESTS.sort, summary_lines(out).map(&:first).sort
  end
end
