COVERAGE_ENABLED = begin
  require 'coverage'
  Coverage.start
  true
rescue LoadError, StandardError
  false
end

require 'rspec'
require 'rspec/core/formatters/base_formatter'
require 'open3'
require 'fileutils'
require 'tmpdir'
require 'stringio'
require 'rbconfig'

MAIN_RB      = File.expand_path('../main.rb', __dir__)
PROJECT_ROOT = File.dirname(MAIN_RB)
RUBY_BIN     = RbConfig.ruby

# ─── Load main.rb (top-level execution is guarded by __FILE__ == $PROGRAM_NAME)
require_relative '../main.rb'

# ─── Custom Formatter ─────────────────────────────────────────────────────────
class ReadableFormatter < RSpec::Core::Formatters::BaseFormatter
  RSpec::Core::Formatters.register(
    self,
    :example_group_started,
    :example_group_finished,
    :example_passed,
    :example_failed,
    :example_pending,
    :dump_summary
  )

  PASS  = "\e[32;1m[ PASS ]\e[0m"
  FAIL  = "\e[31;1m[ FAIL ]\e[0m"
  ERROR = "\e[31;1m[ERROR ]\e[0m"
  SKIP  = "\e[33;1m[ SKIP ]\e[0m"

  DIVIDER     = "\e[90m#{'─' * 72}\e[0m"
  DIVIDER_FAT = "\e[90m#{'═' * 72}\e[0m"

  GROUP_COLORS = [
    "\e[34;1m",
    "\e[35;1m",
    "\e[36;1m",
    "\e[33;1m",
  ].freeze

  def initialize(output)
    super
    @depth         = 0
    @top_idx       = -1
    @failures      = []
    @counts        = { passed: 0, failed: 0, pending: 0 }
  end

  def example_group_started(notification)
    group = notification.group
    if group.parent_groups.size <= 1
      output.puts if @depth.zero?
      @top_idx = (@top_idx + 1) % GROUP_COLORS.size
      output.puts "  #{GROUP_COLORS[@top_idx]}#{group.description}\e[0m"
    else
      output.puts "    #{'  ' * (@depth - 1)}\e[90m▸ \e[0m\e[37m#{group.description}\e[0m"
    end
    @depth += 1
  end

  def example_group_finished(_notification)
    @depth -= 1 if @depth > 0
  end

  def example_passed(notification)
    @counts[:passed] += 1
    print_example(PASS, notification.example)
  end

  def example_failed(notification)
    @counts[:failed] += 1
    ex    = notification.example
    exc   = ex.execution_result.exception
    badge = exc.is_a?(RSpec::Expectations::ExpectationNotMetError) ? FAIL : ERROR
    print_example(badge, ex)
    @failures << notification
  end

  def example_pending(notification)
    @counts[:pending] += 1
    ex = notification.example
    output.puts "    #{'  ' * [0, @depth - 1].max}#{SKIP}  #{ex.description}"
  end

  def dump_summary(notification)
    output.puts
    output.puts DIVIDER_FAT

    unless @failures.empty?
      output.puts "\n  \e[1;31mFailures:\e[0m\n"
      @failures.each_with_index do |n, i|
        ex  = n.example
        exc = ex.execution_result.exception
        output.puts "  \e[1m#{i + 1}) #{ex.full_description}\e[0m"
        exc.message.lines.first(6).each { |line| output.puts "     \e[31m#{line.rstrip}\e[0m" }
        output.puts "     \e[90m# #{ex.location}\e[0m"
        output.puts
      end
      output.puts DIVIDER
    end

    t   = notification.examples.size
    p   = @counts[:passed]
    f   = @counts[:failed]
    s   = @counts[:pending]
    sec = format('%.3fs', notification.duration)

    parts = ["\e[32m#{p} passed\e[0m"]
    parts << "\e[31m#{f} failed\e[0m"  if f > 0
    parts << "\e[33m#{s} pending\e[0m" if s > 0

    overall = f.zero? ? "\e[32;1m✔  All #{t} tests passed\e[0m" : "\e[31;1m✖  #{f} of #{t} tests failed\e[0m"
    output.puts "\n  #{overall}"
    output.puts "  #{parts.join('  |  ')}  \e[90m(#{sec})\e[0m"
    output.puts DIVIDER_FAT
  end

  private

  def print_example(badge, example)
    indent = '  ' * [0, @depth - 1].max
    time   = format('%.3fs', example.execution_result.run_time)
    output.puts "    #{indent}#{badge}  #{example.description}  \e[90m(#{time})\e[0m"
  end
end

# ─── Coverage Report ──────────────────────────────────────────────────────────
def print_coverage_report
  return unless COVERAGE_ENABLED

  result = Coverage.result
  lines  = result[MAIN_RB] || result[File.realpath(MAIN_RB)]
  if lines.nil?
    puts "\n  Coverage: main.rb was not tracked"
    return
  end

  executable = lines.compact
  covered    = executable.count { |hits| hits.positive? }
  total      = executable.size
  percent    = total.zero? ? 0.0 : (covered * 100.0 / total)
  puts format("\n  Coverage: %d/%d executable lines in main.rb (%.1f%%)", covered, total, percent)
  puts '  (script body under __FILE__ == $PROGRAM_NAME is exercised in subprocesses and not counted)'
rescue StandardError => e
  puts "\n  Coverage: unavailable (#{e.class})"
end

# ─── ENV Helper ───────────────────────────────────────────────────────────────
# Temporarily sets (or unsets, when value is nil) an ENV key for the block.
def with_env(key, value)
  saved = ENV.key?(key) ? ENV[key] : :__unset__
  value.nil? ? ENV.delete(key) : ENV[key] = value
  yield
ensure
  saved == :__unset__ ? ENV.delete(key) : ENV[key] = saved
end

# ─── Output Capture Helper ────────────────────────────────────────────────────
def capture_stdout
  original = $stdout
  $stdout  = StringIO.new
  yield
  $stdout.string
ensure
  $stdout = original
end

def capture_stderr
  original = $stderr
  $stderr  = StringIO.new
  yield
  $stderr.string
ensure
  $stderr = original
end

# ─── Open3.popen3 Fake ────────────────────────────────────────────────────────
# Stubs Open3.popen3 so run_command never spawns a real process.
def stub_popen3(stdout: '', stderr: '', success: true)
  status   = double('Process::Status', success?: success)
  wait_thr = double('wait_thr', value: status)
  allow(Open3).to receive(:popen3) do |_cmd, &block|
    block.call(StringIO.new, StringIO.new(stdout), StringIO.new(stderr), wait_thr)
  end
end

# ─── Subprocess Helpers ───────────────────────────────────────────────────────
REQUIRED_INPUTS = %w[
  AC_REPOSITORY_DIR
  AC_CODE_PUSH_TOKEN
  AC_CODE_PUSH_APP_NAME
  AC_CODE_PUSH_DEPLOYMENT_NAME
  AC_CODE_PUSH_TARGET_BINARY_VERSION
].freeze

OPTIONAL_INPUTS = %w[
  AC_OUTPUT_TYPE
  AC_CODE_PUSH_SERVER_URL
  AC_CODE_PUSH_AUTH_URL
  AC_CODE_PUSH_DESCRIPTION
  AC_CODE_PUSH_ROLLOUT_PERCENTAGE
  AC_CODE_PUSH_EXTRA_ARGUMENTS
].freeze

# Fake `sudo` and `appcircle-code-push` executables. They only append their
# arguments (and working directory) to a log file, so no npm install, login or
# release is ever performed. Setting STUB_CODE_PUSH_EXIT makes the CodePush
# stub fail with a message on stderr.
SUDO_STUB = <<~SH
  #!/bin/sh
  echo "sudo $*" >> "$STUB_LOG"
  exit 0
SH

CODE_PUSH_STUB = <<~SH
  #!/bin/sh
  echo "appcircle-code-push $*|cwd=$(pwd -P)" >> "$STUB_LOG"
  if [ -n "$STUB_CODE_PUSH_EXIT" ]; then
    echo "stub code-push failure" >&2
    exit "$STUB_CODE_PUSH_EXIT"
  fi
  exit 0
SH

# Creates a tmpdir with stub binaries, a stub log and a fake repository dir.
def with_stub_toolchain
  Dir.mktmpdir('codepush_test') do |tmp|
    bin_dir = File.join(tmp, 'bin')
    repo    = File.join(tmp, 'repo')
    FileUtils.mkdir_p([bin_dir, repo])
    { 'sudo' => SUDO_STUB, 'appcircle-code-push' => CODE_PUSH_STUB }.each do |name, body|
      path = File.join(bin_dir, name)
      File.write(path, body)
      File.chmod(0o755, path)
    end
    yield(bin_dir: bin_dir, repo: File.realpath(repo), log: File.join(tmp, 'stub.log'))
  end
end

# Run main.rb in a child process with a controlled ENV. Every AC_ input the
# script reads is unset first so the parent environment cannot leak in; nil
# values in `env` explicitly unset a key.
def run_main(env = {})
  clean_env = (REQUIRED_INPUTS + OPTIONAL_INPUTS).to_h { |k| [k, nil] }
  clean_env['STUB_CODE_PUSH_EXIT'] = nil
  Open3.capture3(clean_env.merge(env), "#{RUBY_BIN} #{MAIN_RB}", unsetenv_others: false)
end

# Valid values for every required input, pointing at the stubbed toolchain.
def full_env(stubs, overrides = {})
  {
    'PATH'                               => "#{stubs[:bin_dir]}:#{ENV['PATH']}",
    'STUB_LOG'                           => stubs[:log],
    'AC_REPOSITORY_DIR'                  => stubs[:repo],
    'AC_CODE_PUSH_TOKEN'                 => 'tok123',
    'AC_CODE_PUSH_APP_NAME'              => 'MyApp',
    'AC_CODE_PUSH_DEPLOYMENT_NAME'       => 'Staging',
    'AC_CODE_PUSH_TARGET_BINARY_VERSION' => '1.0.0',
  }.merge(overrides)
end

def commands_from(stdout)
  stdout.lines.grep(/\A@@\[command\] /).map { |l| l.sub('@@[command] ', '').chomp }
end

def stub_log(stubs)
  File.exist?(stubs[:log]) ? File.read(stubs[:log]).lines.map(&:chomp) : []
end

# ─── Tests ────────────────────────────────────────────────────────────────────

RSpec.describe '#get_env_variable' do
  context 'positive path – key present and non-empty' do
    it 'returns the value as-is' do
      with_env('_AC_TEST_KEY', 'hello') { expect(get_env_variable('_AC_TEST_KEY')).to eq('hello') }
    end

    it 'returns a whitespace-only value as-is' do
      with_env('_AC_TEST_KEY', '  ') { expect(get_env_variable('_AC_TEST_KEY')).to eq('  ') }
    end

    it 'returns a numeric-looking value as a String' do
      with_env('_AC_TEST_KEY', '50') { expect(get_env_variable('_AC_TEST_KEY')).to eq('50') }
    end
  end

  context 'negative path – missing or empty key' do
    it 'returns nil when the key is not set' do
      with_env('_AC_TEST_KEY', nil) { expect(get_env_variable('_AC_TEST_KEY')).to be_nil }
    end

    it 'returns nil when the key is an empty string' do
      with_env('_AC_TEST_KEY', '') { expect(get_env_variable('_AC_TEST_KEY')).to be_nil }
    end

    it 'does not abort when the key is missing' do
      with_env('_AC_TEST_KEY', nil) { expect { get_env_variable('_AC_TEST_KEY') }.not_to raise_error }
    end
  end

  context 'error branch – invalid key' do
    it 'raises TypeError for a nil key' do
      expect { get_env_variable(nil) }.to raise_error(TypeError)
    end
  end
end

RSpec.describe '#env_has_key' do
  context 'positive path – key present and non-empty' do
    it 'returns the value as-is' do
      with_env('_AC_TEST_KEY', 'my_value') { expect(env_has_key('_AC_TEST_KEY')).to eq('my_value') }
    end

    it 'returns a path-like value without modification' do
      with_env('_AC_TEST_KEY', '/tmp/some/path') { expect(env_has_key('_AC_TEST_KEY')).to eq('/tmp/some/path') }
    end

    it 'returns a whitespace-only value as-is' do
      with_env('_AC_TEST_KEY', ' ') { expect(env_has_key('_AC_TEST_KEY')).to eq(' ') }
    end
  end

  context 'error branch – missing key' do
    it 'raises SystemExit when the key is not set' do
      with_env('_AC_TEST_KEY', nil) do
        capture_stderr { expect { env_has_key('_AC_TEST_KEY') }.to raise_error(SystemExit) }
      end
    end

    it 'exits with status 1' do
      with_env('_AC_TEST_KEY', nil) do
        capture_stderr do
          expect { env_has_key('_AC_TEST_KEY') }.to raise_error(SystemExit) { |e| expect(e.status).to eq(1) }
        end
      end
    end

    it 'writes "Missing <key>." to stderr' do
      with_env('_AC_TEST_KEY', nil) do
        err = capture_stderr do
          env_has_key('_AC_TEST_KEY')
        rescue SystemExit
          nil
        end
        expect(err).to include('Missing _AC_TEST_KEY.')
      end
    end
  end

  context 'error branch – empty key' do
    it 'raises SystemExit when the key is an empty string' do
      with_env('_AC_TEST_KEY', '') do
        capture_stderr { expect { env_has_key('_AC_TEST_KEY') }.to raise_error(SystemExit) }
      end
    end
  end

  context 'error branch – invalid key' do
    it 'raises TypeError for a nil key' do
      expect { env_has_key(nil) }.to raise_error(TypeError)
    end
  end
end

RSpec.describe '#run_command' do
  context 'positive path – command succeeds' do
    it 'passes the command string to Open3.popen3 unchanged' do
      stub_popen3
      capture_stdout { run_command('appcircle-code-push login --accessKey abc') }
      expect(Open3).to have_received(:popen3).with('appcircle-code-push login --accessKey abc')
    end

    it 'logs the command with the @@[command] prefix' do
      stub_popen3
      out = capture_stdout { run_command('echo hi') }
      expect(out.lines.first).to eq("@@[command] echo hi\n")
    end

    it 'streams every stdout line of the command' do
      stub_popen3(stdout: "line one\nline two\n")
      out = capture_stdout { run_command('some-cmd') }
      expect(out).to include("line one\n", "line two\n")
    end

    it 'does not raise' do
      stub_popen3
      expect { capture_stdout { run_command('some-cmd') } }.not_to raise_error
    end
  end

  context 'empty / nil input' do
    it 'logs an empty command and forwards it to Open3.popen3' do
      stub_popen3
      out = capture_stdout { run_command('') }
      expect(out.lines.first).to eq("@@[command] \n")
      expect(Open3).to have_received(:popen3).with('')
    end

    it 'raises TypeError for a nil command without spawning anything' do
      expect { capture_stdout { run_command(nil) } }.to raise_error(TypeError)
    end
  end

  context 'error branch – command fails' do
    it 'raises RuntimeError carrying the stderr output' do
      stub_popen3(stderr: 'login failed', success: false)
      expect { capture_stdout { run_command('bad-cmd') } }.to raise_error(RuntimeError, 'login failed')
    end

    it 'prints stderr to stdout before raising' do
      stub_popen3(stderr: 'login failed', success: false)
      out = capture_stdout do
        run_command('bad-cmd')
      rescue RuntimeError
        nil
      end
      expect(out).to include('login failed')
    end
  end
end

RSpec.describe 'main.rb script – ENV validation' do
  REQUIRED_INPUTS.each_with_index do |key, idx|
    context "when #{key} is missing" do
      it 'exits non-zero and reports the missing input on stderr' do
        with_stub_toolchain do |stubs|
          env = full_env(stubs).merge(key => nil)
          out, err, status = run_main(env)
          expect(status.exitstatus).to eq(1)
          expect(err).to include("Missing #{key}.")
          expect(commands_from(out)).to be_empty
          expect(stub_log(stubs)).to be_empty
        end
      end
    end

    context "when #{key} is empty" do
      it 'exits non-zero and reports the missing input on stderr' do
        with_stub_toolchain do |stubs|
          env = full_env(stubs).merge(key => '')
          out, err, status = run_main(env)
          expect(status.exitstatus).to eq(1)
          expect(err).to include("Missing #{key}.")
          expect(commands_from(out)).to be_empty
          expect(stub_log(stubs)).to be_empty
        end
      end
    end

    next if idx.zero?

    it "validates #{REQUIRED_INPUTS[idx - 1]} before #{key}" do
      with_stub_toolchain do |stubs|
        env = full_env(stubs).merge(REQUIRED_INPUTS[idx - 1] => nil, key => nil)
        _out, err, _status = run_main(env)
        expect(err).to include("Missing #{REQUIRED_INPUTS[idx - 1]}.")
        expect(err).not_to include("Missing #{key}.")
      end
    end
  end

  it 'reports only the first missing input' do
    _out, err, _status = run_main
    expect(err.scan('Missing ').size).to eq(1)
  end

  # AC_OUTPUT_TYPE is optional: when missing or empty the platform falls back
  # to ios and the script still runs.
  context 'when AC_OUTPUT_TYPE is missing' do
    it 'does not fail and releases for ios' do
      with_stub_toolchain do |stubs|
        out, err, status = run_main(full_env(stubs, 'AC_OUTPUT_TYPE' => nil))
        expect(status.exitstatus).to eq(0), err
        expect(err).not_to include('AC_OUTPUT_TYPE')
        expect(commands_from(out).last).to start_with('appcircle-code-push release-react MyApp ios ')
      end
    end
  end

  context 'when AC_OUTPUT_TYPE is empty' do
    it 'does not fail and releases for ios' do
      with_stub_toolchain do |stubs|
        out, err, status = run_main(full_env(stubs, 'AC_OUTPUT_TYPE' => ''))
        expect(status.exitstatus).to eq(0), err
        expect(err).not_to include('AC_OUTPUT_TYPE')
        expect(commands_from(out).last).to start_with('appcircle-code-push release-react MyApp ios ')
      end
    end
  end
end

RSpec.describe 'main.rb script – composed commands (stubbed toolchain)' do
  context 'with only the required inputs' do
    it 'runs install, login and release in order with the expected command strings' do
      with_stub_toolchain do |stubs|
        out, err, status = run_main(full_env(stubs))
        expect(status.exitstatus).to eq(0), err
        expect(commands_from(out)).to eq([
          'sudo npm install -g @appcircle/codepush-cli',
          'appcircle-code-push login --accessKey tok123',
          'appcircle-code-push release-react MyApp ios --deploymentName Staging --targetBinaryVersion 1.0.0',
        ])
      end
    end

    it 'invokes only the stubbed binaries' do
      with_stub_toolchain do |stubs|
        run_main(full_env(stubs))
        log = stub_log(stubs)
        expect(log.size).to eq(3)
        expect(log[0]).to eq('sudo npm install -g @appcircle/codepush-cli')
      end
    end

    it 'runs the release command inside AC_REPOSITORY_DIR' do
      with_stub_toolchain do |stubs|
        run_main(full_env(stubs))
        release = stub_log(stubs).find { |l| l.include?('release-react') }
        expect(release).to end_with("|cwd=#{stubs[:repo]}")
      end
    end
  end

  context 'platform detection from AC_OUTPUT_TYPE' do
    { 'apk' => 'android', 'aab' => 'android', 'APK' => 'android', 'AAB' => 'android',
      'ipa' => 'ios', 'something' => 'ios' }.each do |type, platform|
      it "uses #{platform} for AC_OUTPUT_TYPE=#{type}" do
        with_stub_toolchain do |stubs|
          out, err, status = run_main(full_env(stubs, 'AC_OUTPUT_TYPE' => type))
          expect(status.exitstatus).to eq(0), err
          expect(commands_from(out).last).to start_with("appcircle-code-push release-react MyApp #{platform} ")
        end
      end
    end
  end

  context 'login command' do
    it 'adds --serverUrl and --authUrl when both are set' do
      with_stub_toolchain do |stubs|
        env = full_env(stubs, 'AC_CODE_PUSH_SERVER_URL' => 'https://s.example',
                              'AC_CODE_PUSH_AUTH_URL'   => 'https://a.example')
        out, = run_main(env)
        expect(commands_from(out)[1]).to eq(
          'appcircle-code-push login --accessKey tok123 --serverUrl https://s.example --authUrl https://a.example'
        )
      end
    end

    it 'ignores the server URL when the auth URL is missing' do
      with_stub_toolchain do |stubs|
        out, = run_main(full_env(stubs, 'AC_CODE_PUSH_SERVER_URL' => 'https://s.example'))
        expect(commands_from(out)[1]).to eq('appcircle-code-push login --accessKey tok123')
      end
    end

    it 'ignores the auth URL when the server URL is empty' do
      with_stub_toolchain do |stubs|
        out, = run_main(full_env(stubs, 'AC_CODE_PUSH_SERVER_URL' => '',
                                        'AC_CODE_PUSH_AUTH_URL'   => 'https://a.example'))
        expect(commands_from(out)[1]).to eq('appcircle-code-push login --accessKey tok123')
      end
    end
  end

  context 'release command optional arguments' do
    it 'appends description, rollout and extra arguments in order' do
      with_stub_toolchain do |stubs|
        env = full_env(stubs, 'AC_OUTPUT_TYPE'                  => 'apk',
                              'AC_CODE_PUSH_DESCRIPTION'        => 'Fix crash',
                              'AC_CODE_PUSH_ROLLOUT_PERCENTAGE' => '25',
                              'AC_CODE_PUSH_EXTRA_ARGUMENTS'    => '--debug')
        out, err, status = run_main(env)
        expect(status.exitstatus).to eq(0), err
        expect(commands_from(out).last).to eq(
          'appcircle-code-push release-react MyApp android --deploymentName Staging ' \
          "--targetBinaryVersion 1.0.0 --description 'Fix crash' --rollout 25 --debug"
        )
      end
    end

    it 'omits optional arguments that are empty' do
      with_stub_toolchain do |stubs|
        env = full_env(stubs, 'AC_CODE_PUSH_DESCRIPTION'        => '',
                              'AC_CODE_PUSH_ROLLOUT_PERCENTAGE' => '',
                              'AC_CODE_PUSH_EXTRA_ARGUMENTS'    => '')
        out, = run_main(env)
        release = commands_from(out).last
        expect(release).not_to include('--description')
        expect(release).not_to include('--rollout')
        expect(release).to end_with('--targetBinaryVersion 1.0.0')
      end
    end
  end

  context 'when the CodePush CLI fails' do
    it 'exits non-zero with the CLI stderr and stops after login' do
      with_stub_toolchain do |stubs|
        out, err, status = run_main(full_env(stubs, 'STUB_CODE_PUSH_EXIT' => '3'))
        expect(status.success?).to be(false)
        expect(err).to include('stub code-push failure')
        expect(commands_from(out).size).to eq(2)
        expect(stub_log(stubs).none? { |l| l.include?('release-react') }).to be(true)
      end
    end
  end
end

RSpec.describe 'loading main.rb as a library' do
  def require_main_in_subprocess(code)
    script = "require #{MAIN_RB.inspect}; #{code}"
    Open3.capture3({ 'AC_REPOSITORY_DIR' => nil }, RUBY_BIN, '-e', script)
  end

  it 'does not execute the script body when required' do
    out, err, status = require_main_in_subprocess("puts 'loaded'")
    expect(status.exitstatus).to eq(0)
    expect(out.strip).to eq('loaded')
    expect(err).not_to include('Missing')
  end

  it 'defines the helper functions when required' do
    out, = require_main_in_subprocess(
      'puts %w[get_env_variable env_has_key run_command].all? { |m| respond_to?(m, true) }'
    )
    expect(out.strip).to eq('true')
  end
end

if __FILE__ == $PROGRAM_NAME
  RSpec.configure do |config|
    config.add_formatter ReadableFormatter
    config.color = true
    config.order = :defined
  end

  status = RSpec::Core::Runner.run(['--order', 'defined'])
  print_coverage_report
  exit status
end
