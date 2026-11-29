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
session = args[args.index('--session') + 1]
action = args.last
File.open(File.join(__dir__, 'state.json'), File::RDWR | File::CREAT, 0600) do |f|
  f.flock(File::LOCK_EX)
  source = f.read
  saved = source.empty? ? {'receipts'=>{}} : JSON.parse(source)
  state = {'provider'=>'codex', 'session'=>{'provider'=>'codex', 'id'=>'provider-session', 'path'=>'/owner/exact.jsonl', 'model'=>{'id'=>'model', 'route'=>'route-a'}}, 'turn'=>nil, 'pending_requests'=>[], 'capabilities'=>{'native_goal'=>true}, 'stopped'=>false, 'outcome_uncertain'=>false}
  result = {'ok'=>true, 'session'=>session, 'state'=>state, 'phase'=>'idle', 'owner'=>{'alive'=>true}}
  if File.exist?(File.join(__dir__, 'response.json'))
    result.merge!(JSON.parse(File.read(File.join(__dir__, 'response.json'))))
  end
  if action == 'events'
    after = input.fetch('after', 0)
    result['events'] = result.fetch('events', []).select { |e| e['sequence'] > after }
    result['cursor'] = result['events'].last&.fetch('sequence') || after
    result['has_more'] = false
    sleep 0.05
  elsif action == 'inspect'
    result['receipt'] = saved['receipts'][input['request_id']]
  else
    status = (action == 'prompt' && File.exist?(File.join(__dir__, 'queue')) || action == 'start' && File.exist?(File.join(__dir__, 'starting'))) ? 'queued' : 'completed'
    saved['receipts'][input['request_id']] ||= {'request_id'=>input['request_id'], 'status'=>status}
    result['receipt'] = saved['receipts'][input['request_id']]
  end
  f.rewind; f.write(JSON.generate(saved)); f.truncate(f.pos)
  if action == 'prompt' && File.exist?(File.join(__dir__, 'lose-response'))
    File.delete(File.join(__dir__, 'lose-response')); STDERR.puts('Connection lost after accepting the prompt'); exit 7
  end
  puts JSON.generate(result)
end
