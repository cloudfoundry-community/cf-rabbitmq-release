RSpec.describe 'pre-stop.bash template', template: true do
  let(:output) do
    compiled_template('rabbitmq-server', 'pre-stop.bash', manifest_properties).strip
  end

  describe 'CHECK_QUEUE_SYNC' do
    context 'when rabbitmq-server.check_queue_sync is true' do
      let(:manifest_properties) do
        {
          'rabbitmq-server' => {
            'check_queue_sync' => true
          }
        }
      end

      it 'renders CHECK_QUEUE_SYNC to true' do
        expect(output).to include 'CHECK_QUEUE_SYNC=${CHECK_QUEUE_SYNC:-true}'
      end
    end

    context 'when rabbitmq-server.check_queue_sync is false' do
      let(:manifest_properties) do
        {
          'rabbitmq-server' => {
            'check_queue_sync' => false
          }
        }
      end

      it 'renders CHECK_QUEUE_SYNC to false' do
        expect(output).to include 'CHECK_QUEUE_SYNC=${CHECK_QUEUE_SYNC:-false}'
      end
    end

    context 'when rabbitmq-server.check_queue_sync is not set' do
      let(:manifest_properties) do
        { 'rabbitmq-server' => { } }
      end

      it 'defaults CHECK_QUEUE_SYNC to false' do
        expect(output).to include 'CHECK_QUEUE_SYNC=${CHECK_QUEUE_SYNC:-false}'
      end
    end
  end

  describe 'await_online_synchronized_mirror version gate' do
    context 'when version is 3.13 (classic mirrored queues present)' do
      let(:manifest_properties) do
        {
          'rabbitmq-server' => {
            'version' => '3.13'
          }
        }
      end

      it 'emits the await_online_synchronized_mirror call inside a 3.x version guard' do
        expect(output).to include('await_online_synchronized_mirror')
        expect(output).to include('[[ "$RMQ_SERVER_VERSION" =~ ^3\\. ]]')
      end
    end

    context 'when version is 4.2 (await_online_synchronized_mirror removed in 4.x)' do
      let(:manifest_properties) do
        {
          'rabbitmq-server' => {
            'version' => '4.2'
          }
        }
      end

      it 'still renders the version guard in the template' do
        # The guard is static bash; the template always emits it.
        # Runtime behavior: the guard prevents execution on 4.x.
        expect(output).to include('[[ "$RMQ_SERVER_VERSION" =~ ^3\\. ]]')
        expect(output).to include('await_online_synchronized_mirror')
      end

      it 'does not unconditionally call await_online_synchronized_mirror' do
        # The call must be wrapped in the version guard, not appear at top-level.
        lines = output.lines
        mirror_line_index = lines.index { |l| l.include?('await_online_synchronized_mirror') }
        guard_line_index  = lines.index { |l| l.include?('[[ "$RMQ_SERVER_VERSION" =~ ^3\\. ]]') }
        expect(mirror_line_index).not_to be_nil
        expect(guard_line_index).not_to be_nil
        # The guard must appear before the mirror call.
        expect(guard_line_index).to be < mirror_line_index
      end
    end
  end
end
