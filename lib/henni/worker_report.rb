require "digest"
require "json"

module Henni
  class WorkerReport
    def initialize(target, path)
      @target = File.realpath(target)
      @initial_state = target_state
      @path = path
    end

    def write(**result)
      loaded = $LOADED_FEATURES.any? { |file| File.absolute_path?(file) && File.identical?(file, @target) }
      digest = Digest::SHA256.file(@target).hexdigest
      File.write(@path, JSON.generate(result.merge(digest: digest, loaded: loaded, target_changed: target_state != @initial_state)))
    end

    # A failure raised from the target itself is a behavior change of the
    # mutated code. I/O and system errors stay inconclusive wherever they occur.
    def raised_in_target?(failure)
      return false if failure.is_a?(SystemCallError) || failure.is_a?(IOError)

      location = failure.backtrace_locations&.first
      path = location ? (location.absolute_path || location.path) : failure.backtrace&.first&.sub(/:\d+(?::in .*)?\z/, "")
      !path.nil? && File.exist?(path) && File.identical?(path, @target)
    end

    private

    # Also catch a rewrite followed by restoration of the original bytes.
    def target_state
      stat = File.stat(@target)
      [stat.dev, stat.ino, stat.ctime]
    end
  end
end
