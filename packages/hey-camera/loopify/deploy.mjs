import { spawnSync } from 'node:child_process';
import { randomBytes } from 'node:crypto';
import { fileURLToPath } from 'node:url';

const directory = fileURLToPath(new URL('.', import.meta.url));
const token = randomBytes(32).toString('hex');
const env = { ...process.env, MODAL_IMAGE_BUILDER_VERSION: '2025.06', LOOPIFY_TOKEN: token };
function run(args, options = {}) {
  const result = spawnSync('modal', args, { env, encoding: 'utf8', stdio: 'inherit', ...options });
  if (result.error) throw result.error;
  if (result.status !== 0) throw new Error(`Modal ${args[0]} failed`);
  return result.stdout;
}
run(['image', 'build', '-t', 'hey-camera-loopify:v1', directory]);
run(['server', 'deploy', '--image', 'hey-camera-loopify:v1', '--app-name', 'hey-camera-loopify',
  '--port', '8000', '--gpu', 'H100', '--cpu', '4', '--memory', '65536',
  '--min-containers', '0', '--max-containers', '1', '--max-concurrency', '2',
  '--scaledown-window', '10', '--startup-timeout', '120', '--exit-grace-period', '600',
  '--secret-from-env', 'LOOPIFY_TOKEN', '--unauthenticated', '--yes']);
const info = JSON.parse(run(['server', 'info', 'hey-camera-loopify/Server', '--json'], { stdio: ['ignore', 'pipe', 'inherit'] }));
function endpoint(value) {
  if (typeof value === 'string' && /^https:\/\/[^/]+\.modal\.(run|host)\/?$/.test(value)) return value;
  if (value && typeof value === 'object') for (const item of Object.values(value)) { const found = endpoint(item); if (found) return found; }
}
const url = endpoint(info);
if (!url) throw new Error('Could not find deployed endpoint in Modal server info');
const configured = spawnSync('/Applications/Hey Camera.app/Contents/MacOS/hey-camera', ['configure-loopify', url],
  { input: token, encoding: 'utf8', stdio: ['pipe', 'inherit', 'inherit'] });
if (configured.status !== 0) throw new Error('Endpoint deployed, but local Keychain configuration failed');
console.log(`Loopify endpoint: ${url}/loopify`);
