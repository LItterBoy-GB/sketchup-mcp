require 'minitest/autorun'

module Sketchup
  def self.active_model; end
  def self.open_file(_path); end
end

$LOADED_FEATURES << 'sketchup.rb'
def file_loaded?(_path); true; end
require_relative '../su_mcp/su_mcp/main'

class ModelLifecycleTest < Minitest::Test
  def test_save_failure_stops_open_and_close
    model = Minitest::Mock.new
    model.expect(:path, '', [])
    model.expect(:path, '', [])
    model.expect(:save, false, [String])
    model.expect(:save, false, [String])

    with_model(model) do |server, directory|
      target = File.join(directory, 'target.skp')
      File.write(target, 'fixture')
      Sketchup.stub(:open_file, ->(_path) { flunk 'open_file ran after a failed save' }) do
        error = assert_raises(IOError) { server.send(:open_model, 'path' => target) }
        assert_match(/Could not save/, error.message)
      end
      error = assert_raises(IOError) { server.send(:close_model) }
      assert_match(/Could not save/, error.message)
    end

    model.verify
  end

  def test_close_accepts_the_same_model_wrapper_with_a_new_document
    model = Struct.new(:path) do
      def save(path)
        self.path = path
        File.write(path, 'recovery')
        true
      end

      def modified?
        false
      end

      def close(_ignore_changes)
        self.path = ''
      end
    end.new('original.skp')

    with_model(model) do |server, _directory|
      result = server.send(:close_model)[:value]
      assert_equal '', result[:model_path]
      assert_equal 'recovery', File.read(result[:backup_path])
    end
  end

  def test_open_failure_reports_readable_recovery_file
    model = Struct.new(:path) do
      def save(path)
        self.path = path
        File.write(path, 'unsaved edits')
        true
      end

      def modified?
        false
      end
    end.new('original.skp')

    with_model(model) do |server, directory|
      target = File.join(directory, 'target.skp')
      File.write(target, 'target')
      Sketchup.stub(:open_file, lambda { |_path|
        assert_equal 'unsaved edits', File.read(model.path)
        false
      }) do
        error = assert_raises(IOError) { server.send(:open_model, 'path' => target) }
        assert_includes error.message, model.path
        assert_equal 'unsaved edits', File.read(model.path)
      end
    end
  end

  private

  def with_model(model)
    Dir.mktmpdir do |directory|
      Dir.stub(:tmpdir, directory) do
        Sketchup.stub(:active_model, model) { yield SU_MCP::Server.allocate, directory }
      end
    end
  end
end
