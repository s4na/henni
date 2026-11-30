require "fileutils"
require "json"
require "open3"
require "tmpdir"
require "henni"

RSpec.describe "exceptions raised by the mutated target" do
  let(:cli) { File.expand_path("../exe/henni", __dir__) }

  around do |example|
    Dir.mktmpdir("henni-target-exception-spec") do |root|
      @project = root
      FileUtils.mkdir_p(File.join(root, "lib"))
      example.run
    end
  end

  def write(path, body)
    FileUtils.mkdir_p(File.dirname(File.join(@project, path)))
    File.write(File.join(@project, path), body)
  end

  def run_report(runner)
    output, log, result = Open3.capture3(RbConfig.ruby, cli, "run", "--runner", runner,
                                        "lib/amount.rb", chdir: @project)
    [result.exitstatus, JSON.parse(output)]
  rescue JSON::ParserError
    raise "Invalid report: #{output}\n#{log}"
  end

  def guard(raise_statement)
    write("lib/amount.rb", <<~RUBY)
      module Amount
        class Invalid < StandardError; end

        def self.check(value)
          #{raise_statement} if value < 0
          value
        end
      end
    RUBY
  end

  [
    ['raise "negative amount"', "RuntimeError"],
    ['raise Invalid, "negative amount"', "Amount::Invalid"]
  ].each do |statement, exception_name|
    it "classifies #{exception_name} raised by the target in RSpec as killed after the recheck" do
      guard(statement)
      write("spec/amount_spec.rb", <<~RUBY)
        require_relative "../lib/amount"
        RSpec.describe(Amount) { it { expect(Amount.check(0)).to eq(0) } }
      RUBY
      code, report = run_report("rspec")
      expect(code).to eq(0)
      mutation = report.fetch("mutations").first
      expect(mutation).to include("status" => "killed", "killed_by" => "exception")
      suite = mutation.fetch("suites").fetch("rspec")
      expect(suite.fetch("failures").first).to include("exception" => exception_name, "raised_in_target" => true)
      expect(suite.fetch("baseline_recheck")).to include("status" => "passed")
    end
  end

  it "classifies an exception raised by the target through Minitest's wrapper as killed" do
    guard('raise "negative amount"')
    write("test/amount_test.rb", <<~RUBY)
      require "minitest/autorun"
      require_relative "../lib/amount"
      class AmountTest < Minitest::Test
        def test_zero
          assert_equal 0, Amount.check(0)
        end
      end
    RUBY
    code, report = run_report("minitest")
    expect(code).to eq(0)
    suite = report.fetch("mutations").first.fetch("suites").fetch("minitest")
    expect(suite).to include("status" => "killed", "killed_by" => "exception")
    expect(suite.fetch("baseline_recheck")).to include("status" => "passed")
  end

  it "keeps an I/O error raised by the target inconclusive" do
    guard('raise IOError, "closed"')
    write("spec/amount_spec.rb", <<~RUBY)
      require_relative "../lib/amount"
      RSpec.describe(Amount) { it { expect(Amount.check(0)).to eq(0) } }
    RUBY
    code, report = run_report("rspec")
    expect(code).to eq(2)
    suite = report.fetch("mutations").first.fetch("suites").fetch("rspec")
    expect(suite).to include("status" => "error", "reason" => "baseline or non-expectation failure")
    expect(suite.fetch("failures").first).not_to have_key("raised_in_target")
  end

  it "keeps a RuntimeError raised outside the target inconclusive" do
    write("lib/amount.rb", <<~RUBY)
      module Amount
        def self.sign(value)
          value == 0 ? "zero" : "other"
        end
      end
    RUBY
    write("spec/amount_spec.rb", <<~RUBY)
      require_relative "../lib/amount"
      RSpec.describe(Amount) { it { raise "changed" unless Amount.sign(0) == "zero" } }
    RUBY
    code, report = run_report("rspec")
    expect(code).to eq(2)
    suite = report.fetch("mutations").first.fetch("suites").fetch("rspec")
    expect(suite).to include("status" => "error")
    expect(suite.fetch("failures").first).to include("exception" => "RuntimeError")
    expect(suite.fetch("failures").first).not_to have_key("raised_in_target")
  end
end

RSpec.describe Henni::Executor do
  let(:executor) { described_class.new("snapshot", "lib/amount.rb", 60, { "rspec" => nil }) }
  let(:status) { instance_double(Process::Status, success?: false, exited?: true, exitstatus: 1) }
  let(:previous) { { status: "passed", loaded: true, digest: "original", example_ids: ["example"] } }

  def classify(example)
    result = { loaded: true, digest: "changed", exit_code: 1, expected_ids: ["example"], examples: [example] }
    executor.send(:classify, "rspec", result, status, "changed", previous)
  end

  it "detects an unlisted exception only when it was raised in the target" do
    failure = { id: "example", status: "failed", assertion: false, exception: "RuntimeError" }
    expect(classify(failure)[:status]).to eq("error")
    expect(classify(failure.merge(raised_in_target: true))).to include(status: "killed", killed_by: "exception")
  end

  it "requires every aggregated cause to be detected" do
    failure = { id: "example", status: "failed", assertion: false, exception: "RSpec::Expectations::MultipleExpectationsNotMetError",
                causes: [{ assertion: false, exception: "RuntimeError", raised_in_target: true },
                         { assertion: false, exception: "IOError", raised_in_target: false }] }
    expect(classify(failure)[:status]).to eq("error")
  end
end
