import {execFile} from 'node:child_process';
import {promisify} from 'node:util';
import {readFile} from 'node:fs/promises';

const execute = promisify(execFile);
async function docker(...args) {
  const {stdout} = await execute('docker', args, {maxBuffer: 1024 * 1024});
  return stdout.trim();
}

/** Real Linux WireGuard router and a separate private LAN, all disposable. */
export async function startKernelPeer(publicKey, origin, certPath, keyPath) {
  const name = `hey-tunnel-${process.pid}`;
  const wan = `${name}-wan`, lan = `${name}-lan`;
  const router = `${name}-router`, backend = `${name}-backend`, bridge = `${name}-bridge`;
  const close = async () => {
    await Promise.all([router, backend, bridge].map(container => docker('rm', '-f', container).catch(() => {})));
    await Promise.all([wan, lan].map(network => docker('network', 'rm', network).catch(() => {})));
  };
  try {
    await docker('network', 'create', '--subnet', '172.29.77.0/24', wan);
    await docker('network', 'create', '--internal', '--ipv6', '--subnet', '10.254.254.0/24', '--gateway', '10.254.254.253', '--subnet', 'fd77::/64', '--gateway', 'fd77::fd', lan);
    await docker('run', '-d', '--name', router, '--cap-add', 'NET_ADMIN', '--sysctl', 'net.ipv4.ip_forward=1', '--sysctl', 'net.ipv6.conf.all.forwarding=1', '--network', wan, '--ip', '172.29.77.2', 'hey-tunnel-kernel-test', 'sleep', 'infinity');
    await docker('network', 'connect', '--ip', '10.254.254.254', '--ip6', 'fd77::fe', lan, router);
    const setup = await readFile(new URL('./kernel/router.sh', import.meta.url), 'utf8');
    const routerKey = (await execute('docker', ['exec', router, 'sh', '-c', setup, '--', publicKey])).stdout.trim();
    await docker('run', '-d', '--name', backend, '--cap-add', 'NET_ADMIN', '--network', lan, '--ip', '10.254.254.1', '--ip6', 'fd77::1', 'hey-tunnel-kernel-test', 'sh', '-c', 'ip route replace default via 10.254.254.254; ip -6 route replace default via fd77::fe; exec backend --backend');
    let config;
    const deadline = Date.now() + 10000;
    while (!config) {
      const logs = await docker('logs', backend);
      const line = logs.split('\n').find(line => line.startsWith('{'));
      if (line) config = JSON.parse(line);
      else {
        if (Date.now() > deadline) throw new Error('Kernel test backend did not start');
        await new Promise(resolve => setTimeout(resolve, 100));
      }
    }
    await docker('create', '--name', bridge, '--network', wan, '--ip', '172.29.77.3', '-p', '127.0.0.1::8787', 'hey-tunnel-kernel-test', 'hey-tunnel', '--listen', '0.0.0.0:8787', '--router-endpoint', '172.29.77.2:51820', '--origin', origin, '--tls-cert', '/run/cert.pem', '--tls-key', '/run/key.pem');
    await docker('cp', certPath, `${bridge}:/run/cert.pem`);
    await docker('cp', keyPath, `${bridge}:/run/key.pem`);
    await docker('start', bridge);
    const address = await docker('port', bridge, '8787/tcp');
    config.router_public_key = routerKey;
    config.tunnel_address = '10.77.0.2';
    config.ipv6_tunnel_address = 'fd88::2';
    console.log(`kernel VPN: ${await docker('exec', router, 'uname', '-r')}; router ${routerKey}; private backend has no published ports`);
    const exec = (...args) => docker('exec', router, ...args);
    return {config, address, close, exec,
      async verifyIsolation() {
        if (await docker('port', backend)) throw new Error('Private backend has a published port');
        for (const address of ['10.254.254.1', '[fd77::1]']) {
          await docker('exec', bridge, 'curl', '--noproxy', '*', '--max-time', '2', '--fail', `http://${address}:8080/hello`)
            .then(() => { throw new Error('Bridge bypassed the VPN to reach the backend'); }, error => {
              if (![7, 28].includes(error.code)) throw error;
            });
        }
      },
      async impair() { await exec('tc', 'qdisc', 'add', 'dev', 'eth0', 'root', 'netem', 'delay', '25ms', '10ms', 'loss', '2%', 'duplicate', '1%'); },
      async restore() { await exec('tc', 'qdisc', 'del', 'dev', 'eth0', 'root'); },
      async revoke() { await exec('wg', 'set', 'wg0', 'peer', publicKey, 'remove'); },
      async enroll() { await exec('wg', 'set', 'wg0', 'peer', publicKey, 'allowed-ips', '10.77.0.2/32,fd88::2/128'); },
    };
  } catch (error) { await close(); throw error; }
}
