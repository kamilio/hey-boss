#!/usr/bin/ruby
require 'json'
args = ARGV
input = JSON.parse(STDIN.read)
File.open(File.join(__dir__, 'calls.jsonl'), 'a') { |f| f.flock(File::LOCK_EX); f.puts(JSON.generate({'args'=>args, 'input'=>input})) }
if args == ['agent', 'targets']
  if File.exist?(File.join(__dir__, 'targets-failure'))
    STDERR.puts('Execution host is unavailable'); exit 7
  end
  path = File.join(__dir__, 'targets.json')
  puts File.exist?(path) ? File.read(path) : JSON.generate({'ok'=>true, 'targets'=>[]}); exit
end
if args[0, 2] == ['agent', 'title']
  delay = File.join(__dir__, 'title-delay')
  sleep File.read(delay).to_f if File.exist?(delay)
  response = File.join(__dir__, 'title.json')
  puts File.exist?(response) ? File.read(response) : JSON.generate({'ok'=>true, 'node_id'=>args[args.index('--host') + 1], 'pending'=>false, 'title'=>'Faster Long Conversations'}); exit
end
if args[0, 2] == ['agent', 'models']
  provider = args[args.index('--provider') + 1]
  if File.exist?(File.join(__dir__, 'models-track-process'))
    Signal.trap('TERM') do
      File.write(File.join(__dir__, "models-terminated-#{provider}"), 'yes')
      exit 0 unless File.exist?(File.join(__dir__, 'models-ignore-term'))
    end
    File.write(File.join(__dir__, "models-pid-#{provider}"), Process.pid.to_s)
  end
  delay = File.join(__dir__, 'models-delay')
  provider_delay = File.join(__dir__, "models-delay-#{provider}")
  delay = provider_delay if File.exist?(provider_delay)
  sleep File.read(delay).to_f if File.exist?(delay)
  pending = File.join(__dir__, 'models-pending')
  result = {'ok'=>true, 'node_id'=>args[args.index('--host') + 1], 'cwd'=>args[args.index('--cwd') + 1], 'provider'=>provider, 'pending'=>false,
    'catalog'=>{'provider'=>provider, 'models'=>[{'selection'=>{'id'=>"#{provider}-model"}, 'label'=>"#{provider.capitalize} model", 'configured'=>false, 'advertised'=>true}], 'error'=>nil}}
  if File.exist?(pending)
    File.delete(pending)
    result['pending'] = true; result['catalog'] = nil
  else
    response = File.join(__dir__, 'models.json')
    provider_response = File.join(__dir__, "models-#{provider}.json")
    response = provider_response if File.exist?(provider_response)
    result.merge!(JSON.parse(File.read(response))) if File.exist?(response)
  end
  puts JSON.generate(result); exit
end
session = args[args.index('--session') + 1]
action = args.last
failures = File.join(__dir__, 'session-errors.json')
if File.exist?(failures) && (error = JSON.parse(File.read(failures))[session])
  STDERR.puts(error); exit 7
end
missing = File.join(__dir__, 'session-not-started')
rejection = File.join(__dir__, "reject-#{action}.json")
rejected_command = File.exist?(rejection)
File.open(File.join(__dir__, 'state.json'), File::RDWR | File::CREAT, 0600) do |f|
  f.flock(File::LOCK_EX)
  source = f.read
  saved = source.empty? ? {'receipts'=>{}} : JSON.parse(source)
  if File.exist?(missing)
    if action == 'start'
      File.delete(missing) unless rejected_command
    elsif !rejected_command && !(action == 'inspect' && saved['receipts'][input['request_id']])
      STDERR.puts('Session is not started'); exit 7
    end
  end
  state = {'provider'=>'codex', 'session'=>{'provider'=>'codex', 'id'=>'provider-session', 'path'=>'/owner/exact.jsonl', 'model'=>{'id'=>'model', 'route'=>'route-a'}}, 'turn'=>nil, 'pending_requests'=>[], 'capabilities'=>{'native_goal'=>true}, 'stopped'=>false, 'outcome_uncertain'=>false}
  result = {'ok'=>true, 'session'=>session, 'state'=>state, 'phase'=>'idle', 'owner'=>{'alive'=>true}}
  if File.exist?(File.join(__dir__, 'response.json'))
    result.merge!(JSON.parse(File.read(File.join(__dir__, 'response.json'))))
  end
  if File.exist?(missing) && action == 'inspect'
    result.reject! { |key, _| ['state', 'phase', 'owner', 'error'].include?(key) }
  end
  if action == 'events'
    if result['events_error']
      STDERR.puts(result['events_error']); exit 7
    end
    after = input.fetch('after', 0)
    events = result.fetch('events', []).select { |e| e['sequence'] > after }
    result['events'] = events.first(input.fetch('limit', 200))
    result['cursor'] = result['events'].last&.fetch('sequence') || after
    result['has_more'] = events.length > result['events'].length
    sleep 0.05
  elsif action == 'inspect'
    if result['inspect_error']
      STDERR.puts(result['inspect_error']); exit 7
    end
    result['receipt'] = saved['receipts'][input['request_id']]
  else
    if rejected_command
      override = JSON.parse(File.read(rejection))
      receipt = {'request_id'=>input['request_id'], 'status'=>'failed', 'result'=>{'rejected'=>true, 'session_created'=>false}, 'error'=>'The checkout is missing'}.merge(override.fetch('receipt', {}))
      saved['receipts'][input['request_id']] ||= receipt
      result = {'ok'=>true, 'session'=>session}.merge(override.reject { |key, _| key == 'receipt' })
      File.write(missing, '')
    else
      status = (action == 'prompt' && File.exist?(File.join(__dir__, 'queue')) || action == 'start' && File.exist?(File.join(__dir__, 'starting'))) ? 'queued' : 'completed'
      saved['receipts'][input['request_id']] ||= {'request_id'=>input['request_id'], 'status'=>status}
    end
    result['receipt'] = saved['receipts'][input['request_id']]
  end
  recovered = File.join(__dir__, 'after-recovery.json')
  if ['inspect', 'prompt'].include?(action) && result.dig('receipt', 'status') == 'completed' && File.exist?(recovered)
    result.merge!(JSON.parse(File.read(recovered)))
    File.rename(recovered, File.join(__dir__, 'response.json'))
  end
  f.rewind; f.write(JSON.generate(saved)); f.truncate(f.pos)
  if !['events', 'inspect'].include?(action) && File.exist?(File.join(__dir__, 'lose-response'))
    File.delete(File.join(__dir__, 'lose-response')); STDERR.puts('Connection lost after saving the command receipt'); exit 7
  end
  puts JSON.generate(result)
end
