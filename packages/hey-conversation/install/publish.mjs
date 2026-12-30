import fs from 'node:fs';
import path from 'node:path';
import {createHash} from 'node:crypto';
import {execFileSync} from 'node:child_process';

const binary = fs.realpathSync(process.argv[2]);
const state = fs.readFileSync(path.join(path.dirname(binary), 'hey-boss.state'), 'utf8').trim();
const web = path.join(state, 'conversation-web');
const host = fs.readFileSync(path.join(web, 'host'), 'utf8').trim();
const info = JSON.parse(execFileSync('plutil', ['-convert', 'json', '-o', '-', process.argv[3]]));
const ipa = fs.readFileSync('.build/HeyConversation-signed.ipa');
const revision = createHash('sha256').update(ipa).digest('hex');
const base = `https://${host}/install/${revision}/`;
const root = path.join(web, 'ios-install');
const site = path.join(root, revision);
fs.mkdirSync(site, {recursive: true, mode: 0o700});
fs.writeFileSync(path.join(site, 'app.ipa'), ipa);
fs.copyFileSync('Assets.xcassets/AppIcon.appiconset/icon.png', path.join(site, 'icon.png'));
fs.copyFileSync('install/style.css', path.join(site, 'style.css'));
fs.writeFileSync(path.join(site, 'manifest.plist'), JSON.stringify({items: [{
  assets: [{kind: 'software-package', url: base + 'app.ipa'}, {kind: 'display-image', url: base + 'icon.png'}],
  metadata: {'bundle-identifier': info.CFBundleIdentifier, 'bundle-version': info.CFBundleVersion, kind: 'software', title: info.CFBundleDisplayName},
}]}));
execFileSync('plutil', ['-convert', 'xml1', path.join(site, 'manifest.plist')]);
fs.writeFileSync(path.join(site, 'index.html'), fs.readFileSync('install/index.html', 'utf8')
  .replaceAll('__INSTALL_URL__', 'itms-services://?action=download-manifest&amp;url=' + encodeURIComponent(base + 'manifest.plist'))
  .replaceAll('__VERSION__', info.CFBundleShortVersionString)
  .replaceAll('__BUILD__', info.CFBundleVersion)
  .replaceAll('__SIZE__', (ipa.length / 1024 / 1024).toFixed(1)));
for (const name of fs.readdirSync(root)) {
  if (name !== revision && /^[a-f0-9]{64}$/.test(name)) fs.rmSync(path.join(root, name), {recursive: true});
}
fs.writeFileSync('.build/install-url', base + '\n');
fs.rmSync('.build/flarestore-install-url', {force: true});
console.log(`Open in Safari on your iPhone, on this Mac's Wi-Fi: ${base}`);
