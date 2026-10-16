require 'spec_helper'
require 'fileutils'
require 'tmpdir'

# The errand runs under `set -euo pipefail`. A reader that exits at its first
# match (grep -q, grep -m, head) at the end of a pipe closes the pipe while the
# producer is still writing. The producer then dies of SIGPIPE and pipefail makes
# the whole pipeline exit 141, even though the match was found. These specs keep
# that pattern out of the errand and prove the P8 check survives a large body.
RSpec.describe 'acceptance-tests early-exit readers under pipefail', template: true do
  LIB_NAMES = %w[common amqp_checks mgmt_checks cluster_checks haproxy_checks plugin_checks].freeze

  let(:links) do
    {
      'rabbitmq-server' => {
        'instances' => [{ 'address' => '10.0.0.1' }],
        'properties' => {
          'rabbitmq-server' => {
            'administrators' => { 'management' => { 'username' => 'operator', 'password' => 'secret' } }
          }
        }
      },
      'rabbitmq-haproxy' => { 'instances' => [{ 'address' => '10.0.0.9' }], 'properties' => {} }
    }
  end

  describe 'rendered libraries' do
    LIB_NAMES.each do |lib|
      it "lib/#{lib}.bash has no early-exit reader at the end of a pipe" do
        rendered = compiled_template('acceptance-tests', "lib/#{lib}.bash", {}, links)
        offenders = rendered.lines.each_with_index.select do |line, _|
          code = line.sub(/^\s*#.*/, '')
          code =~ /(?<!\|)\|(?!\|)\s*(grep\s+(-\S+\s+)*-\S*[qm]\S*|head)\b/
        end
        expect(offenders.map { |line, idx| "#{idx + 1}: #{line.strip}" }).to eq([])
      end
    end
  end

  describe 'P8 prometheus metrics check' do
    around do |example|
      Dir.mktmpdir('p8-spec') do |dir|
        @dir = dir
        example.run
      end
    end

    # Runs only the P8 check, rendered from the real libraries, under the same
    # shell options as bin/run and with the stand-in curl serving the metrics.
    def run_p8(lines)
      props = { 'acceptance-tests' => { 'enabled_plugins' => ['rabbitmq_prometheus'] } }
      LIB_NAMES.each do |lib|
        File.write(File.join(@dir, "#{lib}.bash"), compiled_template('acceptance-tests', "lib/#{lib}.bash", props, links))
      end
      harness = File.join(@dir, 'harness.bash')
      File.write(harness, <<~BASH)
        set -euo pipefail
        at_pass() { echo "[PASS] $1"; }
        at_fail() { echo "[FAIL] $1${2:+: $2}"; }
        export AT_ENABLED_PLUGINS="rabbitmq_prometheus" AT_PRIMARY_NODE="10.0.0.1"
        source "#{@dir}/plugin_checks.bash"
        _at_p8_prometheus_metrics
      BASH
      env = {
        'PATH' => "#{File.expand_path('spec/assets/errands/bin')}:#{ENV['PATH']}",
        'FAKE_CURL_DIR' => @dir,
        'FAKE_METRICS_LINES' => lines.to_s
      }
      Open3.capture2e(env, 'bash', harness)
    end

    it 'passes against a small body' do
      output, status = run_p8(3)
      expect(output).to match(/\[PASS\] P8 /)
      expect(status.exitstatus).to eq(0)
    end

    it 'passes against the 275-line body the live endpoint serves' do
      output, status = run_p8(275)
      expect(output).to match(/\[PASS\] P8 /)
      expect(status.exitstatus).to eq(0)
    end

    it 'passes against a body of 200,000 lines' do
      output, status = run_p8(200_000)
      expect(output).to match(/\[PASS\] P8 .*Prometheus text format confirmed/)
      expect(status.exitstatus).to eq(0)
    end

    it 'fails the check, not the shell, when the body has no HELP line' do
      output, status = run_p8(0)
      expect(output).to match(/\[FAIL\] P8 .*'# HELP' not found/)
      expect(status.exitstatus).to eq(0)
    end
  end
end
