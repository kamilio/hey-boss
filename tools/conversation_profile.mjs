#!/usr/bin/env node
// Run on the Mac while setting up an iPhone on the same Wi-Fi.
import { execFileSync } from 'node:child_process';
import { X509Certificate } from 'node:crypto';
import { existsSync, readFileSync } from 'node:fs';
import { homedir, networkInterfaces } from 'node:os';
import { BlockList } from 'node:net';
import { createServer } from 'node:http';

const dir = homedir() + '/Library/Application Support/hey-boss/conversation-web/';
if (existsSync(dir + 'https')) throw Error('Managed HTTPS is enabled. No profile is needed.');
const host = readFileSync(dir + 'host', 'utf8').trim();
if (!/^[a-z0-9-]+\.local:4785$/i.test(host)) throw Error('Expected a local Conversations hostname.');
const ca = new X509Certificate(readFileSync(dir + 'Hey Boss Wi-Fi.cer'));
const leaf = new X509Certificate(readFileSync(dir + 'server.pem'));
if (!ca.ca || !leaf.verify(ca.publicKey) || !leaf.checkHost(host.split(':')[0]) ||
    Date.parse(leaf.validTo) <= Date.now()) throw Error('Check the Conversations server certificate.');

const wifi = execFileSync('/usr/sbin/networksetup', ['-listallhardwareports'], {encoding:'utf8'})
  .match(/Hardware Port: Wi-Fi\nDevice: (\w+)/)?.[1];
const address = networkInterfaces()[wifi]?.find(a => a.family === 'IPv4' &&
  /^(10\.|192\.168\.|172\.(1[6-9]|2\d|3[01])\.)/.test(a.address));
if (!address) throw Error('Connect the Mac to a private Wi-Fi network.');
const lan = new BlockList();
lan.addSubnet(address.address, Number(address.cidr.split('/')[1]));
const authority = address.address + ':4786';
const page = `<!doctype html>
<html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Set up Conversations</title>
<style>
:root{color-scheme:light dark;font:17px/1.45 -apple-system,system-ui}
body{margin:0 auto;max-width:28rem;padding:8vh 22px 32px}
h1{font-size:30px;line-height:1.1;letter-spacing:-1px}p{color:GrayText}
a{color:light-dark(#0055c6,#77bbff);font-weight:600}
.download{display:block;text-align:center;color:white;background:#075cca;padding:13px;border-radius:15px;text-decoration:none}
ol{padding-left:1.3em}li{padding:6px 0}small{display:block;color:GrayText;margin:20px 0}
</style>
<main><h1>Set up Conversations</h1>
<p>Open this page in Safari on the same Wi-Fi as your Mac.</p>
<a class="download" href="/wifi.cer">Download Wi-Fi certificate</a>
<ol><li>Tap <b>Allow</b>. Go to <b>Settings → General → VPN &amp; Device Management</b>.</li>
<li>Open <b>Hey Boss Wi-Fi</b>. Check the certificate’s SHA-256 fingerprint against your Mac before tapping <b>Install</b>.</li>
<li>Go to <b>Settings → General → About → Certificate Trust Settings</b>. Enable <b>Hey Boss Wi-Fi</b> and confirm.</li></ol>
<small>This gives the certificate authority system-wide trust. If the fingerprint differs or you cannot verify it, cancel and use AirDrop.</small>
<a href="https://${host}/">Open Conversations →</a></main></html>`;

const show = process.argv[2] === '--show';
function macPage() {
  const qr = execFileSync('/usr/bin/osascript', ['-l', 'JavaScript'], {encoding:'utf8', input:`
    ObjC.import('CoreImage')
    ObjC.import('AppKit')
    const filter = $.CIFilter.filterWithName('CIQRCodeGenerator')
    filter.setValueForKey($('http://${authority}/').dataUsingEncoding($.NSUTF8StringEncoding),'inputMessage')
    const bitmap = $.NSBitmapImageRep.alloc.initWithCIImage(filter.outputImage)
    const data = bitmap.representationUsingTypeProperties($.NSBitmapImageFileTypePNG,$.NSDictionary.dictionary)
    ObjC.unwrap(data.base64EncodedStringWithOptions(0))
  `}).trim();
  return `<!doctype html><meta charset="utf-8"><title>Connect your iPhone</title>
    <style>body{font:18px/1.45 system-ui;text-align:center;margin:9vh auto;max-width:32rem}
    img{image-rendering:pixelated;width:264px}code{display:block;overflow-wrap:anywhere;font-size:15px}</style>
    <h1>Connect your iPhone</h1>
    <p>A device on your network rejected the Conversations certificate.
    If that was you, scan this code with your iPhone camera.</p>
    <img alt="Wi-Fi setup QR code" src="data:image/png;base64,${qr}">
    <div>http://${authority}/</div>
    <p>Setup closes in ten minutes. Before installing, compare the certificate’s SHA-256 fingerprint with this one.</p>
    <code>${ca.fingerprint256}</code>`;
}
const server = createServer((req, res) => {
  res.setHeader('Cache-Control', 'no-store');
  res.setHeader('X-Content-Type-Options','nosniff');
  res.setHeader('Referrer-Policy','no-referrer');
  res.setHeader('Content-Security-Policy',"default-src 'none'; img-src data:; style-src 'unsafe-inline'; frame-ancestors 'none'; base-uri 'none'");
  if (!lan.check(req.socket.remoteAddress) || req.headers.host !== authority || req.method !== 'GET') {
    res.writeHead(404).end();
  } else if (req.url === '/wifi.cer') {
    res.writeHead(200, {'Content-Type':'application/x-x509-ca-cert',
      'Content-Disposition':'inline; filename="Hey Boss Wi-Fi.cer"'}).end(ca.raw);
  } else if (req.url === '/') {
    res.writeHead(200, {'Content-Type':'text/html; charset=utf-8'}).end(page);
  } else if (show && req.url === '/mac' && req.socket.remoteAddress === address.address) {
    res.writeHead(200, {'Content-Type':'text/html; charset=utf-8'}).end(instructions);
  } else {
    res.writeHead(404).end();
  }
});
const instructions = show ? macPage() : '';
server.listen(4786, address.address, () => {
  if (show) execFileSync('/usr/bin/open', [`http://${authority}/mac`]);
  console.log(`Open http://${authority}/ in Safari within 10 minutes.
Verify the downloaded certificate on the iPhone before installing.
SHA-256  ${ca.fingerprint256}`);
  setTimeout(() => { server.close(); server.closeAllConnections(); }, 600000);
});
