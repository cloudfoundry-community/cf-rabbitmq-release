require 'spec_helper'
require 'fileutils'
require 'tmpdir'

RSpec.describe 'acceptance-tests management TLS server name', template: true do
  ERRAND_SPEC_PASSWORD = "p@ss'w\\\\ord\"$1".freeze
  ERRAND_SPEC_NODE_IPS = %w[10.0.0.1 10.0.0.2].freeze
  ERRAND_SPEC_HAPROXY_IP = '10.0.0.9'.freeze
  ERRAND_SPEC_LIBS = %w[common amqp_checks mgmt_checks cluster_checks haproxy_checks plugin_checks].freeze

  let(:links) do
    {
      'rabbitmq-server' => {
        'instances' => ERRAND_SPEC_NODE_IPS.map { |ip| { 'address' => ip } },
        'properties' => {
          'rabbitmq-server' => {
            'administrators' => {
              'management' => { 'username' => 'operator', 'password' => ERRAND_SPEC_PASSWORD }
            }
          }
        }
      },
      'rabbitmq-haproxy' => {
        'instances' => [{ 'address' => ERRAND_SPEC_HAPROXY_IP }],
        'properties' => {}
      }
    }
  end

  let(:properties) do
    {
      'acceptance-tests' => {
        'management_tls' => {
          'enabled' => true,
          'cacert' => "-----BEGIN CERTIFICATE-----\nZm9v\n-----END CERTIFICATE-----"
        }
      }
    }
  end

  def render_run(props)
    compiled_template('acceptance-tests', 'run.bash', props, links)
  end

  describe 'job spec' do
    let(:job_spec) { YAML.load_file('jobs/acceptance-tests/spec') }

    it 'declares management_tls.server_name defaulting to rabbitmq-mgmt' do
      property = job_spec['properties']['acceptance-tests.management_tls.server_name']
      expect(property).not_to be_nil
      expect(property['default']).to eq('rabbitmq-mgmt')
    end

    it 'packages the shared helper library' do
      expect(job_spec['templates']).to include('lib/common.bash.erb' => 'lib/common.bash')
    end
  end

  describe 'bin/run' do
    it 'exports the default server name and the TLS management port' do
      rendered = render_run(properties)
      expect(rendered).to include('export AT_MGMT_TLS_SERVER_NAME="rabbitmq-mgmt"')
      expect(rendered).to include('export AT_MGMT_TLS_PORT="15671"')
    end

    it 'exports a configured server name' do
      props = { 'acceptance-tests' => { 'management_tls' => { 'enabled' => true, 'server_name' => 'rmq.example.com' } } }
      expect(render_run(props)).to include('export AT_MGMT_TLS_SERVER_NAME="rmq.example.com"')
    end

    ['', 'has space', 'bad"quote', 'a:b', '-leading', 'trailing-', 'trailing.', '$(id)',
     'a..b', '.leading', 'a.-b', 'a-.b', ('a' * 64), (['a' * 63] * 4).join('.')].each do |bad|
      it "rejects the server name #{bad.inspect}" do
        props = { 'acceptance-tests' => { 'management_tls' => { 'enabled' => true, 'server_name' => bad } } }
        expect { render_run(props) }.to raise_error(/management_tls.server_name must be a DNS name/)
      end
    end

    ['rabbitmq-mgmt', 'rmq.example.com', 'rmq-1.example.com', 'a', '10.0.0.9', ('a' * 63), (['a' * 63] * 3 + ['a' * 61]).join('.')].each do |good|
      it "accepts the server name #{good.inspect}" do
        props = { 'acceptance-tests' => { 'management_tls' => { 'enabled' => true, 'server_name' => good } } }
        expect(render_run(props)).to include(%(export AT_MGMT_TLS_SERVER_NAME="#{good}"))
      end
    end

    it 'sources the shared helpers before the check libraries' do
      rendered = render_run(properties)
      expect(rendered.index('lib/common.bash')).to be < rendered.index('lib/amqp_checks.bash')
    end

    it 'keeps errexit, nounset, and pipefail' do
      expect(render_run(properties)).to include('set -euo pipefail')
    end
  end

  describe 'rendered errand run against a stand-in curl' do
    around do |example|
      Dir.mktmpdir('errand-spec') do |dir|
        @dir = dir
        example.run
      end
    end

    # Renders the errand and its libraries into a throwaway job directory and
    # runs bin/run with the stand-in curl and nc first on PATH.
    def run_errand(props, curl_rc: nil)
      job_dir = File.join(@dir, 'job')
      FileUtils.mkdir_p(File.join(job_dir, 'bin'))
      FileUtils.mkdir_p(File.join(job_dir, 'lib'))
      fake_dir = File.join(@dir, 'fake')
      FileUtils.mkdir_p(fake_dir)

      run = render_run(props).sub('/var/vcap/jobs/acceptance-tests', job_dir)
      File.write(File.join(job_dir, 'bin', 'run'), run)
      ERRAND_SPEC_LIBS.each do |lib|
        File.write(File.join(job_dir, 'lib', "#{lib}.bash"),
                   compiled_template('acceptance-tests', "lib/#{lib}.bash", props, links))
      end

      env = {
        'PATH' => "#{File.expand_path('spec/assets/errands/bin')}:#{ENV['PATH']}",
        'FAKE_CURL_DIR' => fake_dir,
        'TMPDIR' => @dir
      }
      env['FAKE_CURL_RC'] = curl_rc.to_s if curl_rc
      output, status = Open3.capture2e(env, 'bash', File.join(job_dir, 'bin', 'run'))
      calls = File.exist?("#{fake_dir}/calls.log") ? File.readlines("#{fake_dir}/calls.log", chomp: true) : []
      configs = File.exist?("#{fake_dir}/config.log") ? File.readlines("#{fake_dir}/config.log", chomp: true) : []
      { output: output, status: status, calls: calls, configs: configs }
    end

    context 'with management TLS on and every endpoint healthy' do
      let(:result) { run_errand(properties) }

      it 'passes every check that does not need the HAProxy socket' do
        failures = result[:output].lines.grep(/^\[FAIL\]/).reject { |l| l =~ /^\[FAIL\] H[45] / }
        expect(failures).to eq([])
        expect(result[:output]).to match(/\[PASS\] A1 /)
        expect(result[:output]).to match(/\[PASS\] A3 /)
        expect(result[:output]).to match(/\[PASS\] H1 /)
        expect(result[:output]).to match(/\[PASS\] H3 management port 15671 /)
      end

      it 'connects by name with --resolve to the primary node for node checks' do
        node_calls = result[:calls].select { |c| c.include?('/api/queues/') || c.include?('/api/nodes') }
        expect(node_calls).not_to be_empty
        node_calls.each do |call|
          expect(call).to include('--resolve rabbitmq-mgmt:15671:10.0.0.1')
          expect(call).to include('https://rabbitmq-mgmt:15671/')
          expect(call).not_to include('10.0.0.1:15671')
        end
      end

      it 'checks HAProxy over https on the TLS port, resolved to the HAProxy address' do
        haproxy_calls = result[:calls].select { |c| c.include?('--resolve rabbitmq-mgmt:15671:10.0.0.9') }
        expect(haproxy_calls.size).to eq(2)
        haproxy_calls.each do |call|
          expect(call).to include('https://rabbitmq-mgmt:15671/api/healthchecks/node')
        end
        expect(result[:calls].grep(%r{http://10\.0\.0\.9})).to eq([])
      end

      it 'keeps every management request off any proxy named in the environment' do
        mgmt_calls = result[:calls].select { |c| c.include?('-K ') }
        expect(mgmt_calls).not_to be_empty
        expect(mgmt_calls).to all(include("--noproxy *"))
      end

      it 'verifies against the configured CA file' do
        tls_calls = result[:calls].select { |c| c.include?('https://') }
        expect(tls_calls).to all(match(%r{--cacert \S+/mgmt_cacert\.pem}))
      end

      it 'never puts the password or -u on a command line' do
        expect(result[:calls]).not_to be_empty
        result[:calls].each do |call|
          expect(call).not_to include(ERRAND_SPEC_PASSWORD)
          expect(call).not_to match(/(^| )-u /)
          expect(call).to match(/(^| )-K \S+/)
        end
      end

      it 'passes credentials in a mode 0600 config file that is removed on exit' do
        escaped = ERRAND_SPEC_PASSWORD.gsub('\\') { '\\\\' }.gsub('"') { '\\"' }
        expected_config = %(user = "operator:#{escaped}")
        expect(result[:configs]).not_to be_empty
        result[:configs].each do |line|
          expect(line).to include('perm=600')
          expect(line).to end_with("content=#{expected_config}")
        end
        path = result[:configs].first[/^CONFIG (\S+)/, 1]
        expect(File.exist?(path)).to be(false)
      end
    end

    context 'with a custom server name' do
      it 'uses it in the URL and in --resolve' do
        props = properties.dup
        props['acceptance-tests'] = { 'management_tls' => properties['acceptance-tests']['management_tls'].merge('server_name' => 'rmq.example.com') }
        result = run_errand(props)
        expect(result[:calls]).to all(include('rmq.example.com'))
        expect(result[:calls].grep(/rabbitmq-mgmt/)).to eq([])
        expect(result[:calls]).to include(a_string_including('--resolve rmq.example.com:15671:10.0.0.9'))
      end
    end

    context 'with management TLS off' do
      let(:result) { run_errand({}) }

      it 'uses plain http against the addresses without --resolve' do
        expect(result[:calls]).to include(a_string_including('http://10.0.0.1:15672/api/nodes'))
        expect(result[:calls]).to include(a_string_including('http://10.0.0.9:15672/api/healthchecks/node'))
        expect(result[:calls].grep(/--resolve|https:/)).to eq([])
      end

      it 'still keeps the password off the command line' do
        result[:calls].each do |call|
          expect(call).not_to include(ERRAND_SPEC_PASSWORD)
          expect(call).to match(/(^| )-K \S+/)
        end
      end
    end

    context 'when every curl fails with exit 60' do
      let(:result) { run_errand(properties, curl_rc: 60) }

      it 'reports each failed check with the curl exit code instead of dying silently' do
        expect(result[:output]).to match(/\[FAIL\] A1 AMQP round-trip \(mgmt API\): could not ensure vhost exists: curl exited 60 /)
        expect(result[:output]).to match(/\[FAIL\] M1 create vhost .*: curl exited 60 /)
        expect(result[:output]).to match(/\[FAIL\] C3 no disk\/memory alarms: GET \/api\/health\/checks\/alarms failed: curl exited 60 /)
        expect(result[:output]).to match(/\[FAIL\] H1 HAProxy reachable.*: curl exited 60 /)
        expect(result[:output]).to include('management_tls.server_name')
      end

      it 'runs to the summary and exits with the failure count' do
        expect(result[:output]).to include('RESULT: FAILED')
        failures = result[:output].lines.grep(/^\[FAIL\]/).size
        expect(failures).to be > 10
        expect(result[:status].exitstatus).to eq(failures)
      end
    end
  end
end
