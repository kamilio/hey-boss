#!/usr/bin/env node
// Adapter from Pages' publisher contract to Wire's Notion Markdown sync.
import {execFileSync} from 'node:child_process';
import {mkdtempSync, readFileSync, writeFileSync, rmSync} from 'node:fs';
import {delimiter, dirname, join, resolve} from 'node:path';
import {createHash} from 'node:crypto';

const args = process.argv.slice(2);
const iconIndex = args.indexOf('--icon');
const icon = iconIndex < 0 ? '' : args.splice(iconIndex, 2)[1];
const [operation, source, title, target, version, audience] = args;
const id = operation === 'read' ? source : target;
const sharing = (operation === 'create' ? target : audience) || 'private';
const env = {...process.env, PATH: [process.env.PATH, dirname(process.execPath)].filter(Boolean).join(delimiter)};
const hash = text => createHash('sha256').update(text).digest('hex');
const notionURL = value => {
  const url = new URL(value);
  if (url.protocol !== 'https:' || !['notion.so','www.notion.so'].includes(url.hostname)) throw Error('Expected a Notion page URL');
  return url.href;
};
let stage;
try {
  if (!['create','read','update'].includes(operation)) throw Error('Expected create, read, or update');
  if (!['private','organization'].includes(sharing)) throw Error('Expected private or organization sharing');
  // Keep Wire's registry and its base revision together, isolated from the user's workspace.
  stage = mkdtempSync(join(operation === 'read' ? process.cwd() : dirname(resolve(source)), '.notion-'));
  const wire = (...args) => {
    const result = JSON.parse(execFileSync('wire', [...args, '--output', 'json'], {cwd:stage, env, encoding:'utf8', maxBuffer:8*1024*1024, stdio:['ignore','pipe','pipe']}));
    if (result.error) throw Error(result.error.message || result.error);
    return result;
  };
  const markdown = result => {
    if (!resolve(result.path).startsWith(stage + '/')) throw Error('Wire returned a file outside its publishing workspace');
    return readFileSync(result.path, 'utf8');
  };
  wire('init', '--backend', 'files');
  let current;
  if (operation !== 'create') {
    notionURL(id);
    current = wire('attach', id);
    if (operation === 'update' && hash(markdown(current)) !== version) throw Error('The Notion page changed since the last upload. Review its edits before linking it again.');
  }
  let result = current;
  if (operation !== 'read') {
    const path = current?.path || join(stage, 'document.md');
    if (!resolve(path).startsWith(stage + '/')) throw Error('Wire returned a file outside its publishing workspace');
    let body = readFileSync(source, 'utf8');
    // The artifact title is authoritative; avoid duplicating its matching first heading.
    if (body.split('\n')[0].replace(/^#\s+/, '').trim() === title.trim()) body = body.includes('\n') ? body.slice(body.indexOf('\n') + 1) : '';
    writeFileSync(path, `# ${title}\n\n${body}`);
    result = wire('sync', path, ...(sharing === 'organization' ? ['--share-org'] : []), ...(icon ? ['--icon', icon] : []));
  }
  const url = notionURL(operation === 'create' ? result.remote : id);
  process.stdout.write(JSON.stringify({id:url, url, version:hash(markdown(result))}));
} catch (error) {
  let message = error.stderr?.toString().trim() || error.message;
  try { message = JSON.parse(error.stdout).error?.message || message; } catch {}
  process.stderr.write(message + '\n');
  process.exitCode = 1;
} finally {
  if (stage) rmSync(stage, {recursive:true, force:true});
}
