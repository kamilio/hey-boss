#!/usr/bin/ruby
if ARGV[1] != 'history'
  load File.join(__dir__, 'native-agent.rb')
  exit
end
require 'json'
require 'base64'
input = JSON.parse(STDIN.read)
File.open(File.join(__dir__, 'calls.jsonl'), 'a') { |f| f.flock(File::LOCK_EX); f.puts(JSON.generate({'args'=>ARGV, 'input'=>input, 'pid'=>Process.pid})) }
node = ARGV[ARGV.index('--host') + 1]
config = JSON.parse(File.read(File.join(__dir__, 'history.json')))
owner = config.fetch(node, {})
error = owner['error'] || owner.fetch('provider_errors', {})[input['provider']]
if error
  STDERR.puts(error); exit 7
end
sources = owner.fetch('sources', []).select { |s| s['provider'] == input['provider'] }
def metadata(source)
  stat = File.stat(source.fetch('file'))
  {'provider'=>source['provider'], 'path'=>source['path'], 'device'=>source.fetch('device', stat.dev), 'inode'=>source.fetch('inode', stat.ino), 'length'=>stat.size, 'modified'=>stat.mtime.to_i, 'nanos'=>stat.mtime.nsec}
end
result = {'ok'=>true, 'node_id'=>owner.fetch('node', node == 'local' ? 'viewer-node' : node)}
abort('Unexpected global history discovery') if ARGV.last == 'list'
  source = sources.find { |s| s['path'] == input['path'] }
  abort('Source unavailable') unless source
  abort(source['error']) if source['error']
  sleep owner.fetch('read_delay', 0)
  meta = metadata(source)
  offset = input.fetch('offset', 0)
  abort('Source changed') if input['device'] && input['device'] != meta['device'] || input['inode'] && input['inode'] != meta['inode'] || input.fetch('minimum_length', 0) > meta['length']
  anchor = Base64.strict_decode64(input.fetch('anchor', ''))
  File.open(source['file'], 'rb') do |file|
    file.seek(offset - anchor.bytesize)
    abort('Anchor changed') unless file.read(anchor.bytesize) == anchor
    file.seek(offset)
    bytes = file.read(input.fetch('length', 1024 * 1024)) || ''.b
    result.merge!({'source'=>meta, 'offset'=>offset, 'next_offset'=>offset + bytes.bytesize, 'data'=>Base64.strict_encode64(bytes), 'has_more'=>offset + bytes.bytesize < meta['length']})
  end
puts JSON.generate(result)
