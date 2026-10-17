require 'spec_helper'
require 'fileutils'
require 'tmpdir'

RSpec.describe 'smoke-tests management TLS server name', template: true do
  SMOKE_SPEC_PASSWORD = "p@ss'w\\\\ord\"$1".freeze

  let(:links) do
    {
      'rabbitmq-server' => {
        'instances' => [{ 'address' => '10.0.0.1' }],
        'properties' => {
          'rabbitmq-server' => {
            'administrators' => {
              'management' => { 'username' => 'operator', 'password' => SMOKE_SPEC_PASSWORD }
            }
          }
        }
      }
    }
  end

  let(:tls_properties) do
    {
      'smoke-tests' => {
        'rabbitmq_mgmt_port' => 15_671,
        'tls' => {
          'enabled' => true,
          'cacert' => "-----BEGIN CERTIFICATE-----\nZm9v\n-----END CERTIFICATE-----"
        }
      }
    }
  end

  def render_smoke(props)
    compiled_template('smoke-tests', 'smoke-tests.bash', props, links)
  end

  describe 'job spec' do
    let(:job_spec) { YAML.load_file('jobs/smoke-tests/spec') }

    it 'declares tls.server_name defaulting to rabbitmq-mgmt' do
      property = job_spec['properties']['smoke-tests.tls.server_name']
      expect(property).not_to be_nil
      expect(property['default']).to eq('rabbitmq-mgmt')
    end
  end

  describe 'rendered script' do
    it 'renders the default server name' do
      expect(render_smoke(tls_properties)).to include('TLS_SERVER_NAME="rabbitmq-mgmt"')
    end

    it 'renders a configured server name' do
      props = { 'smoke-tests' => tls_properties['smoke-tests'].merge('tls' => tls_properties['smoke-tests']['tls'].merge('server_name' => 'rmq.example.com')) }
      expect(render_smoke(props)).to include('TLS_SERVER_NAME="rmq.example.com"')
    end

    ['', 'has space', 'bad"quote', 'a:b', '-leading', 'trailing-', 'trailing.', '$(id)',
     'a..b', '.leading', 'a.-b', 'a-.b', ('a' * 64), (['a' * 63] * 4).join('.')].each do |bad|
      it "rejects the server name #{bad.inspect}" do
        props = { 'smoke-tests' => tls_properties['smoke-tests'].merge('tls' => tls_properties['smoke-tests']['tls'].merge('server_name' => bad)) }
        expect { render_smoke(props) }.to raise_error(/smoke-tests.tls.server_name must be a DNS name/)
      end
    end

    ['rabbitmq-mgmt', 'rmq.example.com', 'rmq-1.example.com', 'a', '10.0.0.9', ('a' * 63), (['a' * 63] * 3 + ['a' * 61]).join('.')].each do |good|
      it "accepts the server name #{good.inspect}" do
        props = { 'smoke-tests' => tls_properties['smoke-tests'].merge('tls' => tls_properties['smoke-tests']['tls'].merge('server_name' => good)) }
        expect(render_smoke(props)).to include(%(TLS_SERVER_NAME="#{good}"))
      end
    end

    it 'keeps the curl credentials file in the job data directory, not in /tmp' do
      rendered = render_smoke(tls_properties)
      expect(rendered).to include('CONFIG_DIR="/var/vcap/data/smoke-tests/tmp"')
      expect(rendered).to include('mktemp "${CONFIG_DIR}/smoke-tests-curl.XXXXXX"')
      expect(rendered).not_to include('/tmp/smoke-tests-curl')
      expect(rendered).not_to include('${TMPDIR:-/tmp}')
    end

    it 'no longer hard-codes 127.0.0.1 into any URL' do
      expect(render_smoke(tls_properties)).not_to match(%r{://\$\{RMQ_HOST\}})
    end

    it 'does not pass credentials with -u' do
      expect(render_smoke(tls_properties)).not_to match(/(^|\s)-u\s/)
    end

    it 'maps the server name to the colocated node with --resolve' do
      expect(render_smoke(tls_properties)).to include('--resolve "${TLS_SERVER_NAME}:${MGMT_PORT}:${RMQ_HOST}"')
    end
  end

  describe 'rendered script run against a stand-in curl' do
    around do |example|
      Dir.mktmpdir('smoke-spec') do |dir|
        @dir = dir
        example.run
      end
    end

    def run_smoke(props, curl_rc: nil)
      fake_dir = File.join(@dir, 'fake')
      FileUtils.mkdir_p(fake_dir)
      script = File.join(@dir, 'smoke-tests')
      cacert = File.join(@dir, 'cacert.pem')
      config_dir = File.join(@dir, 'data', 'tmp')
      rendered = render_smoke(props)
                 .sub('/var/vcap/jobs/smoke-tests/etc/cacert.pem', cacert)
                 .sub('/var/vcap/data/smoke-tests/tmp', config_dir)
      File.write(script, rendered)
      File.write(cacert, "-----BEGIN CERTIFICATE-----\nZm9v\n-----END CERTIFICATE-----\n")

      env = {
        'PATH' => "#{File.expand_path('spec/assets/errands/bin')}:#{ENV['PATH']}",
        'FAKE_CURL_DIR' => fake_dir,
        'TMPDIR' => @dir
      }
      env['FAKE_CURL_RC'] = curl_rc.to_s if curl_rc
      output, status = Open3.capture2e(env, 'bash', script)
      calls = File.exist?("#{fake_dir}/calls.log") ? File.readlines("#{fake_dir}/calls.log", chomp: true) : []
      configs = File.exist?("#{fake_dir}/config.log") ? File.readlines("#{fake_dir}/config.log", chomp: true) : []
      { output: output, status: status, calls: calls, configs: configs, cacert: cacert, config_dir: config_dir }
    end

    context 'with TLS on and a healthy node' do
      let(:result) { run_smoke(tls_properties) }

      it 'passes every check' do
        expect(result[:output]).to include('5/5 passed')
        expect(result[:status].exitstatus).to eq(0)
      end

      it 'connects to 127.0.0.1 through --resolve and verifies the server name' do
        expect(result[:calls]).not_to be_empty
        result[:calls].each do |call|
          expect(call).to include('--resolve rabbitmq-mgmt:15671:127.0.0.1')
          expect(call).to include('https://rabbitmq-mgmt:15671/')
          expect(call).to include("--cacert #{result[:cacert]}")
          expect(call).not_to include('://127.0.0.1')
        end
      end

      it 'keeps every request off any proxy named in the environment' do
        expect(result[:calls]).not_to be_empty
        expect(result[:calls]).to all(include('--noproxy *'))
      end

      it 'writes the credentials file inside the job data directory with owner-only access' do
        path = result[:configs].first[/^CONFIG (\S+)/, 1]
        expect(File.dirname(path)).to eq(result[:config_dir])
        expect(File.stat(result[:config_dir]).mode & 0o777).to eq(0o700)
      end

      it 'keeps the password and -u off every command line' do
        result[:calls].each do |call|
          expect(call).not_to include(SMOKE_SPEC_PASSWORD)
          expect(call).not_to match(/(^| )-u /)
          expect(call).to match(/(^| )-K \S+/)
        end
      end

      it 'passes credentials in a mode 0600 config file that is removed on exit' do
        escaped = SMOKE_SPEC_PASSWORD.gsub('\\') { '\\\\' }.gsub('"') { '\\"' }
        expect(result[:configs]).not_to be_empty
        result[:configs].each do |line|
          expect(line).to include('perm=600')
          expect(line).to end_with(%(content=user = "operator:#{escaped}"))
        end
        path = result[:configs].first[/^CONFIG (\S+)/, 1]
        expect(File.exist?(path)).to be(false)
      end
    end

    context 'when an earlier run was killed and left its credentials file behind' do
      it 'removes the stale file and leaves a recent one alone' do
        FileUtils.mkdir_p(File.join(@dir, 'data', 'tmp'))
        stale = File.join(@dir, 'data', 'tmp', 'smoke-tests-curl.STALE1')
        recent = File.join(@dir, 'data', 'tmp', 'smoke-tests-curl.RECENT')
        File.write(stale, 'x')
        File.write(recent, 'x')
        old_time = Time.now - 2 * 60 * 60
        File.utime(old_time, old_time, stale)
        run_smoke(tls_properties)
        expect(File.exist?(stale)).to be(false)
        expect(File.exist?(recent)).to be(true)
      end
    end

    context 'with TLS on and a custom server name' do
      it 'uses it in the URL and in --resolve' do
        props = { 'smoke-tests' => tls_properties['smoke-tests'].merge('tls' => tls_properties['smoke-tests']['tls'].merge('server_name' => 'rmq.example.com')) }
        result = run_smoke(props)
        expect(result[:calls]).to all(include('--resolve rmq.example.com:15671:127.0.0.1'))
        expect(result[:calls]).to all(include('https://rmq.example.com:15671/'))
      end
    end

    context 'with TLS on and no CA certificate configured' do
      it 'still verifies by name using the system trust store' do
        props = { 'smoke-tests' => { 'rabbitmq_mgmt_port' => 15_671, 'tls' => { 'enabled' => true } } }
        result = run_smoke(props)
        expect(result[:calls]).to all(include('--resolve rabbitmq-mgmt:15671:127.0.0.1'))
        expect(result[:calls].grep(/--cacert/)).to eq([])
      end
    end

    context 'with TLS off' do
      let(:result) { run_smoke({}) }

      it 'uses plain http to 127.0.0.1 without --resolve' do
        expect(result[:output]).to include('5/5 passed')
        expect(result[:calls]).to all(include('http://127.0.0.1:15672/'))
        expect(result[:calls].grep(/--resolve|https:/)).to eq([])
      end

      it 'still keeps the password off the command line' do
        result[:calls].each do |call|
          expect(call).not_to include(SMOKE_SPEC_PASSWORD)
          expect(call).to match(/(^| )-K \S+/)
        end
      end
    end

    context 'when curl fails with exit 60' do
      let(:result) { run_smoke(tls_properties, curl_rc: 60) }

      it 'names each failed check and the curl exit code' do
        %w[S1 S2 S3 S4 S5].each do |id|
          expect(result[:output]).to match(/\[FAIL\] #{id} .*curl exited 60 /)
        end
        expect(result[:output]).to include('tls.server_name')
      end

      it 'exits with the failed check count' do
        expect(result[:status].exitstatus).to eq(5)
      end
    end
  end
end
